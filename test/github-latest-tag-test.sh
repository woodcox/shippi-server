#!/usr/bin/env bash
#
# Tests for github_latest_tag() in install/helpers/github.sh.
#
# The function is extracted from install/helpers/github.sh and run in a sandbox
# whose PATH holds only a fake `gh`/`curl` plus the real coreutils it calls
# (timeout, grep, printf), so every case runs without a network or a GitHub
# account.
#
# Run: ./test/github-latest-tag-test.sh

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
FUNCS="$SANDBOX/github_latest_tag.bash"
CURL_LOG="$SANDBOX/curl.log"
mkdir -p "$BIN" "$SYSTOOLS"

# Extract just the function, so the test runs the real code without sourcing
# the whole module (which would also pull in the three helpers).
awk '/^github_latest_tag\(\) \{/{f=1} f{print} f && /^\}$/{exit}' "$HELPERS_SH" >"$FUNCS"

# The real coreutils the function invokes directly, plus sleep for the fakes'
# simulated hangs. printf is a bash builtin, but it is listed so the fake PATH
# carries every name the function calls.
for tool in cat grep printf sleep timeout; do
  ln -s "$(command -v "$tool")" "$SYSTOOLS/$tool"
done

# fake gh: `auth status` honours FAKE_GH_AUTH (1 = authenticated); `api`
# prints FAKE_GH_BODY, sleeps FAKE_GH_SLEEP seconds when set, and exits
# FAKE_GH_RC. It uses #!/bin/bash, not /usr/bin/env, because the inner PATH
# has no `env` to resolve bash through.
cat >"$BIN/gh" <<'FAKE'
#!/bin/bash
set -uo pipefail
case "${1:-}" in
  auth)
    [ "${FAKE_GH_AUTH:-0}" = "1" ] && exit 0
    exit 1
    ;;
  api)
    if [ -n "${FAKE_GH_SLEEP:-}" ]; then
      sleep "${FAKE_GH_SLEEP}"
    fi
    printf '%s\n' "${FAKE_GH_BODY:-}"
    exit "${FAKE_GH_RC:-0}"
    ;;
  *)
    echo "gh: unexpected arguments: $*" >&2
    exit 2
    ;;
esac
FAKE

# fake curl: logs its arguments (so the harness can assert --max-time is
# passed), sleeps FAKE_CURL_SLEEP when set, prints FAKE_CURL_BODY, and exits
# FAKE_CURL_RC.
cat >"$BIN/curl" <<'FAKE'
#!/bin/bash
set -uo pipefail
printf 'curl %s\n' "$*" >>"${CURL_LOG:?}"
if [ -n "${FAKE_CURL_SLEEP:-}" ]; then
  sleep "${FAKE_CURL_SLEEP}"
fi
if [ -n "${FAKE_CURL_BODY_FILE:-}" ]; then
  cat "${FAKE_CURL_BODY_FILE}"
else
  printf '%s\n' "${FAKE_CURL_BODY:-}"
fi
exit "${FAKE_CURL_RC:-0}"
FAKE

chmod +x "$BIN/gh" "$BIN/curl"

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

# run_lookup [env assignments...]: source the extracted function in a subshell
# with the fake PATH and call it, capturing OUT (stdout), ERR (stderr), RC
# (status) and SECS (elapsed milliseconds). env is used so the name=value
# arguments in "$@" become assignments, not commands.
run_lookup() {
  local errfile
  errfile="$SANDBOX/err.$$"
  local start end

  start="$(date +%s%N)"
  OUT="$( env \
    PATH="$BIN:$SYSTOOLS" \
    CURL_LOG="$CURL_LOG" \
    "$@" \
    "$BASH_BIN" -c '
      # install.sh runs with -euo pipefail, and github_latest_tag relies on it
      # (the SIGPIPE case below is only visible with pipefail set).
      set -u
      set -o pipefail
      source "$1"
      github_latest_tag tailscale/tailcat
    ' _ "$FUNCS" \
    2>"$errfile"
  )"
  RC=$?
  end="$(date +%s%N)"
  ERR="$(cat "$errfile")"
  SECS=$(( (end - start) / 1000000 ))
  rm -f "$errfile"
}

# ---------------------------------------------------------------- cases

