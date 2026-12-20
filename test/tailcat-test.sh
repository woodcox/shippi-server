#!/usr/bin/env bash
#
# Tests for install/tailcat.sh.
#
# Everything is faked: `curl` (the GitHub API and the release downloads), `tar`
# (the release tarball), `sha256sum` (verification), `gum`, and `uname`. The
# interesting cases are the policy ones - never reinstall a current install,
# never downgrade, never install without a verified digest, and never let an
# optional tool abort the whole Shippi run.
#
# Run: ./test/tailcat-test.sh   (needs `script` to provide a pseudo-tty, because
# the module redirects gum's prompt from /dev/tty, and `setsid` for the case
# where there is no terminal at all)

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_FILE="$TEST_DIR/install/tailcat.sh"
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

SANDBOX="$(mktemp -d)" || { echo "Error: could not create the test sandbox" >&2; exit 1; }
trap 'rm -rf "$SANDBOX"' EXIT
BIN="$SANDBOX/bin"
SYSTOOLS="$SANDBOX/systools"
LOGS="$SANDBOX/logs"
RUNNER="$SANDBOX/runner.sh"
mkdir -p "$BIN" "$SYSTOOLS" "$LOGS"

# A PATH holding only the tools the module and the fakes call, so "gum is
# missing" can be simulated on a box where the real gum exists in /usr/bin.
for tool in awk basename cat chmod grep head install ls mkdir mktemp mv rm sort stat tail; do
  ln -s "$(command -v "$tool")" "$SYSTOOLS/$tool"
done

# ---------------------------------------------------------------- fakes
#
# The fakes use #!/bin/bash, not #!/usr/bin/env bash: they run with a PATH of
# BIN:SYSTOOLS and nothing else, so `env` could not find bash to exec.

# uname: reports $FAKE_UNAME_ARCH, so the unsupported-architecture case does
# not depend on the host.
cat >"$BIN/uname" <<'FAKE'
#!/bin/bash
printf '%s\n' "${FAKE_UNAME_ARCH:-aarch64}"
FAKE

# gum: confirm answers with $FAKE_GUM_ANSWER (default 0 = yes).
cat >"$BIN/gum" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"${FAKE_LOG:?}"
exit "${FAKE_GUM_ANSWER:-0}"
FAKE

# curl: the GitHub API answers with $FAKE_LATEST, or fails when it is empty.
# Release downloads are derived from the URL: the tarball gets some bytes, and
# checksums.txt gets a line naming the tarball unless FAKE_NO_CHECKSUM_LINE is
# set. A checksum download can be forced to fail too.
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
  *api.github.com/repos/tailscale/tailcat/releases/latest)
    if [ -z "${FAKE_LATEST:-}" ]; then
      echo "curl: (22) the requested URL returned error: 403" >&2
      exit 22
    fi
    printf '{"tag_name": "v%s"}\n' "$FAKE_LATEST"
    ;;
  *github.com/tailscale/tailcat/releases/download/*)
    [ -n "$out" ] || { echo "curl: no -o destination" >&2; exit 2; }
    rest="${url#*releases/download/}"
    version="${rest%%/*}"
    version="${version#v}"
    asset="${url##*/}"
    case "$asset" in
      checksums.txt)
        if [ "${FAKE_CHECKSUMS_RESULT:-0}" != "0" ]; then
          echo "curl: (22) the requested URL returned error: 404" >&2
          exit 22
        fi
        if [ "${FAKE_NO_CHECKSUM_LINE:-0}" = "1" ]; then
          printf '%s  %s\n' "deadbeef" "tailcat_9.9.9_linux_amd64.tar.gz" >"$out"
        else
          printf '%s  %s\n' "deadbeef" \
            "tailcat_${version}_linux_${FAKE_ASSET_ARCH:-arm64}.tar.gz" >"$out"
        fi
        if [ "${FAKE_DECOY_LINE:-0}" = "1" ]; then
          printf '%s  %s\n' "deadbeef" \
            "tailcat_${version}_linux_${FAKE_ASSET_ARCH:-arm64}xtar.gz" >>"$out"
        fi
        ;;
      *.tar.gz)
        if [ "${FAKE_DOWNLOAD_RESULT:-0}" != "0" ]; then
          echo "curl: (22) the requested URL returned error: 404" >&2
          exit 22
        fi
        printf 'fake tailcat tarball\n' >"$out"
        ;;
      *)
        echo "curl: unexpected asset: $asset" >&2
        exit 3
        ;;
    esac
    ;;
  *)
    echo "curl: unexpected url: $url" >&2
    exit 3
    ;;
