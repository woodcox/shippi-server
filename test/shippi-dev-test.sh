#!/bin/bash
#
# Tests for bin/shippi-dev.
#
# The script is run as a subprocess with a sandbox PATH, so what is under test
# is the real command line: docker and the devcontainer CLI and Fresh are
# fakes that record what they were called with. The cases are the ones that
# decide whether a project actually spins up - finding the CLI off PATH,
# writing a config only when told to, the arguments to `devcontainer up`, and
# Fresh starting with the CLI on its PATH.
#
# Run: ./test/shippi-dev-test.sh

set -uo pipefail

# Clear an inherited prefix: bin/shippi-dev falls back to
# $DEVCONTAINER_PREFIX/bin/devcontainer, so a real installation on the host
# would be picked up by the "CLI missing everywhere" cases instead of the
# sandbox fake, and the real CLI would run against the sandbox HOME.
unset DEVCONTAINER_PREFIX

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT_BIN_PATH="$TEST_DIR/bin/shippi-dev"
PASS=0
FAIL=0

BASH_BIN="$(command -v bash)"
SETSID_BIN="$(command -v setsid || true)"
SCRIPT_BIN="$(command -v script || true)"

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
BIN="$SANDBOX/bin"
SYSTOOLS="$SANDBOX/systools"
LOGS="$SANDBOX/logs"
mkdir -p "$BIN" "$SYSTOOLS" "$LOGS"

# A PATH holding only what the script calls. bash lives outside it, because a
# shebang of #!/usr/bin/env bash would need env and bash here.
for tool in mkdir cat; do
  ln -s "$(command -v "$tool")" "$SYSTOOLS/$tool"
done

# ---------------------------------------------------------------- fakes
#
# Every fake takes #!/bin/bash for the reason above.

# docker: present and reachable unless FAKE_DOCKER_INFO=1.
cat >"$BIN/docker" <<'FAKE'
#!/bin/bash
printf 'docker %s\n' "$*" >>"${FAKE_LOG:?}"
if [ "$1" = "info" ] && [ "${FAKE_DOCKER_INFO:-0}" != "0" ]; then
  exit 1
fi
exit 0
FAKE

# devcontainer: records every call as a joined line for simple matches, and
# each argument on its own line beside it so a test can prove that a path
# stayed one argument. `up` fails with FAKE_UP_RESULT, `exec` prints a marker.
cat >"$BIN/devcontainer" <<'FAKE'
#!/bin/bash
printf 'devcontainer %s\n' "$*" >>"${FAKE_LOG:?}"
{
  printf 'INVOCATION %s\n' "$1"
  for arg in "$@"; do printf 'ARG %s\n' "$arg"; done
} >>"${FAKE_LOG:?}.argv"
case "$1" in
  up)
    if [ "${FAKE_UP_RESULT:-0}" != "0" ]; then
      echo "devcontainer: build failed" >&2
      exit "${FAKE_UP_RESULT}"
    fi
    printf '{"outcome":"success"}\n'
    ;;
  exec)
    echo "SHELL-IN-CONTAINER"
    ;;
esac
exit 0
FAKE

# fresh: records its working directory and PATH, which is how the test proves
# the helper handed the editor a PATH with the CLI prefix on it. The exact cwd
# and argv go in side files so paths with newlines stay distinguishable and do
# not collide with the devcontainer fake's argument log.
cat >"$BIN/fresh" <<'FAKE'
#!/bin/bash
printf 'fresh cwd=%s path=%s\n' "$PWD" "$PATH" >>"${FAKE_LOG:?}"
printf '%s' "$PWD" >"${FAKE_LOG:?}.fresh.cwd"
printf 'fresh argv=%s\n' "$*" >>"${FAKE_LOG:?}.fresh.argv"
exit 0
FAKE

# gum: answers with FAKE_GUM_ANSWER (default yes) when it can open /dev/tty.
cat >"$BIN/gum" <<'FAKE'
#!/bin/bash
printf 'gum %s\n' "$*" >>"${FAKE_LOG:?}"
exit "${FAKE_GUM_ANSWER:-0}"
FAKE

