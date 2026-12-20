#!/usr/bin/env bash
#
# Tests for the shared GitHub-release helpers in install/helpers/github.sh:
#   _latest_release, _github_release_fetch, _install_local_bin.
#
# Each helper is extracted from install/helpers/github.sh and run in a sandbox
# whose PATH holds only a fake `curl`/`install` plus the real coreutils they
# call, so the cases run without a network or a real install.
#
# Run: ./test/gh-release-test.sh

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPERS_SH="$TEST_DIR/install/helpers/github.sh"
PASS=0
FAIL=0

BASH_BIN="$(command -v bash)"

SANDBOX="$(mktemp -d)" || { echo "Error: could not create the test sandbox" >&2; exit 1; }
trap 'rm -rf "$SANDBOX"' EXIT

BIN="$SANDBOX/bin"
SYSTOOLS="$SANDBOX/systools"
HELPERS="$SANDBOX/helpers.bash"
CURL_LOG="$SANDBOX/curl.log"
INSTALL_LOG="$SANDBOX/install.log"
HOME_DIR="$SANDBOX/home"
mkdir -p "$BIN" "$SYSTOOLS" "$HOME_DIR"

# Extract just the three helpers from the helper module. Sourcing the whole
# file would also define github_latest_tag, clobbering the stub that keeps
# these cases off the network. Each function is top-level with no closing
# brace at column zero, so the same awk that github-latest-tag-test.sh uses
# works here.
for fn in _latest_release _github_release_fetch _install_local_bin; do
  awk -v fn="$fn" '
    index($0, fn "() {") == 1 { f = 1 }
    f { print }
    f && /^\}$/ { exit }
  ' "$HELPERS_SH" >> "$HELPERS"
done

# The real coreutils the helpers invoke directly. `install` and `curl` are
# faked below so their side effects are observable; `printf` is a builtin but
# is listed so the fake PATH still carries every name the helpers call.
for tool in mkdir mktemp rm printf; do
  ln -s "$(command -v "$tool")" "$SYSTOOLS/$tool"
done

# fake curl: logs its arguments, then either fails or writes a marker to the
# file named by -o so a "download" is observable on disk.
cat >"$BIN/curl" <<'FAKE'
#!/bin/bash
set -uo pipefail
printf 'curl %s\n' "$*" >>"${CURL_LOG:?}"
if [ "${FAKE_CURL_FAIL:-0}" = "1" ]; then
  exit 22
fi
dest=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then dest="$arg"; fi
  prev="$arg"
done
[ -n "$dest" ] && printf 'downloaded\n' >"$dest"
exit 0
FAKE

# fake install: logs its arguments and honours FAKE_INSTALL_RC.
cat >"$BIN/install" <<'FAKE'
#!/bin/bash
set -uo pipefail
printf 'install %s\n' "$*" >>"${INSTALL_LOG:?}"
exit "${FAKE_INSTALL_RC:-0}"
FAKE

chmod +x "$BIN/curl" "$BIN/install"

# ---------------------------------------------------------------- helpers

check() {  # check <desc> <expr>
  local desc="$1" expr="$2"

  if eval "$expr"; then
    PASS=$((PASS + 1))
    echo "PASS $desc"
  else
    FAIL=$((FAIL + 1))
    echo "FAIL $desc"
  fi
}

# run_helper <expr> [FAKE_VAR=value ...]: source the extracted helpers with a
# stub github_latest_tag in a subshell whose PATH holds only the fakes, and run
# <expr>. Any FAKE_VAR=value arguments are exported into the subshell. Captures
# OUT (stdout), ERR (stderr) and RC (status).
run_helper() {
  local expr="$1" errfile
  shift || true
  errfile="$SANDBOX/err.$$"
  OUT="$( env \
    PATH="$BIN:$SYSTOOLS" \
    HOME="$HOME_DIR" \
    CURL_LOG="$CURL_LOG" \
    INSTALL_LOG="$INSTALL_LOG" \
    "$@" \
    "$BASH_BIN" -c '
      github_latest_tag() {
        printf "%s\n" "${FAKE_TAG:-v1.2.3}"
        return "${FAKE_TAG_RC:-0}"
      }
      source "$1"
      '"$expr"'
    ' _ "$HELPERS" \
    2>"$errfile"
  )"
  RC=$?
  ERR="$(cat "$errfile")"
  rm -f "$errfile"
}

# ---------------------------------------------------------------- cases

echo "=== H1: _latest_release strips the leading v ==="
run_helper '_latest_release microsoft/edit "MS Edit"'
check "exit zero"      '[[ $RC -eq 0 ]]'
check "strips v"       '[[ $OUT == 1.2.3 ]]'

echo "=== H2: _latest_release fails when the lookup fails ==="
run_helper '_latest_release sxyazi/yazi Yazi' FAKE_TAG_RC=1
check "non-zero"       '[[ $RC -ne 0 ]]'
check "empty output"   '[[ -z $OUT ]]'
check "names the tool" '[[ $ERR == *Yazi* ]]'

echo "=== H3: _github_release_fetch downloads and returns a temp dir ==="
: >"$CURL_LOG"
run_helper '_github_release_fetch microsoft/edit 2.0.0 edit-2.0.0.tar.gz'
check "exit zero"         '[[ $RC -eq 0 ]]'
check "returns a dir"     '[[ -n $OUT && -d $OUT ]]'
check "builds release URL" 'grep -q "https://github.com/microsoft/edit/releases/download/v2.0.0/edit-2.0.0.tar.gz" "$CURL_LOG"'
check "bounds connect time" 'grep -q -- "--connect-timeout" "$CURL_LOG"'
check "bounds total time"   'grep -q -- "--max-time" "$CURL_LOG"'
check "asset on disk"     '[[ -f $OUT/edit-2.0.0.tar.gz ]]'

echo "=== H4: _github_release_fetch cleans up and fails on a bad download ==="
run_helper '_github_release_fetch sinelaw/fresh 1.0.0 fresh.tar.gz' FAKE_CURL_FAIL=1
check "non-zero"       '[[ $RC -ne 0 ]]'
check "empty output"   '[[ -z $OUT ]]'
check "reports asset"  '[[ $ERR == *fresh.tar.gz* ]]'

echo "=== H5: _install_local_bin creates the dir and installs the files ==="
: >"$INSTALL_LOG"
run_helper '_install_local_bin /tmp/foo /tmp/bar'
check "exit zero"               '[[ $RC -eq 0 ]]'
check "passes the sources"      'grep -q "install -m 0755 /tmp/foo /tmp/bar" "$INSTALL_LOG"'
check "targets ~/.local/bin"    'grep -q "/.local/bin/$" "$INSTALL_LOG"'

echo
echo "passed: $PASS  failed: $FAIL"
echo "$PASS/$((PASS + FAIL)) passed"
[[ $FAIL -eq 0 ]]