esac
FAKE

# tar: extracts the single `tailcat` member by planting a script that reports
# $FAKE_ARTIFACT_VERSION, mimicking the release binary without a real archive.
cat >"$BIN/tar" <<'FAKE'
#!/bin/bash
set -uo pipefail
printf 'tar %s\n' "$*" >>"${FAKE_LOG:?}"
dir=""
want_dir=0
for arg in "$@"; do
  if [ "$want_dir" = 1 ]; then
    dir="$arg"
    want_dir=0
    continue
  fi
  [ "$arg" = "-C" ] && want_dir=1
done
[ -n "$dir" ] || { echo "tar: no -C destination" >&2; exit 4; }
case " $* " in
  *" tailcat "*) ;;
  *) echo "tar: unexpected members: $*" >&2; exit 3 ;;
esac
{
  if [ "${FAKE_ARTIFACT_FAIL:-0}" = "1" ]; then
    printf '#!/bin/bash\n'
    printf 'exit 1\n'
  else
    printf '#!/bin/bash\n'
    printf 'echo "v%s"\n' "${FAKE_ARTIFACT_VERSION:-0.0.0}"
  fi
} >"$dir/tailcat"
chmod +x "$dir/tailcat"
FAKE

# sha256sum: records the call, consumes stdin, and passes unless
# $FAKE_SHA_RESULT is non-zero.
cat >"$BIN/sha256sum" <<'FAKE'
#!/bin/bash
set -uo pipefail
printf 'sha256sum %s\n' "$*" >>"${FAKE_LOG:?}"
if [ "${FAKE_SHA_RESULT:-0}" != "0" ]; then
  while IFS= read -r line; do
    printf '%s: FAILED\n' "${line##* }"
  done
  exit 1
fi
while IFS= read -r line; do
  printf '%s: OK\n' "${line##* }"
done
exit 0
FAKE

# install: records the call and fails with an ENOSPC-style message when
# $FAKE_INSTALL_FAIL is set, otherwise execs the real install (its path is
# baked in here, since the inner PATH has no /usr/bin to look it up in).
REAL_INSTALL="$(command -v install)"
cat >"$BIN/install" <<FAKE
#!/bin/bash
set -uo pipefail
printf 'install %s\n' "\$*" >>"\${FAKE_LOG:?}"
if [ "\${FAKE_INSTALL_FAIL:-0}" = "1" ]; then
  echo "install: failed to copy: No space left on device" >&2
  exit 1
fi
exec "$REAL_INSTALL" "\$@"
FAKE

chmod +x "$BIN/uname" "$BIN/gum" "$BIN/curl" "$BIN/tar" "$BIN/sha256sum" "$BIN/install"

cat >"$RUNNER" <<'RUNNER'
set -uo pipefail
section() { echo "==> $1"; }
detect_arch() {
  local arch
  arch="$(uname -m)"
  case "$arch" in
    aarch64) echo "aarch64" ;;
    x86_64)  echo "x86_64"  ;;
    *)
      echo "ERROR: Unsupported architecture: $arch" >&2
      exit 1
      ;;
  esac
}
github_latest_tag() {
  local repo="$1" body
  body="$(curl -fsSL "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null)" || return 1
  body="${body#*\"tag_name\"}"
  body="${body#*\"}"
  printf '%s\n' "${body%%\"*}"
}
# The module now resolves through the shared _latest_release helper (in
# install/helpers/github.sh); stub it with the same "strip the leading v"
# behaviour so this suite keeps testing tailcat's own policy rather than
# re-testing the shared helper.
_latest_release() {
  local repo="$1" version
  version="$(github_latest_tag "$repo")" || return 1
  printf '%s\n' "${version#v}"
}
source "$SOURCE_FILE"
install_optional_tailcat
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

# fresh <name>: an empty HOME, plus a managed tailcat already installed at
# <version> when one is given.
fresh() {
  local name="$1" version="${2:-}"
  local home="$SANDBOX/homes/$name"

  mkdir -p "$home"
  if [ -n "$version" ]; then
    mkdir -p "$home/.local/bin"
    {
      printf '#!/bin/bash\n'
      printf 'echo "v%s"\n' "$version"
    } >"$home/.local/bin/tailcat"
    chmod +x "$home/.local/bin/tailcat"
  fi
  rm -f "$LOGS/$name.log" "$LOGS/$name.out"
  echo "$home"
}