chmod +x "$BIN/docker" "$BIN/devcontainer" "$BIN/fresh" "$BIN/gum"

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

# new_home <name>: an empty HOME, with the CLI installed at the Shippi prefix
# only when a second argument is given.
new_home() {
  local name="$1" with_cli="${2:-}"
  local home="$SANDBOX/homes/$name"

  mkdir -p "$home"
  if [ -n "$with_cli" ]; then
    mkdir -p "$home/.devcontainers/bin"
    cp "$BIN/devcontainer" "$home/.devcontainers/bin/devcontainer"
  fi
  echo "$home"
}

# new_project <name> [config]: a project dir, with a .devcontainer config when
# asked for.
new_project() {
  local name="$1" config="${2:-}"
  local dir="$SANDBOX/projects/$name"

  mkdir -p "$dir"
  if [ "$config" = "devcontainer" ]; then
    mkdir -p "$dir/.devcontainer"
    printf '{"image":"alpine:3.20"}\n' >"$dir/.devcontainer/devcontainer.json"
  elif [ "$config" = "single-file" ]; then
    printf '{"image":"alpine:3.20"}\n' >"$dir/.devcontainer.json"
  fi
  echo "$dir"
}

# run <home> [args...]: run the script from a neutral directory, capturing
# output in $OUT, the call log in $LOG, and the status in $RC.
run() {
  local home="$1"
  shift

  LOG="$LOGS/case-$RANDOM.log"
  : >"$LOG"
  : >"$LOG.argv"
  OUT="$(cd / && env HOME="$home" PATH="$BIN:$SYSTOOLS" FAKE_LOG="$LOG" \
    "$BASH_BIN" "$SCRIPT_BIN_PATH" "$@" 2>&1)"
  RC=$?
}

# run_in <dir> <home> [args...]: the same, but with the current directory set,
# for the "path defaults to here" case.
run_in() {
  local dir="$1" home="$2"
  shift 2

  LOG="$LOGS/case-$RANDOM.log"
  : >"$LOG"
  : >"$LOG.argv"
  OUT="$(cd "$dir" && env HOME="$home" PATH="$BIN:$SYSTOOLS" FAKE_LOG="$LOG" \
    "$BASH_BIN" "$SCRIPT_BIN_PATH" "$@" 2>&1)"
  RC=$?
}

# run_no_tty <home> [args...]: no controlling terminal, as in a piped run.
run_no_tty() {
  local home="$1"
  shift

  LOG="$LOGS/case-$RANDOM.log"
  : >"$LOG"
  : >"$LOG.argv"
  OUT="$(cd / && env HOME="$home" PATH="$BIN:$SYSTOOLS" FAKE_LOG="$LOG" \
    "$SETSID_BIN" --wait "$BASH_BIN" "$SCRIPT_BIN_PATH" "$@" </dev/null 2>&1)"
  RC=$?
}

# ---------------------------------------------------------------- cases

echo "=== T1: docker missing -> loud failure, nothing else touched ==="
H="$(new_home t1)"
P="$(new_project t1 devcontainer)"
mv "$BIN/docker" "$BIN/docker.off"
run "$H" "$P"
mv "$BIN/docker.off" "$BIN/docker"
check "exit non-zero"          '[[ $RC -eq 1 ]]'
check "says what is missing"   'grep -q "docker is not installed" <<<"$OUT"'
check "never calls the CLI"    '[[ ! -s "$LOG" ]]'

echo "=== T2: CLI missing everywhere -> tells you how to get it ==="
H="$(new_home t2)"
P="$(new_project t2 devcontainer)"
mv "$BIN/devcontainer" "$BIN/devcontainer.off"
run "$H" "$P"
mv "$BIN/devcontainer.off" "$BIN/devcontainer"
check "exit non-zero"            '[[ $RC -eq 1 ]]'
check "names install.sh"         'grep -q "run install.sh and accept" <<<"$OUT"'
check "no up attempted"          '! grep -q "^devcontainer up" "$LOG"'

