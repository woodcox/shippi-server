#!/bin/bash
#
# Tests for install/devcontainers.sh.
#
# Everything is faked: `curl` (npm registry and the upstream installer), `sh`
# (the installer script), `gum`, and `docker`. The interesting cases are the
# policy ones - never reinstall an install that is current, never let an
# unreachable registry turn into an unpinned install, and never abort the whole
# Shippi run over an optional tool.
#
# Run: ./test/devcontainers-test.sh   (needs `script` to provide a pseudo-tty,
# because the module redirects gum's prompt from /dev/tty)

set -uo pipefail

# Clear overrides inherited from the caller's shell: a real DEVCONTAINER_PREFIX
# would point the fake installer at a real installation, and an inherited
# timeout would skew T15/T16. T17 exercises the prefix override explicitly.
unset DEVCONTAINER_PREFIX DEVCONTAINER_INSTALL_TIMEOUT

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_FILE="$TEST_DIR/install/devcontainers.sh"
PASS=0
FAIL=0

command -v script &>/dev/null || {
  echo "skip: needs \`script\` (bsdutils) to provide a pseudo-tty" >&2
  exit 77
}
command -v setsid &>/dev/null || {
  echo "skip: needs \`setsid\` (util-linux) to drop the controlling terminal" >&2
  exit 77
}

SCRIPT_BIN="$(command -v script)"
SETSID_BIN="$(command -v setsid)"
BASH_BIN="$(command -v bash)"

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
BIN="$SANDBOX/bin"
SYSTOOLS="$SANDBOX/systools"
SYSTOOLS_NO_TIMEOUT="$SANDBOX/systools-no-timeout"
LOGS="$SANDBOX/logs"
RUNNER="$SANDBOX/runner.sh"
mkdir -p "$BIN" "$SYSTOOLS" "$SYSTOOLS_NO_TIMEOUT" "$LOGS"

# A PATH holding only the tools the module and the fakes call, so "gum is
# missing" can be simulated on a box where the real gum exists in /usr/bin.
for tool in head mktemp rm mkdir chmod cat jq sort tail timeout sleep; do
  ln -s "$(command -v "$tool")" "$SYSTOOLS/$tool"
done

# The same tools without timeout(1), so the module's missing-timeout guard can
# be tested on a box where timeout is installed.
for tool in head mktemp rm mkdir chmod cat jq sort tail sleep; do
  ln -s "$(command -v "$tool")" "$SYSTOOLS_NO_TIMEOUT/$tool"
done

# ---------------------------------------------------------------- fakes
#
# The fakes use #!/bin/bash, not #!/usr/bin/env bash: they run with a PATH of
# BIN:SYSTOOLS and nothing else, so `env` could not find bash to exec.

# docker: the module only checks for its presence.
cat >"$BIN/docker" <<'FAKE'
#!/bin/bash
exit 0
FAKE

# gum: confirm answers with $FAKE_GUM_ANSWER (default 0 = yes).
cat >"$BIN/gum" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"${FAKE_LOG:?}"
exit "${FAKE_GUM_ANSWER:-0}"
FAKE

# curl: two URLs matter. The npm registry one answers with $FAKE_NPM_VERSION,
# or fails when it is empty. The raw.githubusercontent.com one writes a stub
# installer to the -o path.
cat >"$BIN/curl" <<'FAKE'
#!/bin/bash
set -uo pipefail
printf '%s\n' "$*" >>"${FAKE_LOG:?}"
out=""
url=""
want_out=0
for arg in "$@"; do
  if [ "$want_out" = 1 ]; then
    out="$arg"
    want_out=0
    continue
  fi
  case "$arg" in
    -o) want_out=1 ;;
    http*) url="$arg" ;;
  esac
done