# ---------------------------------------------------------------- cases

echo "=== T1: nothing installed, prompt accepted -> verified install ==="
H="$(fresh t1)"
run "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"                   '[[ $RC -eq 0 ]]'
check "asks for the install"        'grep -q "^confirm Install tailcat" "$LOG"'
check "downloads the pinned tarball" 'grep -q "releases/download/v0.8.0/tailcat_0.8.0_linux_arm64.tar.gz" "$LOG"'
check "downloads checksums.txt"     'grep -q "releases/download/v0.8.0/checksums.txt" "$LOG"'
check "verifies with sha256sum"     'grep -q "^sha256sum -c -" "$LOG"'
check "extracts only tailcat"       'grep -q "^tar .* tailcat$" "$LOG"'
check "installs 0755"               '[[ -x "$H/.local/bin/tailcat" && $(stat -c %a "$H/.local/bin/tailcat") == 755 ]]'
check "installs to a staged path"   'grep -Fq "$H/.local/bin/tailcat.new." "$LOG"'
check "never installs straight onto the managed path" \
  'dest=$(awk "/^install /{print \$NF}" "$LOG"); [[ $dest != "$H/.local/bin/tailcat" ]]'
check "no staged file left behind"  '[[ -z "$(ls "$H/.local/bin"/tailcat.new.* 2>/dev/null)" ]]'
check "reports the new version"     'grep -q "✓ tailcat 0.8.0" <<<"$OUT"'
check "temp dir cleaned up"         '[[ -z "$(ls -A "$TMPCASE")" ]]'

echo "=== T1b: prompt declined -> nothing installed ==="
H="$(fresh t1b)"
run "$H" FAKE_LATEST=0.8.0 FAKE_GUM_ANSWER=1 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"    '[[ $RC -eq 0 ]]'
check "asked first"  'grep -q "^confirm Install tailcat" "$LOG"'
check "no download"  '! grep -q "releases/download" "$LOG"'
check "no binary"    '[[ ! -e "$H/.local/bin/tailcat" ]]'

echo "=== T2: current install -> no work ==="
H="$(fresh t2 0.8.0)"
run "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"          '[[ $RC -eq 0 ]]'
check "says up to date"    'grep -q "✓ tailcat 0.8.0 already up to date" <<<"$OUT"'
check "no download"        '! grep -q "releases/download" "$LOG"'
check "no prompt"          '! grep -q "^confirm" "$LOG"'
check "managed copy kept"  '[[ -x "$H/.local/bin/tailcat" ]]'

echo "=== T3: older managed version -> update without prompting ==="
H="$(fresh t3 0.7.0)"
run "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"              '[[ $RC -eq 0 ]]'
check "announces the update"   'grep -q "Updating tailcat 0.7.0 -> 0.8.0" <<<"$OUT"'
check "does not ask again"     '! grep -q "^confirm" "$LOG"'
check "downloads 0.8.0"        'grep -q "releases/download/v0.8.0/tailcat_0.8.0_linux_arm64.tar.gz" "$LOG"'
check "reports the new version" 'grep -q "✓ tailcat 0.8.0" <<<"$OUT"'
check "binary reports 0.8.0"   '[[ $("$H/.local/bin/tailcat" --version) == v0.8.0 ]]'

echo "=== T3b: update artifact fails --version -> previous copy kept ==="
H="$(fresh t3b 0.7.0)"
run "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_FAIL=1 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"                    '[[ $RC -eq 0 ]]'
check "reports the probe failure"    'grep -q "staged tailcat failed its --version probe" <<<"$OUT"'
check "keeps v0.7.0"                 '[[ $("$H/.local/bin/tailcat" --version) == v0.7.0 ]]'
check "no staged file left"          '[[ -z "$(ls "$H/.local/bin"/tailcat.new.* 2>/dev/null)" ]]'