echo "=== T3: CLI only under ~/.devcontainers/bin is found ==="
H="$(new_home t3 with-cli)"
P="$(new_project t3 devcontainer)"
mv "$BIN/devcontainer" "$BIN/devcontainer.off"
run "$H" "$P"
mv "$BIN/devcontainer.off" "$BIN/devcontainer"
check "exit zero"                 '[[ $RC -eq 0 ]]'
check "uses the prefixed CLI"     'grep -q "^devcontainer up --workspace-folder $P$" "$LOG"'
check "opens Fresh"               'grep -q "^fresh cwd=$P " "$LOG"'

echo "=== T4: no config, no tty -> stops instead of writing into the repo ==="
H="$(new_home t4)"
P="$(new_project t4)"
if [ -n "$SETSID_BIN" ]; then
  run_no_tty "$H" "$P"
  check "exit non-zero"           '[[ $RC -eq 1 ]]'
  check "says --yes is the way"   'grep -q "rerun with --yes" <<<"$OUT"'
  check "wrote nothing"           '[[ ! -e "$P/.devcontainer/devcontainer.json" ]]'
  check "started nothing"         '! grep -q "^devcontainer " "$LOG"'
else
  echo "skip: no setsid"
fi

echo "=== T5: --yes scaffolds a starter config and starts the project ==="
H="$(new_home t5)"
P="$(new_project t5)"
run "$H" --yes "$P"
check "exit zero"                 '[[ $RC -eq 0 ]]'
check "wrote the config"          '[[ -f "$P/.devcontainer/devcontainer.json" ]]'
check "config is valid JSONC"     'grep -v "^[[:space:]]*//" "$P/.devcontainer/devcontainer.json" | jq -e . >/dev/null'
check "uses a multi-arch image"   'grep -q "mcr.microsoft.com/devcontainers/base" "$P/.devcontainer/devcontainer.json"'
check "post-create is argv form"  'grep -q "\"postCreateCommand\": \\[" "$P/.devcontainer/devcontainer.json"'
check "keeps the container string literal" 'grep -qF "\${containerWorkspaceFolder}" "$P/.devcontainer/devcontainer.json"'
check "names the project"         'grep -q "\"name\": \"$(basename "$P")\"" "$P/.devcontainer/devcontainer.json"'
check "reports the write"         'grep -q "wrote .*devcontainer.json" <<<"$OUT"'
check "built the container"       'grep -q "^devcontainer up --workspace-folder $P$" "$LOG"'

echo "=== T5b: it does not overwrite an edited config on the next run ==="
printf '// edited\n' >>"$P/.devcontainer/devcontainer.json"
run "$H" --yes "$P"
check "exit zero"                 '[[ $RC -eq 0 ]]'
check "config left alone"         'grep -q "// edited" "$P/.devcontainer/devcontainer.json"'
check "no second write"           '! grep -q "wrote .*devcontainer.json" <<<"$OUT"'

echo "=== T5c: a name with a quote is left out of the config, not escaped ==="
H="$(new_home t5c)"
P="$(new_project 't5c odd "quote"')"
run "$H" --yes "$P"
check "exit zero"              '[[ $RC -eq 0 ]]'
check "still valid JSONC"      'grep -v "^[[:space:]]*//" "$P/.devcontainer/devcontainer.json" | jq -e . >/dev/null'
check "no name key"            '! grep -q "\"name\":" "$P/.devcontainer/devcontainer.json"'

echo "=== T5d: a control character in the name is left out, not written raw ==="
H="$(new_home t5d)"
P="$(new_project $'t5d bad\x01name')"
run "$H" --yes "$P"
check "exit zero"              '[[ $RC -eq 0 ]]'
check "still valid JSONC"      'grep -v "^[[:space:]]*//" "$P/.devcontainer/devcontainer.json" | jq -e . >/dev/null'
check "no name key"            '! grep -q "\"name\":" "$P/.devcontainer/devcontainer.json"'
check "no raw control byte"    '! grep -qP "[\x00-\x08\x0b-\x1f]" "$P/.devcontainer/devcontainer.json" 2>/dev/null'