case "$url" in
  *registry.npmjs.org*)
    if [ -z "${FAKE_NPM_VERSION:-}" ]; then
      echo "curl: (22) registry unavailable" >&2
      exit 22
    fi
    printf '{"name":"@devcontainers/cli","version":"%s"}\n' "$FAKE_NPM_VERSION"
    ;;
  *raw.githubusercontent.com*)
    if [ -z "$out" ]; then
      echo "curl: no -o destination" >&2
      exit 2
    fi
    if [ "${FAKE_DOWNLOAD_RESULT:-0}" != "0" ]; then
      echo "curl: (22) the requested URL returned error: 404" >&2
      exit 22
    fi
    printf '#!/bin/sh\n# stub upstream installer\n' >"$out"
    ;;
  *)
    echo "curl: unexpected url: $url" >&2
    exit 3
    ;;
esac
FAKE

# sh: stands in for the upstream installer. Records its arguments, then either
# fails ($FAKE_INSTALL_RESULT=1) or plants a devcontainer binary that reports
# $FAKE_INSTALLED_VERSION, mimicking what the real installer leaves behind.
# FAKE_INSTALL_SLEEP makes it hang, so the module's deadline can be tested
# without waiting for a real stalled download.
cat >"$BIN/sh" <<'FAKE'
#!/bin/bash
set -uo pipefail
printf 'sh %s\n' "$*" >>"${FAKE_LOG:?}"

if [ "${FAKE_INSTALL_SLEEP:-0}" != "0" ]; then
  sleep "$FAKE_INSTALL_SLEEP"
fi

if [ "${FAKE_INSTALL_RESULT:-0}" != "0" ]; then
  echo "sh: installer failed" >&2
  exit "${FAKE_INSTALL_RESULT}"
fi

prefix=""
want_prefix=0
for arg in "$@"; do
  if [ "$want_prefix" = 1 ]; then
    prefix="$arg"
    want_prefix=0
    continue
  fi
  [ "$arg" = "--prefix" ] && want_prefix=1
done
[ -n "$prefix" ] || exit 4

mkdir -p "$prefix/bin"
cat >"$prefix/bin/devcontainer" <<EOF
#!/bin/bash
echo "\${FAKE_INSTALLED_VERSION:-}"
EOF
chmod +x "$prefix/bin/devcontainer"
FAKE

chmod +x "$BIN/docker" "$BIN/gum" "$BIN/curl" "$BIN/sh"

cat >"$RUNNER" <<'RUNNER'
set -uo pipefail
section() { echo "==> $1"; }
source "$SOURCE_FILE"
install_optional_devcontainer_cli
RUNNER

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

# run <home> [env assignments...]: source the module in a throwaway HOME and
# run the installer under a pseudo-tty, capturing output in $OUT, the call log
# in $LOG, the exit status in $RC, and the case's TMPDIR in $TMPCASE.
#
# The environment is exported in a subshell rather than built into a command
# string, so a HOME or sandbox path containing a space survives: a %q escape
# expanded unquoted into `env ...` would not.
run() {
  local home="$1"
  shift || true

  local name tmp
  name="$(basename "$home")"
  tmp="$SANDBOX/tmp/$name"
  mkdir -p "$tmp"
  (
    # The inner PATH is BIN:SYSTOOLS, which has no /usr/bin, so anything the
    # harness itself needs is resolved before the exports.
    export HOME="$home" PATH="$BIN:$SYSTOOLS" TMPDIR="$tmp"
    export FAKE_LOG="$LOGS/$name.log" SOURCE_FILE="$SOURCE_FILE"
    # shellcheck disable=SC2163 # KEY=value pairs are passed through on purpose
    for arg in "$@"; do export "$arg"; done
    "$SCRIPT_BIN" -qec "$(printf %q "$BASH_BIN") $(printf %q "$RUNNER")" /dev/null
  ) >"$LOGS/$name.out" 2>&1
  RC=$?
  OUT="$(cat "$LOGS/$name.out")"
  LOG="$LOGS/$name.log"
  TMPCASE="$tmp"
}

# run_no_timeout <home> [env assignments...]: the same run, but with a PATH
# that has no timeout(1), to exercise the module's guard on a box where
# timeout exists.
run_no_timeout() {
  local home="$1"
  shift || true
  run "$home" PATH="$BIN:$SYSTOOLS_NO_TIMEOUT" "$@"
}