echo "=== T3c: install fails (ENOSPC) -> previous copy kept ==="
H="$(fresh t3c 0.7.0)"
run "$H" FAKE_LATEST=0.8.0 FAKE_INSTALL_FAIL=1 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"                    '[[ $RC -eq 0 ]]'
check "reports the install failure"  'grep -q "could not install tailcat to" <<<"$OUT"'
check "keeps v0.7.0"                 '[[ $("$H/.local/bin/tailcat" --version) == v0.7.0 ]]'
check "no staged file left"          '[[ -z "$(ls "$H/.local/bin"/tailcat.new.* 2>/dev/null)" ]]'

echo "=== T4: managed version newer than the release -> never downgraded ==="
H="$(fresh t4 0.9.0)"
run "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"          '[[ $RC -eq 0 ]]'
check "explains itself"    'grep -q "is ahead of the release" <<<"$OUT"'
check "no download"        '! grep -q "releases/download" "$LOG"'
check "no prompt"          '! grep -q "^confirm" "$LOG"'
check "left in place"      '[[ $("$H/.local/bin/tailcat" --version) == v0.9.0 ]]'

echo "=== T5: download fails -> reported, nothing installed ==="
H="$(fresh t5)"
run "$H" FAKE_LATEST=0.8.0 FAKE_DOWNLOAD_RESULT=1 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero, does not abort the run" '[[ $RC -eq 0 ]]'
check "reports the download"              'grep -q "could not download tailcat_0.8.0_linux_arm64.tar.gz" <<<"$OUT"'
check "no binary"                         '[[ ! -e "$H/.local/bin/tailcat" ]]'
check "temp dir cleaned up"               '[[ -z "$(ls -A "$TMPCASE")" ]]'

echo "=== T6: checksum mismatch -> fail closed, nothing installed ==="
H="$(fresh t6)"
run "$H" FAKE_LATEST=0.8.0 FAKE_SHA_RESULT=1 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"              '[[ $RC -eq 0 ]]'
check "reports verification"   'grep -q "sha256 verification failed for tailcat_0.8.0_linux_arm64.tar.gz" <<<"$OUT"'
check "no binary"              '[[ ! -e "$H/.local/bin/tailcat" ]]'
check "never extracts"         '! grep -q "^tar " "$LOG"'
check "temp dir cleaned up"    '[[ -z "$(ls -A "$TMPCASE")" ]]'

echo "=== T7: checksums.txt has no line for the asset -> fail closed ==="
H="$(fresh t7)"
run "$H" FAKE_LATEST=0.8.0 FAKE_NO_CHECKSUM_LINE=1 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"            '[[ $RC -eq 0 ]]'
check "reports the missing line" 'grep -q "no unique entry for tailcat_0.8.0_linux_arm64.tar.gz" <<<"$OUT"'
check "no binary"            '[[ ! -e "$H/.local/bin/tailcat" ]]'
check "never extracts"       '! grep -q "^tar " "$LOG"'
check "temp dir cleaned up"  '[[ -z "$(ls -A "$TMPCASE")" ]]'

echo "=== T7b: decoy checksum line present -> exact match still installs ==="
H="$(fresh t7c)"
run "$H" FAKE_LATEST=0.8.0 FAKE_DECOY_LINE=1 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"               '[[ $RC -eq 0 ]]'
check "reports the new version" 'grep -q "✓ tailcat 0.8.0" <<<"$OUT"'
check "binary reports 0.8.0"    '[[ $("$H/.local/bin/tailcat" --version) == v0.8.0 ]]'
check "no staged file left"     '[[ -z "$(ls "$H/.local/bin"/tailcat.new.* 2>/dev/null)" ]]'

echo "=== T7c: only a decoy line -> no unique entry ==="
H="$(fresh t7d)"
run "$H" FAKE_LATEST=0.8.0 FAKE_NO_CHECKSUM_LINE=1 FAKE_DECOY_LINE=1 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"                '[[ $RC -eq 0 ]]'
check "reports the missing line" 'grep -q "no unique entry for tailcat_0.8.0_linux_arm64.tar.gz" <<<"$OUT"'
check "no binary"                '[[ ! -e "$H/.local/bin/tailcat" ]]'
check "never extracts"           '! grep -q "^tar " "$LOG"'
check "temp dir cleaned up"      '[[ -z "$(ls -A "$TMPCASE")" ]]'