echo "=== T5e: a name with an invalid UTF-8 byte is left out, not written raw ==="
H="$(new_home t5e)"
P="$(new_project $'t5e bad\xffname')"
run "$H" --yes "$P"
check "exit zero"              '[[ $RC -eq 0 ]]'
check "still valid JSONC"      'grep -v "^[[:space:]]*//" "$P/.devcontainer/devcontainer.json" | jq -e . >/dev/null'
check "no name key"            '! grep -q "\"name\":" "$P/.devcontainer/devcontainer.json"'

echo "=== T6: existing config, no --yes, no gum -> starts without asking ==="
H="$(new_home t6)"
P="$(new_project t6 devcontainer)"
mv "$BIN/gum" "$BIN/gum.off"
run "$H" "$P"
mv "$BIN/gum.off" "$BIN/gum"
check "exit zero"                 '[[ $RC -eq 0 ]]'
check "no config write"           '! grep -q "wrote .*devcontainer.json" <<<"$OUT"'
check "built the container"       'grep -q "^devcontainer up " "$LOG"'

echo "=== T7: --rebuild asks the CLI to replace the container ==="
H="$(new_home t7)"
P="$(new_project t7 devcontainer)"
run "$H" "$P"
check "plain run reuses"          'grep -q "^devcontainer up --workspace-folder $P$" "$LOG"'
check "plain run passes no flag"  '! grep -q "remove-existing-container" "$LOG"'
run "$H" --rebuild "$P"
check "rebuild passes the flag"   'grep -q "^devcontainer up --workspace-folder $P --remove-existing-container$" "$LOG"'

echo "=== T8: --shell opens a shell and never starts Fresh ==="
H="$(new_home t8)"
P="$(new_project t8 devcontainer)"
run "$H" --shell "$P"
check "exit zero"                 '[[ $RC -eq 0 ]]'
check "execs a login shell"       'grep -q "^devcontainer exec --workspace-folder $P sh -l$" "$LOG"'
check "the shell ran there"       'grep -q "SHELL-IN-CONTAINER" <<<"$OUT"'
check "no editor launched"        '! grep -q "^fresh " "$LOG"'

echo "=== T9: the editor starts in the project with the CLI on PATH ==="
H="$(new_home t9 with-cli)"
P="$(new_project t9 devcontainer)"
mv "$BIN/devcontainer" "$BIN/devcontainer.off"
run "$H" "$P"
mv "$BIN/devcontainer.off" "$BIN/devcontainer"
check "exit zero"                     '[[ $RC -eq 0 ]]'
check "editor cwd is the project"     'grep -q "^fresh cwd=$P " "$LOG"'
check "editor PATH has the prefix"    'grep -q "^fresh cwd=.*path=$H/.devcontainers/bin:" "$LOG"'
check "says Fresh will offer attach"  'grep -q "Reopen in Container" <<<"$OUT"'

echo "=== T9b: a CLI already on PATH is the one Fresh is handed ==="
H="$(new_home t9b with-cli)"
P="$(new_project t9b devcontainer)"
run "$H" "$P"
check "exit zero"                     '[[ $RC -eq 0 ]]'
check "editor PATH starts at the CLI"  'grep -q "^fresh cwd=$P path=$BIN:" "$LOG"'
check "prefix is not put in front"     '! grep -q "^fresh cwd=.*path=$H/.devcontainers" "$LOG"'

echo "=== T10: Fresh missing -> container stays up, command still fails ==="
H="$(new_home t10)"
P="$(new_project t10 devcontainer)"
mv "$BIN/fresh" "$BIN/fresh.off"
run "$H" "$P"
mv "$BIN/fresh.off" "$BIN/fresh"
check "exit non-zero"              '[[ $RC -eq 1 ]]'
check "says Fresh is missing"      'grep -q "Fresh is not installed" <<<"$OUT"'
check "offers a shell"             'grep -q "exec --workspace-folder .* sh -l" <<<"$OUT"'
check "the container was built"    'grep -q "^devcontainer up " "$LOG"'