# run_no_tty <home> [env assignments...]: the same run, but detached from any
# controlling terminal, so /dev/tty cannot be opened - a piped install.
run_no_tty() {
  local home="$1"
  shift || true

  local name tmp
  name="$(basename "$home")"
  tmp="$SANDBOX/tmp/$name"
  mkdir -p "$tmp"
  (
    export HOME="$home" PATH="$BIN:$SYSTOOLS" TMPDIR="$tmp"
    export FAKE_LOG="$LOGS/$name.log" SOURCE_FILE="$SOURCE_FILE"
    # shellcheck disable=SC2163 # KEY=value pairs are passed through on purpose
    for arg in "$@"; do export "$arg"; done
    # --wait: without it setsid may fork and return before the child exits,
    # and the assertions below would race its output.
    "$SETSID_BIN" --wait "$BASH_BIN" "$RUNNER" </dev/null
  ) >"$LOGS/$name.out" 2>&1
  RC=$?
  OUT="$(cat "$LOGS/$name.out")"
  LOG="$LOGS/$name.log"
  TMPCASE="$tmp"
}

# fresh <name>: an empty HOME, plus a devcontainer already installed at
# <version> when one is given.
fresh() {
  local name="$1" version="${2:-}"

  mkdir -p "$SANDBOX/homes/$name"
  if [ -n "$version" ]; then
    mkdir -p "$SANDBOX/homes/$name/.devcontainers/bin"
    cat >"$SANDBOX/homes/$name/.devcontainers/bin/devcontainer" <<EOF
#!/bin/bash
echo "$version"
EOF
    chmod +x "$SANDBOX/homes/$name/.devcontainers/bin/devcontainer"
  fi
  rm -f "$LOGS/$name.log" "$LOGS/$name.out"
  echo "$SANDBOX/homes/$name"
}

# ---------------------------------------------------------------- cases

echo "=== T1: nothing installed, registry answers -> install ==="
H="$(fresh t1)"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0
check "exit zero"                  '[[ $RC -eq 0 ]]'
check "asks for the install"       'grep -q "^confirm Install Dev Container CLI" "$LOG"'
check "resolves the registry once" '[[ $(grep -c "registry.npmjs.org/@devcontainers/cli/latest" "$LOG") -eq 1 ]]'
check "downloads the pinned tag"   'grep -q "raw.githubusercontent.com/devcontainers/cli/v0.91.0/scripts/install.sh" "$LOG"'
check "pins --version"             'grep -q -- "--version 0.91.0" "$LOG"'
check "installs under the HOME"    'grep -q -- "--prefix $H/.devcontainers" "$LOG"'
check "reports the new version"    'grep -q "✓ devcontainer 0.91.0" <<<"$OUT"'

echo "=== T2: current install -> no work ==="
H="$(fresh t2 0.91.0)"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0
check "exit zero"                    '[[ $RC -eq 0 ]]'
check "says up to date"              'grep -q "✓ devcontainer 0.91.0 already up to date" <<<"$OUT"'
check "no download"                  '! grep -q "raw.githubusercontent.com" "$LOG"'
check "no prompt"                    '! grep -q "^confirm" "$LOG"'
check "version probed from prefix"   '[[ -x "$H/.devcontainers/bin/devcontainer" ]]'

echo "=== T3: outdated install, registry answers -> update without prompting ==="
H="$(fresh t3 0.90.0)"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0
check "exit zero"                '[[ $RC -eq 0 ]]'
check "announces the update"     'grep -q "Updating devcontainer 0.90.0 -> 0.91.0" <<<"$OUT"'
check "does not ask again"       '! grep -q "^confirm" "$LOG"'
check "installs 0.91.0"          'grep -q -- "--version 0.91.0" "$LOG"'
check "reports the new version"  'grep -q "✓ devcontainer 0.91.0" <<<"$OUT"'