echo "=== G1: authenticated gh returns the tag ==="
run_lookup FAKE_GH_AUTH=1 FAKE_GH_BODY=v0.8.0
check "exit zero"       '[[ $RC -eq 0 ]]'
check "returns the tag" '[[ $OUT == v0.8.0 ]]'

echo "=== G2: unauthenticated gh falls back to curl ==="
: >"$CURL_LOG"
run_lookup FAKE_GH_AUTH=0 FAKE_CURL_BODY='{"tag_name": "v0.8.0"}'
check "exit zero"       '[[ $RC -eq 0 ]]'
check "returns the tag" '[[ $OUT == v0.8.0 ]]'
check "used curl"       'grep -q "curl " "$CURL_LOG"'

echo "=== G3: curl body without tag_name -> non-zero, empty output ==="
run_lookup FAKE_GH_AUTH=0 FAKE_CURL_BODY='{"message": "Not Found"}'
check "non-zero"     '[[ $RC -ne 0 ]]'
check "empty output" '[[ -z $OUT ]]'

echo "=== G4: curl exits 28 after printing a tag -> non-zero, empty output (regression) ==="
run_lookup FAKE_GH_AUTH=0 FAKE_CURL_BODY='{"tag_name": "v0.8.0"}' FAKE_CURL_RC=28
check "non-zero"     '[[ $RC -ne 0 ]]'
check "empty output" '[[ -z $OUT ]]'

echo "=== G5: gh hangs -> bounded by GITHUB_LOOKUP_TIMEOUT, non-zero under 5s ==="
run_lookup FAKE_GH_AUTH=1 FAKE_GH_SLEEP=10 FAKE_GH_BODY=v0.8.0 GITHUB_LOOKUP_TIMEOUT=1
check "non-zero" '[[ $RC -ne 0 ]]'
check "fast"     '[[ $SECS -lt 5000 ]]'

echo "=== G6: gh error body -> non-zero ==="
run_lookup FAKE_GH_AUTH=1 FAKE_GH_BODY='{"message": "API rate limit exceeded"}' FAKE_GH_RC=1
check "non-zero"     '[[ $RC -ne 0 ]]'
check "empty output" '[[ -z $OUT ]]'

echo "=== G7: the curl call is bounded ==="
: >"$CURL_LOG"
run_lookup FAKE_GH_AUTH=0 FAKE_CURL_BODY='{"tag_name": "v0.8.0"}'
check "passes --max-time"        'grep -q -- "--max-time" "$CURL_LOG"'
check "passes --connect-timeout" 'grep -q -- "--connect-timeout" "$CURL_LOG"'

echo "=== G8: stdout carries only the tag, stderr stays empty ==="
run_lookup FAKE_GH_AUTH=1 FAKE_GH_BODY=v0.8.0
check "tag on stdout only" '[[ $OUT == v0.8.0 && -z $ERR ]]'

echo "=== G9: gh prints null with exit zero -> non-zero, empty output ==="
run_lookup FAKE_GH_AUTH=1 FAKE_GH_BODY=null FAKE_GH_RC=0
check "non-zero"     '[[ $RC -ne 0 ]]'
check "empty output" '[[ -z $OUT ]]'

echo "=== G10: gh prints an empty tag with exit zero -> non-zero, empty output ==="
run_lookup FAKE_GH_AUTH=1 FAKE_GH_BODY='' FAKE_GH_RC=0
check "non-zero"     '[[ $RC -ne 0 ]]'
check "empty output" '[[ -z $OUT ]]'

echo "=== G11: multi-line body bigger than a pipe buffer -> tag still returned (regression) ==="
BIG="$SANDBOX/big-release.json"
{
  printf '{\n  "tag_name": "v0.8.0",\n  "body": "release notes",\n'
  awk 'BEGIN { for (i = 0; i < 100000; i++) printf "  \"filler-%d\": \"value\",\n", i }'
  printf '  "draft": false\n}\n'
} >"$BIG"
check "body exceeds 64 KiB" '[[ $(wc -c <"$BIG") -gt 200000 ]]'
run_lookup FAKE_GH_AUTH=0 FAKE_CURL_BODY_FILE="$BIG"
check "exit zero"       '[[ $RC -eq 0 ]]'
check "returns the tag" '[[ $OUT == v0.8.0 ]]'

echo
echo "passed: $PASS  failed: $FAIL"
echo "$PASS/$((PASS + FAIL)) passed"
[[ $FAIL -eq 0 ]]
