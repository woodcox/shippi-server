#!/usr/bin/env bash
#
# Tests for install/n8n.sh.
#
# Everything is faked: docker (with a compose plugin and daemon probe), gum,
# tailscale, curl and openssl. The interesting cases are the safety rails:
# never publish 0.0.0.0, never prompt when Docker is absent or unreachable,
# never rewrite a stack the user may have edited, and still leave a usable
# loopback-only stack when the host has no tailnet.
#
# Run: ./test/n8n-test.sh   (needs `script` to provide a pseudo-tty for the
# prompt cases, and `setsid` to drop the controlling terminal for the no-tty
# case)

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_FILE="$TEST_DIR/install/n8n.sh"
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
REAL_CMP="$(command -v cmp)"

SANDBOX="$(mktemp -d)" || { echo "Error: could not create the test sandbox" >&2; exit 1; }
trap 'rm -rf "$SANDBOX"' EXIT
BIN="$SANDBOX/bin"
SYSTOOLS="$SANDBOX/systools"
LOGS="$SANDBOX/logs"
HOMES="$SANDBOX/homes"
RUNNER="$SANDBOX/runner.sh"
mkdir -p "$BIN" "$SYSTOOLS" "$LOGS" "$HOMES"

# A PATH holding only the tools the module and the fakes call, so "docker is
# missing" and "tailscale is missing" can be simulated on a box that has them.
for tool in awk cat chmod head mkdir mktemp mv rm sed sleep stat tail touch; do
  ln -s "$(command -v "$tool")" "$SYSTOOLS/$tool"
done

# ---------------------------------------------------------------- fakes
#
# The fakes use #!/bin/bash, not #!/usr/bin/env bash: they run with a PATH of
# BIN:SYSTOOLS and nothing else, so `env` could not find bash to exec.

# docker: logs every argv, answers `compose version`, honours the daemon probe
# result, and records `compose ... up -d` by touching a marker.
cat >"$BIN/docker" <<'FAKE'
#!/bin/bash
set -uo pipefail
printf 'docker %s\n' "$*" >>"${FAKE_DOCKER_LOG:?}"

case "${1:-}" in
  compose)
    if [ "${2:-}" = version ]; then
      exit 0
    fi
    up=0
    detach=0
    for arg in "$@"; do
      [ "$arg" = up ] && up=1
      [ "$arg" = -d ] && detach=1
    done
    if [ "$up" = 1 ] && [ "$detach" = 1 ]; then
      touch "${FAKE_UP_MARKER:?}"
      exit "${FAKE_UP_RC:-0}"
    fi
    exit 0
    ;;
  info)
    exit "${FAKE_DOCKER_INFO_RC:-0}"
    ;;
  volume)
    exit "${FAKE_VOLUME_RC:-1}"
    ;;
  *)
    exit 0
    ;;
esac
FAKE

# gum: confirm answers with $FAKE_GUM_ANSWER (default 0 = yes) and logs the
# call, so "did not prompt" can be asserted.
cat >"$BIN/gum" <<'FAKE'
#!/bin/bash
set -uo pipefail
printf 'gum %s\n' "$*" >>"${FAKE_GUM_LOG:?}"
case "${1:-}" in
  confirm) exit "${FAKE_GUM_ANSWER:-0}" ;;
  *) exit 1 ;;
esac
FAKE

# tailscale: ip -4 prints $FAKE_TAILNET_IP when set and exits with
# $FAKE_TAILSCALE_RC.
cat >"$BIN/tailscale" <<'FAKE'
#!/bin/bash
set -uo pipefail
if [ "${1:-}" = ip ] && [ "${2:-}" = -4 ]; then
  if [ -n "${FAKE_TAILNET_IP:-}" ]; then
    printf '%s\n' "$FAKE_TAILNET_IP"
  fi
  exit "${FAKE_TAILSCALE_RC:-0}"
fi
exit 1
FAKE

# curl: silent, and reports $FAKE_CURL_RC (default success).
cat >"$BIN/curl" <<'FAKE'
#!/bin/bash
set -uo pipefail
exit "${FAKE_CURL_RC:-0}"
FAKE

