#!/usr/bin/env bash
set -euo pipefail

# Common functions for Shippi installation
show_banner() {
  clear
  echo

  # 4-tier gradient, by glyph weight: ocean green (lightest) -> indigo (densest)
  local OCEAN=$'\e[38;2;16;185;129m'   # ░ and line art
  local TEAL=$'\e[38;2;13;148;136m'    # ▒, ▀, ▄
  local CYAN=$'\e[36m'                 # ▓
  local INDIGO=$'\e[38;2;67;56;202m'   # █
  local WHITE=$'\e[38;2;255;255;255m'  # * . ·
  local BG=$'\e[48;2;0;0;0m'           # black backdrop
  local RESET=$'\e[0m'

  local -a art=(
    '                  ┏━┓ ╻ ╻ ╻ ┏━┓ ┏━┓ ╻'
    '                  ┗━┓ ┣━┫ ┃ ┣━┛ ┣━┛ ┃'
    '                  ┗━┛ ╹ ╹ ╹ ╹   ╹   ╹'
    '                    ─ s e r v e r ─'
    ''
    '                                   ▀▀▀       ▀▀▀'
    '          ·                       ╱         ╱'
    '   ·            *             ███▓███   ███▓███'
    '       *     *               ███▓███   ███▓███'
    '  .  ▄▄▄▄        . █           ╱      ███▓███      ▀▀▀'
    ' ▄▄▄▄▄▄▄▄▄▄▄   *   ███     ███▓███      ╱         ╱'
    '▒▒▒▒▒    ▀▀▀▀▀     ███    ███▓███   ███▓███   ███▓███'
    '▒▒▒▒▒░░░░  ▀▀▀▀▀ . ██████   ╱      ███▓███   ███▓███'
    '▒▒▒▒▒▒▒▒▒░░░░      ███ ██████     ███▓███      ╱'
    '▓▓▓▓▓▓▓▒▒▒▒▒▒░░░░    █████ ██████   ╱      ███▓███'
    '▓▓▓▓▓▓▓▓▓▓▒▒▒▒▒▒▒░░░░    █████ ██████     ███▓███'
    '▓▓▓▓▓▓▓▓▓▓▓▓▓▒▒▒▒▒▒▒▒░░░░    █████ ██████   ╱'
    '▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▒▒▒▒▒▒▒▒░░░░    █████ ██████        ▀▀▀'
    '█████████▓▓▓▓▓▓▓▓▓▓▓▓▒▒▒▒▒▒▒▒░░░░    █████ ██████  ███▀'
    '█████████████▓▓▓▓▓▓▓▓▓▓▓▓▒▒▒▒▒▒▒▒░░░░    █████ █████▀ .'
    '█████████████████▓▓▓▓▓▓▓▓▓▓▓▓▒▒▒▒▒▒▒▒░░░░    ████▀ .     *'
  )

  # Paint a black card behind the banner so it also reads on light terminals.
  # The widest art line is 58 columns; leave a two-column margin either side.
  local blank
  printf -v blank '%*s' 62 ''

  # Letters and line art stay ocean green; only the shading glyphs change.
  local line
  for line in "${art[@]}"; do
    line="${OCEAN}${line}"
    line=${line//█/${INDIGO}█${OCEAN}}
    line=${line//▓/${CYAN}▓${OCEAN}}
    line=${line//▒/${TEAL}▒${OCEAN}}
    line=${line//▀/${TEAL}▀${OCEAN}}
    line=${line//▄/${TEAL}▄${OCEAN}}
    line=${line//\*/${WHITE}*${OCEAN}}
    line=${line//./${WHITE}.${OCEAN}}
    line=${line//·/${WHITE}·${OCEAN}}
    # Fill the row with black, rewind, then draw the art over it.
    printf '%s%s\r  %s%s\n' "$BG" "$blank" "$line" "$RESET"
  done
}

# Section headings
# Only use colors when stdout is a terminal and NO_COLOR isn't set
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    BOLD=$'\033[1m'
    CYAN=$'\033[36m'
    DIM=$'\033[2m'
    RESET=$'\033[0m'
else
    BOLD="" CYAN="" DIM="" RESET=""
fi

section() {
    local title="$1"
    local width=${COLUMNS:-40}
    local rule
    printf -v rule '%*s' "$width" ''
    rule=${rule// /─}

    printf '\n%s%s%s\n' "$DIM" "$rule" "$RESET"
    printf '%s%s▶ %s%s\n' "$BOLD" "$CYAN" "$title" "$RESET"
    printf '%s%s%s\n\n' "$DIM" "$rule" "$RESET"
}

# Fetch the latest release tag from the GitHub API.
# Prefers the authenticated gh CLI so we don't burn the 60/hr anonymous rate
# limit. Returns non-zero for every failure mode, because callers turn the
# result straight into a download URL: a rate limit, an offline host or a
# repo without releases would otherwise install a tarball named after the
# error response. Every request is bounded by a deadline, because `gh api`
# has no timeout flag of its own and a lookup must not hang the installer;
# a truncated response is rejected even when it happens to contain a tag.
github_latest_tag() {
  local repo="$1"
  local url tag body
  local timeout_s="${GITHUB_LOOKUP_TIMEOUT:-20}"

  url="https://api.github.com/repos/${repo}/releases/latest"

  if command -v gh &>/dev/null && timeout "$timeout_s" gh auth status &>/dev/null; then
    tag="$(timeout "$timeout_s" gh api -q '.tag_name' "$url" 2>/dev/null)" || return 1
  else
    # Capture the body into a variable first, so curl's exit status survives
    # to the guard below. Piping curl straight into grep would let a response
    # cut off mid-body still yield a tag, and would hide a curl timeout behind
    # grep's success.
    body="$(curl -fsSL --connect-timeout 5 --max-time "$timeout_s" \
      -H 'Accept: application/vnd.github+json' "$url" 2>/dev/null)" || return 1
    # Parse the tag from the captured body. An error body has no tag_name, so
    # a failed parse (or an empty one) is the refusal that the old `{`/`[`
    # scalar check used to provide.
    tag="$(printf '%s\n' "$body" | grep -m1 -Po '"tag_name": *"\K[^"]+')" || return 1
  fi

  # jq renders a missing `.tag_name` as `null` (or nothing), e.g. when the
  # response is an error body with no release, and `gh api` still exits zero.
  # Reject it here rather than handing the caller a tag that never existed.
  [[ -n "$tag" && "$tag" != null ]] || return 1

  printf '%s\n' "$tag"
}

# ---- Shared helpers for GitHub-release binary installs --------------------
# The per-binary modules (install/gh-binary.sh, install/tailcat.sh) all walk
# the same three steps around a GitHub release: resolve the latest tag, pull
# the asset into a temp dir, and drop the result into ~/.local/bin. These
# helpers hold that shape once, so a fix (timeout, error message, URL scheme)
# lands in one place instead of five.

# Resolve a repo's latest release tag and drop the leading `v` that tags carry
# but asset filenames do not. Prints the bare version; returns non-zero (with
# a message on stderr) when resolution fails, so each caller's guard decides
# whether to abort (mandatory) or degrade (optional).
_latest_release() {
  local repo="$1"
  local label="${2:-$repo}"
  local version

  if ! version="$(github_latest_tag "$repo")"; then
    echo "Error: could not determine the latest ${label} release (GitHub API unreachable or rate limited)" >&2
    return 1
  fi
  printf '%s\n' "${version#v}"
}

# Download one GitHub release asset into a fresh temp dir and print that dir,
# which the caller then extracts from and removes. A failed download cleans up
# after itself and returns non-zero.
_github_release_fetch() {
  local repo="$1" version="$2" asset="$3"
  local url tmpdir

  url="https://github.com/${repo}/releases/download/v${version}/${asset}"
  if ! tmpdir="$(mktemp -d)"; then
    echo "Error: could not create a temporary directory for ${asset}" >&2
    return 1
  fi
  # Bound the download the way github_latest_tag bounds its lookups: a stalled
  # connection must not hang the installer. tailcat already carries the same
  # deadline on its own downloads.
  if ! curl -fL --connect-timeout 10 --max-time 60 "$url" -o "$tmpdir/${asset}"; then
    rm -rf "$tmpdir"
    echo "Error: could not download ${asset} from ${repo} v${version}" >&2
    return 1
  fi
  printf '%s\n' "$tmpdir"
}

# Install one or more staged files into ~/.local/bin under their own names,
# creating the directory first. Returns non-zero on failure so the caller can
# clean up its temp dir.
_install_local_bin() {
  mkdir -p "$HOME/.local/bin" || {
    echo "Error: could not create $HOME/.local/bin" >&2
    return 1
  }
  install -m 0755 "$@" "$HOME/.local/bin/" || {
    echo "Error: could not install into $HOME/.local/bin" >&2
    return 1
  }
}

# Keep the git identity out of the file this installer owns.
# When ~/.gitconfig does not exist, `git config --global` (which git-id runs)
# writes into ~/.config/git/config instead, and the config copies below
# overwrite that file, so a refresh silently discarded the identity. Seed
# ~/.gitconfig so it has a home the installer never touches, and rescue a
# [user] block an earlier install left behind. Runs before the copies.
ensure_git_config() {
  section "Git identity"

  local managed="$HOME/.config/git/config"
  local user_config="$HOME/.gitconfig"
  local key value

  touch "$user_config"

  for key in user.name user.email; do
    # Never clobber a value that is already set where git prefers it.
    if git config --file "$user_config" --get "$key" >/dev/null 2>&1; then
      continue
    fi
    value="$(git config --file "$managed" --get "$key" 2>/dev/null || true)"
    if [[ -n $value ]]; then
      git config --file "$user_config" "$key" "$value"
      echo "✓ Recovered $key from the managed config"
    fi
  done

  echo "✓ Git identity lives in ~/.gitconfig, which reinstalls do not overwrite"
}

interactive_setup() {
  section "Interactive setup..."

  if ! gh auth status &>/dev/null; then
    echo
    if gum confirm "Authenticate with GitHub?" </dev/tty; then
      gh auth login
    fi
  fi

  if ! tailscale status &>/dev/null; then
    echo
    if gum confirm "Connect to Tailscale network?" </dev/tty; then
      echo "This might take a minute..."
      sudo systemctl enable --now tailscaled.service
      sudo tailscale up --ssh --accept-routes
    fi
  fi

  if grep -qi proxmox /sys/class/dmi/id/product_name 2>/dev/null && [ -e /dev/ttyS0 ]; then
    if ! systemctl is-enabled serial-getty@ttyS0.service &>/dev/null; then
      echo
      if gum confirm "Proxmox VM detected with serial port. Enable serial console?" </dev/tty; then
        sudo systemctl enable serial-getty@ttyS0.service
        sudo systemctl start serial-getty@ttyS0.service
        echo "✓ Serial console enabled on ttyS0"
      fi
    fi
  fi
  echo "✓ Interactive setup complete"
}

finish() {
  section "Almost Finished!"

  echo "Cleaning up unused packages..."
  sudo apt autoremove --purge -y

  echo "Now reboot for everything to take effect"
}

configure_parallel_builds() {
  section "Configuring parallel compilation..."
  export MAKEFLAGS="-j$(nproc)"

  if [ -f /etc/makepkg.conf ]; then
    sudo sed -i "s/^#\?MAKEFLAGS=.*/MAKEFLAGS=\"-j$(nproc)\"/" /etc/makepkg.conf
  fi

  echo "✓ Using $(nproc) cores for compilation"
}

run_installation() {
  # Use all cores for compilation
  configure_parallel_builds

  # OS-specific package installation
  install_packages

  # Bun runtime, needed by the AI tools, tuiboard, and hunk
  install_bun

  # mise: language/tool version manager
  install_mise

  # Before any config copy, so a previous identity can be recovered from the
  # managed file and future ones have somewhere durable to live.
  ensure_git_config

  # Shippi dots
  install_dots

  # MS Edit binary: the default $EDITOR
  section "Installing binaries from Github releases"
  install_msedit_binary

  # Yazi binary: the interactive file manager, plus its ya CLI
  install_yazi_binary

  # Herdr: the terminal workspace manager that replaces tmux
  install_herdr_binary

  # lazygit: the Git TUI
  install_lazygit_binary

  # Configs and bins
  install_configs
  install_bins

  # Optional extras. Before patch_shell_config, which is the last step to
  # touch ~/.config.
  install_optional_editors

  # Optional tools
  install_optional_ai_tools

  section "Install optional tools..."
  install_optional_tuiboard
  install_optional_hunk
  install_optional_tailcat

  # Setup Docker group with optional root level access
  install_docker
  configure_docker_access

  # Expose Docker memory metrics on Raspberry Pi (edits /boot/firmware/cmdline.txt)
  configure_memory_cgroup

  # OS-specific service enabling
  enable_services

  # Interactive setup
  interactive_setup

  # Done!
  finish
}

# Getting started
show_banner
section "Installing Shippi..."

# Ensure git is installed
if ! command -v git &>/dev/null; then
  if [ -f /etc/debian_version ]; then
    sudo apt update && sudo apt install -y git
  fi
fi

REPO="https://github.com/woodcox/shippi-server.git"
INSTALLER_DIR="$(mktemp -d)"
trap 'rm -rf "$INSTALLER_DIR"' EXIT

git clone --depth 1 "$REPO" "$INSTALLER_DIR"

# OS detection and dispatch
if [ -f /etc/debian_version ]; then
  source "$INSTALLER_DIR/install/debian.sh"
else
  echo "Error: Unsupported operating system"
  echo "Shippi only supports Debian based OS such as Raspberry Pi OS, Debian and Ubuntu"
  exit 1
fi

source "$INSTALLER_DIR/install/docker.sh"
source "$INSTALLER_DIR/install/runtime.sh"
source "$INSTALLER_DIR/install/config.sh"
source "$INSTALLER_DIR/install/gh-binary.sh"
source "$INSTALLER_DIR/install/tailcat.sh"
source "$INSTALLER_DIR/install/ai-tools.sh"

run_installation