echo "=== T4: registry unreachable, nothing installed -> skip, no unpinned install ==="
H="$(fresh t4)"
run "$H" FAKE_NPM_VERSION="" FAKE_INSTALLED_VERSION=0.91.0
check "exit zero"                '[[ $RC -eq 0 ]]'
check "explains why"             'grep -q "could not resolve the latest Dev Container CLI version" <<<"$OUT"'
check "no download"              '! grep -q "raw.githubusercontent.com" "$LOG"'
check "no prompt"                '! grep -q "^confirm" "$LOG"'

echo "=== T5: registry unreachable, install present -> left alone ==="
H="$(fresh t5 0.90.0)"
run "$H" FAKE_NPM_VERSION="" FAKE_INSTALLED_VERSION=0.91.0
check "exit zero"          '[[ $RC -eq 0 ]]'
check "says installed"     'grep -q "✓ devcontainer 0.90.0 already installed (could not check for updates)" <<<"$OUT"'
check "no download"        '! grep -q "raw.githubusercontent.com" "$LOG"'

echo "=== T6: user declines the prompt -> nothing installed ==="
H="$(fresh t6)"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_GUM_ANSWER=1 FAKE_INSTALLED_VERSION=0.91.0
check "exit zero"    '[[ $RC -eq 0 ]]'
check "asked"        'grep -q "^confirm Install Dev Container CLI" "$LOG"'
check "no download"  '! grep -q "raw.githubusercontent.com" "$LOG"'
check "no binary"    '[[ ! -e "$H/.devcontainers/bin/devcontainer" ]]'

echo "=== T7: gum missing + nothing installed -> skip, no unpinned install ==="
H="$(fresh t7)"
mv "$BIN/gum" "$BIN/gum.off"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0
mv "$BIN/gum.off" "$BIN/gum"
check "exit zero"    '[[ $RC -eq 0 ]]'
check "says why"     'grep -q "Skipping devcontainer (gum not found)." <<<"$OUT"'
check "no prompt"    '! grep -q "^confirm" "$LOG"'
check "no download"  '! grep -q "raw.githubusercontent.com" "$LOG"'
check "no binary"    '[[ ! -e "$H/.devcontainers/bin/devcontainer" ]]'

echo "=== T7b: gum missing + outdated install -> still updates (no answer needed) ==="
H="$(fresh t7b 0.90.0)"
mv "$BIN/gum" "$BIN/gum.off"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0
mv "$BIN/gum.off" "$BIN/gum"
check "exit zero"         '[[ $RC -eq 0 ]]'
check "updates anyway"    'grep -q "Updating devcontainer 0.90.0 -> 0.91.0" <<<"$OUT"'
check "installs 0.91.0"   'grep -q -- "--version 0.91.0" "$LOG"'

echo "=== T8: docker missing -> skip before touching the network ==="
H="$(fresh t8)"
mv "$BIN/docker" "$BIN/docker.off"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0
mv "$BIN/docker.off" "$BIN/docker"
check "exit zero"    '[[ $RC -eq 0 ]]'
check "says why"     'grep -q "Skipping devcontainer (docker not found)." <<<"$OUT"'
check "no network"   '[[ ! -s "$LOG" ]]'

echo "=== T9: upstream installer fails -> reported, run continues ==="
H="$(fresh t9)"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALL_RESULT=1 FAKE_INSTALLED_VERSION=0.91.0
check "exit zero, does not abort the run" '[[ $RC -eq 0 ]]'
check "reports the failure"               'grep -q "Error: the devcontainer installer failed" <<<"$OUT"'
check "no false success"                  '! grep -q "✓ devcontainer" <<<"$OUT"'
check "temp dir cleaned up"               '[[ -z "$(ls -A "$TMPCASE")" ]]'

echo "=== T10: installer claims success but leaves no binary -> reported ==="
H="$(fresh t10)"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALL_RESULT=0 FAKE_INSTALLED_VERSION=""
check "exit zero"           '[[ $RC -eq 0 ]]'
check "reports no version"  'grep -q "devcontainer was installed, but --version reported nothing" <<<"$OUT"'
check "no false success"    '! grep -q "✓ devcontainer" <<<"$OUT"'