# openssl: a fixed 64-hex key, so the .env key shape is easy to assert.
cat >"$BIN/openssl" <<'FAKE'
#!/bin/bash
set -uo pipefail
printf '%s\n' "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
FAKE

chmod +x "$BIN/docker" "$BIN/gum" "$BIN/tailscale" "$BIN/curl" "$BIN/openssl"

# ------------------------------------------------------------------ plumbing

cat >"$RUNNER" <<'RUNNER'
set -uo pipefail
section() { printf '==> %s\n' "$1"; }
source "$SOURCE_FILE"
install_optional_n8n
RUNNER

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

# run <name> [env assignments...]: source the module in a throwaway HOME, run
# the installer under a pseudo-tty, and expose the outcome through RC, OUT,
# STACK, DOCKER_LOG, GUM_LOG and UP_MARKER.
run() {
  local name="$1"
  shift || true

  local home="$HOMES/$name"
  local stack="$home/stacks/n8n"
  local tmp="$SANDBOX/tmp/$name"
  mkdir -p "$home" "$tmp"

  (
    export HOME="$home" PATH="$BIN:$SYSTOOLS" TMPDIR="$tmp"
    export SHIPPI_N8N_STACK_DIR="$stack" SOURCE_FILE="$SOURCE_FILE"
    export FAKE_DOCKER_LOG="$LOGS/$name.docker.log"
    export FAKE_GUM_LOG="$LOGS/$name.gum.log"
    export FAKE_UP_MARKER="$LOGS/$name.up"
    # shellcheck disable=SC2163 # KEY=value pairs are passed through on purpose
    for arg in "$@"; do export "$arg"; done
    "$SCRIPT_BIN" -qec "$(printf %q "$BASH_BIN") $(printf %q "$RUNNER")" /dev/null
  ) >"$LOGS/$name.out" 2>&1

  RC=$?
  OUT="$(cat "$LOGS/$name.out")"
  STACK="$stack"
  DOCKER_LOG="$LOGS/$name.docker.log"
  GUM_LOG="$LOGS/$name.gum.log"
  UP_MARKER="$LOGS/$name.up"
}

# run_no_tty <name> [env assignments...]: the same run, detached from any
# controlling terminal so /dev/tty cannot be opened - a piped install.
run_no_tty() {
  local name="$1"
  shift || true

  local home="$HOMES/$name"
  local stack="$home/stacks/n8n"
  local tmp="$SANDBOX/tmp/$name"
  mkdir -p "$home" "$tmp"

  (
    export HOME="$home" PATH="$BIN:$SYSTOOLS" TMPDIR="$tmp"
    export SHIPPI_N8N_STACK_DIR="$stack" SOURCE_FILE="$SOURCE_FILE"
    export FAKE_DOCKER_LOG="$LOGS/$name.docker.log"
    export FAKE_GUM_LOG="$LOGS/$name.gum.log"
    export FAKE_UP_MARKER="$LOGS/$name.up"
    # shellcheck disable=SC2163 # KEY=value pairs are passed through on purpose
    for arg in "$@"; do export "$arg"; done
    # --wait: without it setsid may fork and return before the child exits,
    # and the assertions below would race its output.
    "$SETSID_BIN" --wait "$BASH_BIN" "$RUNNER" </dev/null
  ) >"$LOGS/$name.out" 2>&1

  RC=$?
  OUT="$(cat "$LOGS/$name.out")"
  STACK="$stack"
  DOCKER_LOG="$LOGS/$name.docker.log"
  GUM_LOG="$LOGS/$name.gum.log"
  UP_MARKER="$LOGS/$name.up"
}

# The pure policy helpers can be exercised without any of the above.
# shellcheck source=../install/n8n.sh
source "$SOURCE_FILE"

# ------------------------------------------------------------------- the tests