echo "=== T11: a failed build stops before the editor opens ==="
H="$(new_home t11)"
P="$(new_project t11 devcontainer)"
run "$H" "$P"
check "baseline succeeds"          '[[ $RC -eq 0 ]]'
LOG="$LOGS/case-$RANDOM.log"
: >"$LOG"
: >"$LOG.argv"
OUT="$(cd / && env HOME="$H" PATH="$BIN:$SYSTOOLS" FAKE_LOG="$LOG" FAKE_UP_RESULT=1 \
  "$BASH_BIN" "$SCRIPT_BIN_PATH" "$P" 2>&1)"
RC=$?
check "exit non-zero"              '[[ $RC -eq 1 ]]'
check "reports the failure"        'grep -q "devcontainer up failed" <<<"$OUT"'
check "no editor launched"         '! grep -q "^fresh " "$LOG"'

echo "=== T12: a project path containing spaces ==="
H="$(new_home t12)"
P="$(new_project "t12 with spaces" devcontainer)"
run "$H" "$P"
check "exit zero"                  '[[ $RC -eq 0 ]]'
check "path stayed one argument"   'grep -qxF "ARG $P" "$LOG.argv"'
check "no split arguments"         '[[ $(grep -c "^ARG " "$LOG.argv") -eq 3 ]]'
check "editor got the quoted path" 'grep -q "^fresh cwd=$P " "$LOG"'

echo "=== T13: single-file .devcontainer.json -> CLI runs, Fresh is warned ==="
H="$(new_home t13)"
P="$(new_project t13 single-file)"
run "$H" "$P"
check "exit zero"                  '[[ $RC -eq 0 ]]'
check "warns about the path"       'grep -q "Fresh only attaches for .devcontainer/devcontainer.json" <<<"$OUT"'
check "does not promise attach"    '! grep -q "Reopen in Container" <<<"$OUT"'
check "says how to fix it"         'grep -q "move it to .devcontainer/devcontainer.json" <<<"$OUT"'
check "did not scaffold"           '[[ ! -e "$P/.devcontainer/devcontainer.json" ]]'
check "still built"                'grep -q "^devcontainer up " "$LOG"'

echo "=== T14: unreachable daemon -> names the likely cause ==="
H="$(new_home t14)"
P="$(new_project t14 devcontainer)"
LOG="$LOGS/case-$RANDOM.log"
: >"$LOG"
: >"$LOG.argv"
OUT="$(cd / && env HOME="$H" PATH="$BIN:$SYSTOOLS" FAKE_LOG="$LOG" FAKE_DOCKER_INFO=1 \
  "$BASH_BIN" "$SCRIPT_BIN_PATH" "$P" 2>&1)"
RC=$?
check "exit non-zero"           '[[ $RC -eq 1 ]]'
check "mentions the docker group" 'grep -q "docker group" <<<"$OUT"'
check "no CLI call"             '! grep -q "^devcontainer " "$LOG"'

echo "=== T15: path defaults to the current directory ==="
H="$(new_home t15)"
P="$(new_project t15 devcontainer)"
run_in "$P" "$H"
check "exit zero"                '[[ $RC -eq 0 ]]'
check "built the cwd"            'grep -q "^devcontainer up --workspace-folder $P$" "$LOG"'

echo "=== T16: help and unknown options ==="
H="$(new_home t16)"
run "$H" --help
check "help exits zero"          '[[ $RC -eq 0 ]]'
check "help has the usage line"  'grep -q "^Usage: shippi-dev" <<<"$OUT"'
run "$H" --nope
check "unknown option exits 2"   '[[ $RC -eq 2 ]]'
check "unknown option says so"   'grep -q "unknown option: --nope" <<<"$OUT"'