echo "=== T10b: installer download fails -> reported, nothing run ==="
H="$(fresh t10b)"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_DOWNLOAD_RESULT=1 FAKE_INSTALLED_VERSION=0.91.0
check "exit zero"            '[[ $RC -eq 0 ]]'
check "reports the download" 'grep -q "could not download the devcontainer installer for v0.91.0" <<<"$OUT"'
check "never runs a script"  '! grep -q "^sh " "$LOG"'
check "temp dir cleaned up"  '[[ -z "$(ls -A "$TMPCASE")" ]]'
check "no binary"            '[[ ! -e "$H/.devcontainers/bin/devcontainer" ]]'

echo "=== T11: installed ahead of the registry -> never downgraded ==="
H="$(fresh t10c 0.92.0)"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.92.0
check "exit zero"          '[[ $RC -eq 0 ]]'
check "explains itself"    'grep -q "is ahead of the registry" <<<"$OUT"'
check "no download"        '! grep -q "raw.githubusercontent.com" "$LOG"'
check "no prompt"          '! grep -q "^confirm" "$LOG"'

echo "=== T11b: HOME containing a space -> still installs ==="
H="$(fresh "t11 spaced")"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0
check "exit zero"               '[[ $RC -eq 0 ]]'
check "installs under that HOME" 'grep -qF -- "--prefix $H/.devcontainers" "$LOG"'
check "reports the version"     'grep -q "✓ devcontainer 0.91.0" <<<"$OUT"'

echo "=== T12: no tty -> install is declined with a reason, not a bash error ==="
H="$(fresh t11)"
rm -f "$LOGS/t11.log"
run_no_tty "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0
check "exit zero"          '[[ $RC -eq 0 ]]'
check "says why"           'grep -q "Skipping devcontainer (no tty for the prompt)." <<<"$OUT"'
check "no raw bash error"  '! grep -q "No such device or address" <<<"$OUT"'
check "no prompt"          '! grep -q "^confirm" "$LOG" 2>/dev/null'
check "no download"        '! grep -q "raw.githubusercontent.com" "$LOG" 2>/dev/null'
check "no binary"          '[[ ! -e "$H/.devcontainers/bin/devcontainer" ]]'

echo "=== T12: no tty + outdated install -> still updates, no prompt needed ==="
H="$(fresh t12 0.90.0)"
run_no_tty "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0
check "exit zero"         '[[ $RC -eq 0 ]]'
check "updates anyway"    'grep -q "Updating devcontainer 0.90.0 -> 0.91.0" <<<"$OUT"'
check "installs 0.91.0"   'grep -q -- "--version 0.91.0" "$LOG"'

echo "=== T13: policy helper ==="
policy() (
  set -uo pipefail
  section() { :; }
  source "$SOURCE_FILE"
  _devcontainer_cli_action "$1" "$2"
)
check "install when absent"      '[[ $(policy "" "0.91.0") == install ]]'
check "skip when current"        '[[ $(policy "0.91.0" "0.91.0") == skip ]]'
check "update when older"        '[[ $(policy "0.90.0" "0.91.0") == update ]]'
check "skip when version unknown" '[[ $(policy "0.91.0" "") == skip ]]'
check "skip when installed ahead" '[[ $(policy "0.92.0" "0.91.0") == skip ]]'
check "update across minor steps" '[[ $(policy "0.9.9" "0.10.0") == update ]]'
check "update prerelease to stable" '[[ $(policy "0.91.0-pre" "0.91.0") == update ]]'
check "skip stable to prerelease" '[[ $(policy "0.91.0" "0.91.0-pre") == skip ]]'

echo "=== T14: wiring ==="
check "installer sources the module"        'grep -q "install/devcontainers.sh" "$TEST_DIR/install.sh"'
check "installer runs the optional step"    'grep -q "install_optional_devcontainer_cli" "$TEST_DIR/install.sh"'
check "shell envs puts it on PATH"          'grep -qx "export PATH=\"\${DEVCONTAINER_PREFIX:-\$HOME/.devcontainers}/bin:\$PATH\"" "$TEST_DIR/config/shell/envs"'

