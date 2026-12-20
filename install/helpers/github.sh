#!/usr/bin/env bash
# Shared helpers for resolving and installing GitHub-release binaries.
#
# Sourced by install.sh before the install modules, so debian.sh (fastfetch),
# gh-binary.sh (msedit, yazi, fresh, lazygit) and tailcat.sh resolve a release
# tag, download an asset and drop the binary into ~/.local/bin through one
# place instead of each carrying its own copy.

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
    #
    # The body goes in through a here-string, not `printf | grep -m1`: grep
    # exits as soon as it has the match, so on a response larger than the pipe
    # buffer (a release with long notes and a big asset list) the still-writing
    # printf takes SIGPIPE and, under `pipefail`, fails the assignment even
    # though the tag was found.
    tag="$(grep -m1 -Po '"tag_name": *"\K[^"]+' <<<"$body")" || return 1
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