echo "=== T17: a project dir with a trailing newline is not confused with its sibling ==="
H="$(new_home t17)"
P="$SANDBOX/projects/t17 newline"$'\n'
SIBLING="${P%$'\n'}"
mkdir -p "$P/.devcontainer" "$SIBLING/.devcontainer"
printf '{"image":"alpine:3.20"}\n' >"$P/.devcontainer/devcontainer.json"
printf '{"image":"alpine:3.20"}\n' >"$SIBLING/.devcontainer/devcontainer.json"
run "$H" "$P"
EXPECTED="$LOGS/t17-expected.argv"
printf 'INVOCATION up\nARG up\nARG --workspace-folder\nARG %s\n' "$P" >"$EXPECTED"
check "exit zero"                       '[[ $RC -eq 0 ]]'
check "CLI got the newline dir intact"  'cmp -s "$LOG.argv" "$EXPECTED"'
printf '%s' "$P" >"$LOGS/t17-expected.cwd"
check "Fresh ran in the newline dir"    'cmp -s "$LOG.fresh.cwd" "$LOGS/t17-expected.cwd"'

echo "=== T17b: a CLI dir with a trailing newline is not confused with its sibling ==="
H="$(new_home t17b)"
P="$(new_project t17b devcontainer)"
CLI_SIBLING="$SANDBOX/t17b-cli"
CLI_NEWLINE="$CLI_SIBLING"$'\n'
mkdir -p "$CLI_NEWLINE" "$CLI_SIBLING"
cp "$BIN/devcontainer" "$CLI_NEWLINE/devcontainer"
chmod +x "$CLI_NEWLINE/devcontainer"
mv "$BIN/devcontainer" "$BIN/devcontainer.off"
LOG="$LOGS/case-$RANDOM.log"
: >"$LOG"
: >"$LOG.argv"
OUT="$(cd / && env HOME="$H" PATH="$CLI_NEWLINE:$BIN:$SYSTOOLS" FAKE_LOG="$LOG" \
  "$BASH_BIN" "$SCRIPT_BIN_PATH" "$P" 2>&1)"
RC=$?
mv "$BIN/devcontainer.off" "$BIN/devcontainer"
check "exit zero"                       '[[ $RC -eq 0 ]]'
check "CLI ran and Fresh opened"        'grep -q "^fresh cwd=$P " "$LOG"'

echo "=== T18: Fresh found through a relative PATH entry survives cd into the project ==="
H="$(new_home t18)"
P="$(new_project t18 devcontainer)"
WORK="$SANDBOX/cases/t18"
mkdir -p "$WORK/editor-tools"
cp "$BIN/fresh" "$WORK/editor-tools/fresh"
chmod +x "$WORK/editor-tools/fresh"
mv "$BIN/fresh" "$BIN/fresh.off"
LOG="$LOGS/case-$RANDOM.log"
: >"$LOG"
: >"$LOG.argv"
OUT="$(cd "$WORK" && env HOME="$H" PATH="editor-tools:$BIN:$SYSTOOLS" FAKE_LOG="$LOG" \
  "$BASH_BIN" "$SCRIPT_BIN_PATH" "$P" 2>&1)"
RC=$?
mv "$BIN/fresh.off" "$BIN/fresh"
printf '%s' "$P" >"$SANDBOX/t18-expected.cwd"
check "exit zero"                       '[[ $RC -eq 0 ]]'
check "Fresh cwd is the project"        'cmp -s "$LOG.fresh.cwd" "$SANDBOX/t18-expected.cwd"'
check "Fresh got the project argument"  'grep -qxF "fresh argv=." "$LOG.fresh.argv"'

echo "=== T19: wiring ==="
check "bin copies every script"       'grep -q "cp -Rf \"\$INSTALLER_DIR/bin/\"\*" "$TEST_DIR/install/config.sh"'
check "shippi-help lists it"          'grep -q "shippi-dev" "$TEST_DIR/bin/shippi-help"'
check "README lists it"               'grep -q "shippi-dev" "$TEST_DIR/README.md"'
check "the script is executable"      '[[ -x "$SCRIPT_BIN_PATH" ]]'

echo
echo "passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]