echo "=== T15: a stalled upstream installer is killed by the deadline ==="
H="$(fresh t15)"
SECONDS=0
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALL_SLEEP=30 FAKE_INSTALLED_VERSION=0.91.0 DEVCONTAINER_INSTALL_TIMEOUT=1
ELAPSED=$SECONDS
check "exit zero, the run continues"   '[[ $RC -eq 0 ]]'
check "names the deadline"             'grep -q "the devcontainer installer timed out after 1s" <<<"$OUT"'
check "no false success"               '! grep -q "✓ devcontainer" <<<"$OUT"'
check "stopped near the deadline"      '[[ $ELAPSED -lt 15 ]]'
check "temp dir cleaned up"            '[[ -z "$(ls -A "$TMPCASE")" ]]'
check "killed before it installed"     '[[ ! -e "$H/.devcontainers/bin/devcontainer" ]]'

echo "=== T16: a malformed DEVCONTAINER_INSTALL_TIMEOUT falls back to 600 ==="
H="$(fresh t16)"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0 DEVCONTAINER_INSTALL_TIMEOUT=10m
check "exit zero"             '[[ $RC -eq 0 ]]'
check "names the setting"     'grep -q "is not a whole number of seconds" <<<"$OUT"'
check "installs anyway"       'grep -q "✓ devcontainer 0.91.0" <<<"$OUT"'

echo "=== T17: exported DEVCONTAINER_PREFIX override is honoured ==="
H="$(fresh t17)"
PREFIX="$SANDBOX/custom-devcontainers"
run "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0 DEVCONTAINER_PREFIX="$PREFIX"
check "exit zero"                       '[[ $RC -eq 0 ]]'
check "installs under the override"     'grep -qF -- "--prefix $PREFIX" "$LOG"'
check "binary lands under the override" '[[ -x "$PREFIX/bin/devcontainer" ]]'
check "default HOME prefix untouched"   '[[ ! -e "$H/.devcontainers" ]]'
check "reports the new version"         'grep -q "✓ devcontainer 0.91.0" <<<"$OUT"'

echo "=== T18: timeout missing -> skip before downloading, run continues ==="
H="$(fresh t18)"
run_no_timeout "$H" FAKE_NPM_VERSION=0.91.0 FAKE_INSTALLED_VERSION=0.91.0
check "exit zero"               '[[ $RC -eq 0 ]]'
check "says why on stderr"      'grep -q "Skipping devcontainer (timeout not found)." <<<"$OUT"'
check "no prompt"               '! grep -q "^confirm" "$LOG"'
check "no download"             '! grep -q "raw.githubusercontent.com" "$LOG"'
check "never runs a script"     '! grep -q "^sh " "$LOG"'
check "no binary"               '[[ ! -e "$H/.devcontainers/bin/devcontainer" ]]'
check "temp dir cleaned up"     '[[ -z "$(ls -A "$TMPCASE")" ]]'

echo "=== T19: inherited DEVCONTAINER_* overrides are cleared at startup ==="
if [ "${_DEVCONTAINER_TEST_CHILD:-0}" = 1 ]; then
  check "DEVCONTAINER_PREFIX cleared at startup"           '[[ -z "${DEVCONTAINER_PREFIX:-}" ]]'
  check "DEVCONTAINER_INSTALL_TIMEOUT cleared at startup"  '[[ -z "${DEVCONTAINER_INSTALL_TIMEOUT:-}" ]]'
else
  SENTINEL="$SANDBOX/real-devcontainers"
  if env _DEVCONTAINER_TEST_CHILD=1 DEVCONTAINER_PREFIX="$SENTINEL" \
    DEVCONTAINER_INSTALL_TIMEOUT=1 "$BASH_BIN" "$TEST_DIR/test/devcontainers-test.sh" \
    >"$LOGS/t19-child.out" 2>&1; then
    check "suite passes with an inherited prefix" 'true'
  else
    cat "$LOGS/t19-child.out" >&2
    check "suite passes with an inherited prefix" 'false'
  fi
  check "sentinel prefix untouched" '[[ ! -e "$SENTINEL" ]]'
fi

echo
echo "passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]