echo "=== T1: compose with a tailnet IP ==="
YAML_TAILNET="$(_n8n_compose_yaml "100.64.0.10" "5678")"
check "compose with a tailnet IP binds loopback and the tailnet address, and not 0.0.0.0" \
  'grep -Fq "127.0.0.1:5678:5678" <<<"$YAML_TAILNET" && grep -Fq "100.64.0.10:5678:5678" <<<"$YAML_TAILNET" && [[ $YAML_TAILNET != *"0.0.0.0"* ]]'

echo "=== T2: compose without a tailnet IP ==="
YAML_LOOPBACK="$(_n8n_compose_yaml "" "5678")"
check "compose without a tailnet IP binds loopback only" \
  'grep -Fq "127.0.0.1:5678:5678" <<<"$YAML_LOOPBACK" && [[ $(grep -Fc ":5678:5678" <<<"$YAML_LOOPBACK") -eq 1 ]] && [[ $YAML_LOOPBACK != *"0.0.0.0"* ]]'

echo "=== T3: pinned image ==="
check "compose pins the image by tag and digest" \
  'grep -Fq "docker.n8n.io/n8nio/n8n:3.5.4@sha256:711ef4abc9c40831af146ee4ee462761af299e24b204d05544f1f95acb325da2" <<<"$YAML_TAILNET"'

echo "=== T4: prompt declined ==="
run t4 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=1
check "declining the prompt writes nothing" \
  '[[ ! -e "$STACK/compose.yaml" && ! -e "$STACK/.env" ]]'

echo "=== T5: prompt accepted ==="
run t5 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0
check "accepting writes compose.yaml and .env" \
  '[[ -f "$STACK/compose.yaml" && -f "$STACK/.env" ]]'

echo "=== T6: .env shape ==="
run t6 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0
check ".env is 0600 and holds a 64-hex-char key" \
  '[[ $(stat -c %a "$STACK/.env") == 600 ]] && grep -Eq "^N8N_ENCRYPTION_KEY=[0-9a-f]{64}$" "$STACK/.env"'

echo "=== T7: stack started ==="
run t7 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0
check "accepting starts the stack exactly once" \
  '[[ $(grep -Fc "up -d" "$DOCKER_LOG") -eq 1 && -e "$UP_MARKER" ]]'

echo "=== T8: rerun is idempotent ==="
run t8 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0
cp "$STACK/.env" "$SANDBOX/t8.env.first"
run t8 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0
check "a second run leaves an existing stack untouched (no second up, .env byte-identical)" \
  '[[ $(grep -Fc "up -d" "$DOCKER_LOG") -eq 1 ]] && "$REAL_CMP" -s "$STACK/.env" "$SANDBOX/t8.env.first"'

echo "=== T9: docker missing ==="
mv "$BIN/docker" "$BIN/docker.off"
run t9 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0
mv "$BIN/docker.off" "$BIN/docker"
check "no docker means no prompt and no files" \
  '[[ ! -e "$STACK/compose.yaml" && ! -e "$STACK/.env" ]] && [[ ! -s "$GUM_LOG" ]]'

echo "=== T10: docker daemon unreachable ==="
run t10 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0 FAKE_DOCKER_INFO_RC=1
check "docker the user cannot reach is skipped without writing files" \
  '[[ ! -e "$STACK/compose.yaml" && ! -e "$STACK/.env" ]]'

echo "=== T11: no tailscale ==="
mv "$BIN/tailscale" "$BIN/tailscale.off"
run t11 FAKE_GUM_ANSWER=0
mv "$BIN/tailscale.off" "$BIN/tailscale"
check "no tailscale still produces a usable loopback-only stack" \
  '[[ -f "$STACK/compose.yaml" && -f "$STACK/.env" ]] && grep -Fq "127.0.0.1:5678:5678" "$STACK/compose.yaml" && [[ $(grep -Fc ":5678:5678" "$STACK/compose.yaml") -eq 1 ]] && grep -Fq "N8N_HOST=localhost" "$STACK/.env"'

echo "=== T12: no tty ==="
run_no_tty t12 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0
check "no tty skips without writing files" \
  '[[ ! -e "$STACK/compose.yaml" && ! -e "$STACK/.env" ]] && [[ ! -s "$GUM_LOG" ]]'