echo "=== T7d: sha256sum missing -> fail closed, nothing installed ==="
H="$(fresh t7b)"
mv "$BIN/sha256sum" "$BIN/sha256sum.off"
run "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
mv "$BIN/sha256sum.off" "$BIN/sha256sum"
check "exit zero"            '[[ $RC -eq 0 ]]'
check "reports sha256sum"    'grep -q "sha256sum not found; refusing to install" <<<"$OUT"'
check "no binary"            '[[ ! -e "$H/.local/bin/tailcat" ]]'
check "never extracts"       '! grep -q "^tar " "$LOG"'
check "temp dir cleaned up"  '[[ -z "$(ls -A "$TMPCASE")" ]]'

echo "=== T8: gum missing + nothing installed -> skip, no download ==="
H="$(fresh t8)"
mv "$BIN/gum" "$BIN/gum.off"
run "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
mv "$BIN/gum.off" "$BIN/gum"
check "exit zero"    '[[ $RC -eq 0 ]]'
check "says why"     'grep -q "Skipping tailcat (gum not found)." <<<"$OUT"'
check "no prompt"    '! grep -q "^confirm" "$LOG"'
check "no download"  '! grep -q "releases/download" "$LOG"'
check "no binary"    '[[ ! -e "$H/.local/bin/tailcat" ]]'

echo "=== T9: no tty -> install declined with a reason, not a bash error ==="
H="$(fresh t9)"
run_no_tty "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"         '[[ $RC -eq 0 ]]'
check "says why"          'grep -q "Skipping tailcat (no tty for the prompt)." <<<"$OUT"'
check "no raw bash error" '! grep -q "No such device or address" <<<"$OUT"'
check "no prompt"         '! grep -q "^confirm" "$LOG" 2>/dev/null'
check "no download"       '! grep -q "releases/download" "$LOG" 2>/dev/null'
check "no binary"         '[[ ! -e "$H/.local/bin/tailcat" ]]'

echo "=== T10: foreign tailcat on PATH -> left alone, nothing downloaded ==="
H="$(fresh t10)"
printf '#!/bin/bash\necho v0.7.0\n' >"$BIN/tailcat"
chmod +x "$BIN/tailcat"
run "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"          '[[ $RC -eq 0 ]]'
check "names the foreign copy" 'grep -q "tailcat found at $BIN/tailcat (not installed by shippi); leaving it" <<<"$OUT"'
check "no download"        '! grep -q "releases/download" "$LOG"'
check "foreign copy untouched" 'grep -q "v0.7.0" "$BIN/tailcat"'
check "no managed binary"  '[[ ! -e "$H/.local/bin/tailcat" ]]'
rm -f "$BIN/tailcat"

echo "=== T11: unsupported architecture -> error, no download ==="
H="$(fresh t11)"
run "$H" FAKE_UNAME_ARCH=armv7l FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"              '[[ $RC -eq 0 ]]'
check "reports the architecture" 'grep -q "unsupported architecture for tailcat" <<<"$OUT"'
check "no network at all"      '[[ ! -s "$LOG" ]]'
check "no binary"              '[[ ! -e "$H/.local/bin/tailcat" ]]'

echo "=== T11b: x86_64 maps to the upstream amd64 asset ==="
H="$(fresh t11b)"
run "$H" FAKE_UNAME_ARCH=x86_64 FAKE_ASSET_ARCH=amd64 FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"             '[[ $RC -eq 0 ]]'
check "downloads amd64"       'grep -q "releases/download/v0.8.0/tailcat_0.8.0_linux_amd64.tar.gz" "$LOG"'
check "reports the version"   'grep -q "✓ tailcat 0.8.0" <<<"$OUT"'

echo "=== T12: update without gum and without a tty -> still updates ==="
H="$(fresh t12 0.7.0)"
mv "$BIN/gum" "$BIN/gum.off"
run_no_tty "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
mv "$BIN/gum.off" "$BIN/gum"
check "exit zero"          '[[ $RC -eq 0 ]]'
check "updates anyway"     'grep -q "Updating tailcat 0.7.0 -> 0.8.0" <<<"$OUT"'
check "no prompt"          '! grep -q "^confirm" "$LOG" 2>/dev/null'
check "downloads 0.8.0"    'grep -q "releases/download/v0.8.0/tailcat_0.8.0_linux_arm64.tar.gz" "$LOG"'
check "binary reports 0.8.0" '[[ $("$H/.local/bin/tailcat" --version) == v0.8.0 ]]'

