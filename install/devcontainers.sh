#!/usr/bin/env bash
# Dev Container CLI: run a repo's devcontainer.json as a container, leaving the
# host untouched.
#
# Why the CLI and not DevPod is recorded in
# docs/research/2026-11-29-devcontainers-vs-devpod.md: the CLI is the reference
# implementation of the containers.dev specification, it is the piece DevPod
# itself shells out to, and DevPod's upstream has had no stable release since
# March 2025. A single Pi does not need a provider abstraction on top of the
# docker it already runs.
#
# The CLI is a Node program, so upstream ships an installer that downloads a
# bundled Node.js runtime with it. Shippi must not grow a second Node: this
# module downloads that installer at the tag matching the version it resolved
# from the npm registry, then runs it with an explicit --version and --prefix.
# Fetching to a file first, instead of piping into sh, keeps the code we
# execute tied to the version we pinned.
#
# Sourced by install.sh; relies on section from the installer.

DEVCONTAINER_CLI_PACKAGE="@devcontainers/cli"
# Same override bin/shippi-dev honours, so the prefix it searches is the one
# this module installs into.
DEVCONTAINER_PREFIX="${DEVCONTAINER_PREFIX:-$HOME/.devcontainers}"

# Version of the managed install, empty when there is none.
#
# The probe is the binary under our prefix rather than `command -v`, so a
# system-wide npm install cannot be mistaken for this one and then skipped as
# "already installed" on a box that has no managed copy. The wrapper needs the
# bundled node, so it is run rather than its version scraped from disk.
_devcontainer_cli_installed_version() {
  local bin="$DEVCONTAINER_PREFIX/bin/devcontainer" out

  [ -x "$bin" ] || return 1
  out="$("$bin" --version 2>/dev/null)" || return 1
  # First line only: the wrapper may add a notice, and a multi-line "version"
  # would poison every comparison below. No pipe, so `head` cannot SIGPIPE.
  out="${out%%$'\n'*}"
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# Latest published CLI version, empty when the registry cannot be reached.
_devcontainer_cli_latest_version() {
  command -v curl &>/dev/null || return 1
  command -v jq &>/dev/null || return 1

  curl -fsSL --connect-timeout 10 --max-time 30 \
    "https://registry.npmjs.org/${DEVCONTAINER_CLI_PACKAGE}/latest" 2>/dev/null \
    | jq -r '.version // empty' 2>/dev/null
}

# Policy, kept separate so the test suite can exercise it without a network,
# a docker daemon or a real install.
#   _devcontainer_cli_action <installed> <latest>  -> skip | install | update
_devcontainer_cli_action() {
  local installed="$1"
  local latest="$2"
  local installed_core="${installed%%-*}"
  local latest_core="${latest%%-*}"

  if [ -z "$latest" ]; then
    # Nothing to pin to: refreshing would install an unknown version, so an
    # existing install is left alone. With nothing installed there is still a
    # decision to make, and it is "skip" - see the caller, which says why.
    echo "skip"
  elif [ -z "$installed" ]; then
    echo "install"
  elif [ "$installed" = "$latest" ]; then
    echo "skip"
  elif [ "$installed_core" = "$latest_core" ] && [ "$installed" != "$installed_core" ] && [ "$latest" = "$latest_core" ]; then
    # Same core, installed prerelease vs stable: semver says the prerelease is
    # older, but sort -V ranks it above the plain version, so update directly.
    echo "update"
  elif [ "$installed_core" = "$latest_core" ] && [ "$installed" = "$installed_core" ] && [ "$latest" != "$latest_core" ]; then
    # Same core, installed stable vs only a prerelease: never downgrade to a
    # prerelease just because sort -V would call it newer.
    echo "skip"
  elif [ "$(printf '%s\n%s\n' "$installed" "$latest" | sort -V | tail -n 1)" = "$installed" ]; then
    # Installed is ahead of the published latest - a pinned build, a dist-tag
    # rollback, a yanked release. Never downgrade on the way past.
    echo "skip"
  else
    echo "update"
  fi
}

install_optional_devcontainer_cli() {
  section "Optional Dev Container CLI..."

  if ! command -v docker &>/dev/null; then
    echo "Skipping devcontainer (docker not found)."
    return 0
  fi

  local installed latest action tmpdir script
  installed="$(_devcontainer_cli_installed_version || true)"
  latest="$(_devcontainer_cli_latest_version || true)"
  action="$(_devcontainer_cli_action "$installed" "$latest")"

  if [ -z "$latest" ] && [ -n "$installed" ]; then
    echo "✓ devcontainer ${installed} already installed (could not check for updates)"
    return 0
  fi
  if [ -z "$latest" ]; then
    echo "Error: could not resolve the latest Dev Container CLI version from the npm registry" >&2
    return 0
  fi

  if [ "$action" != skip ] && ! command -v timeout &>/dev/null; then
    echo "Skipping devcontainer (timeout not found)." >&2
    return 0
  fi

  case "$action" in
    skip)
      if [ "$installed" = "$latest" ]; then
        echo "✓ devcontainer ${installed} already up to date"
      else
        echo "✓ devcontainer ${installed} is ahead of the registry's ${latest}; leaving it"
      fi
      return 0
      ;;
    install)
      # gum is only needed for the prompt, which only this branch has: an
      # update must still work on a box without gum.
      if ! command -v gum &>/dev/null; then
        echo "Skipping devcontainer (gum not found)."
        return 0
      fi
      # gum reads the prompt from /dev/tty. Without one (a piped install, a
      # cron run) the redirect would fail with a raw bash error, so decide the
      # answer is "no" up front and say why.
      if ! { : </dev/tty; } 2>/dev/null; then
        echo "Skipping devcontainer (no tty for the prompt)."
        return 0
      fi
      if ! gum confirm "Install Dev Container CLI (devcontainer)?" </dev/tty; then
        return 0
      fi
      ;;
    update)
      echo "Updating devcontainer ${installed} -> ${latest}..."
      ;;
  esac

  if ! tmpdir="$(mktemp -d)"; then
    echo "Error: could not create a temporary directory for the devcontainer installer" >&2
    return 0
  fi
  script="$tmpdir/install-devcontainer.sh"

  if ! curl -fsSL --connect-timeout 10 --max-time 60 \
    "https://raw.githubusercontent.com/devcontainers/cli/v${latest}/scripts/install.sh" \
    -o "$script"; then
    rm -rf "$tmpdir"
    echo "Error: could not download the devcontainer installer for v${latest}" >&2
    return 0
  fi

  # The upstream installer makes its own curl calls (nodejs.org index, the Node
  # tarball, the CLI tarball) and none of them sets a deadline, so the
  # --max-time values above cannot bound it: a connection that stalls mid-body
  # would hang the whole Shippi run. timeout(1) also kills the installer's
  # children, which a bare alarm would leave behind. Ten minutes covers a Node
  # download on a slow Pi link without letting a dead mirror block forever.
  local limit="${DEVCONTAINER_INSTALL_TIMEOUT:-600}" rc=0
  # timeout(1) rejects a garbage duration with its own exit code, which would
  # read as "the installer failed"; check here so the message is about the
  # setting the user actually got wrong.
  if ! [[ $limit =~ ^[1-9][0-9]*$ ]]; then
    echo "Warning: DEVCONTAINER_INSTALL_TIMEOUT='${limit}' is not a whole number of seconds; using 600" >&2
    limit=600
  fi
  local -a deadline=(timeout "$limit")

  # Explicit --version and --prefix: the installer's defaults are Node 20 and
  # ~/.devcontainers, but neither may drift with the script's own releases.
  "${deadline[@]}" sh "$script" --version "$latest" --prefix "$DEVCONTAINER_PREFIX" || rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -rf "$tmpdir"
    if [ "$rc" -eq 124 ]; then
      echo "Error: the devcontainer installer timed out after ${limit}s" >&2
    else
      echo "Error: the devcontainer installer failed" >&2
    fi
    return 0
  fi
  rm -rf "$tmpdir"

  if ! installed="$(_devcontainer_cli_installed_version)" || [ -z "$installed" ]; then
    echo "Error: devcontainer was installed, but --version reported nothing" >&2
    return 0
  fi

  echo "✓ devcontainer ${installed}"
}