echo "=== T13: bad port ==="
run t13 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0 SHIPPI_N8N_PORT=56:78
check "an invalid port is rejected before any prompt or write" \
  '[[ ! -e "$STACK/compose.yaml" && ! -e "$STACK/.env" ]] && [[ ! -s "$GUM_LOG" ]]'

echo "=== T14: octal port ==="
run t14 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0 SHIPPI_N8N_PORT=01024
check "a leading-zero port is read as decimal 1024, not octal 532" \
  '[[ -f "$STACK/compose.yaml" ]] && grep -Fq "127.0.0.1:1024:5678" "$STACK/compose.yaml" && [[ $(grep -Fc ":532:" "$STACK/compose.yaml") -eq 0 ]]'

echo "=== T15: octal-ish port does not crash ==="
run t15 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0 SHIPPI_N8N_PORT=01099
check "01099 is written as 1099 instead of dying on base-8 arithmetic" \
  '[[ -f "$STACK/compose.yaml" ]] && grep -Fq "127.0.0.1:1099:5678" "$STACK/compose.yaml"'

echo "=== T16: out-of-range port ==="
run t16 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0 SHIPPI_N8N_PORT=65536
check "a port above 65535 is rejected before any prompt or write" \
  '[[ ! -e "$STACK/compose.yaml" && ! -e "$STACK/.env" ]] && [[ ! -s "$GUM_LOG" ]]'

echo "=== T17: repair a stack with no .env ==="
mkdir -p "$HOMES/t17/stacks/n8n"
printf '%s\n' \
  "# marker: machine-side edit" \
  "services:" \
  "  n8n:" \
  "    image: docker.n8n.io/n8nio/n8n:9.9.9@sha256:deadbeef" \
  "    ports:" \
  "      - \"127.0.0.1:15679:5678\"" \
  >"$HOMES/t17/stacks/n8n/compose.yaml"
cp "$HOMES/t17/stacks/n8n/compose.yaml" "$SANDBOX/t17.compose.seed"
run t17 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0
check "a compose-only stack keeps its compose.yaml byte-identical, gains .env on the preserved port and starts once" \
  '[[ -f "$STACK/.env" ]] && grep -Fq "N8N_HOST=100.64.0.10" "$STACK/.env" && grep -Fq "N8N_WEBHOOK_URL=http://100.64.0.10:15679/" "$STACK/.env" && "$REAL_CMP" -s "$STACK/compose.yaml" "$SANDBOX/t17.compose.seed" && [[ $(grep -Fc "up -d" "$DOCKER_LOG") -eq 1 ]]'

echo "=== T18: no .env but an initialized volume ==="
mkdir -p "$HOMES/t18/stacks/n8n"
printf '%s\n' \
  "services:" \
  "  n8n:" \
  "    image: docker.n8n.io/n8nio/n8n:9.9.9@sha256:deadbeef" \
  >"$HOMES/t18/stacks/n8n/compose.yaml"
run t18 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0 FAKE_VOLUME_RC=0
check "an existing data volume without .env is refused instead of getting a new key" \
  '[[ ! -e "$STACK/.env" ]] && [[ $(grep -Fc "up -d" "$DOCKER_LOG") -eq 0 ]] && [[ ! -e "$UP_MARKER" ]] && grep -Fq "Restore .env from backup" <<<"$OUT"'

echo "=== T19: oversized decimal port ==="
run t19 FAKE_TAILNET_IP=100.64.0.10 FAKE_GUM_ANSWER=0 SHIPPI_N8N_PORT=18446744073709557294
check "an oversized decimal port is rejected before any prompt or write" \
  '[[ ! -e "$STACK/compose.yaml" && ! -e "$STACK/.env" ]] && [[ ! -s "$GUM_LOG" ]]'

echo "=== T20: wiring ==="
check "installer sources the module" \
  'grep -Fq "install/n8n.sh" "$TEST_DIR/install.sh"'
check "installer runs the optional step" \
  'grep -Fq "install_optional_n8n" "$TEST_DIR/install.sh"'
check "README lists n8n" \
  'grep -Fq "docs.n8n.io" "$TEST_DIR/README.md"'

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