echo "=== T12b: managed copy fails its probe -> repaired without gum or a tty ==="
H="$(fresh t12b 0.7.0)"
chmod 644 "$H/.local/bin/tailcat"
mv "$BIN/gum" "$BIN/gum.off"
run_no_tty "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
mv "$BIN/gum.off" "$BIN/gum"
check "exit zero"                '[[ $RC -eq 0 ]]'
check "announces the repair"     'grep -q "Repairing tailcat at" <<<"$OUT"'
check "does not ask"             '! grep -q "^confirm" "$LOG" 2>/dev/null'
check "downloads 0.8.0"          'grep -q "releases/download/v0.8.0/tailcat_0.8.0_linux_arm64.tar.gz" "$LOG"'
check "repaired binary"          '[[ $("$H/.local/bin/tailcat" --version) == v0.8.0 ]]'
check "executable again"         '[[ -x "$H/.local/bin/tailcat" ]]'
check "no staged file left"      '[[ -z "$(ls "$H/.local/bin"/tailcat.new.* 2>/dev/null)" ]]'

echo "=== T12c: managed path is a directory -> refused, nothing moved into it ==="
H="$(fresh t12c)"
mkdir -p "$H/.local/bin/tailcat"
run "$H" FAKE_LATEST=0.8.0 FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"                '[[ $RC -eq 0 ]]'
check "says why"                 'grep -q "is a directory; remove it to install tailcat" <<<"$OUT"'
check "no download"              '! grep -q "releases/download" "$LOG"'
check "still a directory"        '[[ -d "$H/.local/bin/tailcat" ]]'
check "nothing moved inside it"  '[[ -z "$(ls -A "$H/.local/bin/tailcat")" ]]'

echo "=== T13: release lookup fails + install present -> left alone ==="
H="$(fresh t13 0.7.0)"
run "$H" FAKE_LATEST="" FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"          '[[ $RC -eq 0 ]]'
check "reports resolution" 'grep -q "could not resolve the latest tailcat release" <<<"$OUT"'
check "says install kept"  'grep -q "tailcat 0.7.0 already installed (could not check for updates)" <<<"$OUT"'
check "no download"        '! grep -q "releases/download" "$LOG"'
check "left in place"      '[[ $("$H/.local/bin/tailcat" --version) == v0.7.0 ]]'

echo "=== T14: release lookup fails + nothing installed -> nothing guessed ==="
H="$(fresh t14)"
run "$H" FAKE_LATEST="" FAKE_ARTIFACT_VERSION=0.8.0
check "exit zero"          '[[ $RC -eq 0 ]]'
check "reports resolution" 'grep -q "could not resolve the latest tailcat release" <<<"$OUT"'
check "no download"        '! grep -q "releases/download" "$LOG"'
check "no binary"          '[[ ! -e "$H/.local/bin/tailcat" ]]'

echo "=== T15: policy helper ==="
policy() (
  set -uo pipefail
  source "$SOURCE_FILE"
  _tailcat_action "$1" "$2" "${3:-}"
)
check "skip when both unknown"    '[[ $(policy "" "") == skip ]]'
check "skip when latest unknown"  '[[ $(policy "0.8.0" "") == skip ]]'
check "install when absent"       '[[ $(policy "" "0.8.0") == install ]]'
check "install when absent, flag clear" '[[ $(policy "" "0.8.0" "") == install ]]'
check "repair when managed but unprobed" '[[ $(policy "" "0.8.0" 1) == repair ]]'
check "skip when current"         '[[ $(policy "0.8.0" "0.8.0") == skip ]]'
check "update when older"         '[[ $(policy "0.7.0" "0.8.0") == update ]]'
check "skip when installed ahead" '[[ $(policy "0.9.0" "0.8.0") == skip ]]'
check "update across minor steps" '[[ $(policy "0.9.9" "0.10.0") == update ]]'

echo "=== T16: wiring ==="
check "installer sources the module"     'grep -q "install/tailcat.sh" "$TEST_DIR/install.sh"'
check "installer runs the optional step" 'grep -q "install_optional_tailcat" "$TEST_DIR/install.sh"'
check "README lists tailcat"             'grep -q "github.com/tailscale/tailcat" "$TEST_DIR/README.md"'

echo
echo "passed: $PASS  failed: $FAIL"
echo "$PASS/$((PASS + FAIL)) passed"
[[ $FAIL -eq 0 ]]
