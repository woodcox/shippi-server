#!/usr/bin/env bash
# tailcat: netcat over Tailscale's data plane, without Tailscale's control plane.
#
# This is an optional extra, not a default. It is a userspace tool for ad-hoc
# file, pipe and port transfer between hosts that never joined a tailnet, or
# between hosts that share one already. It needs no account, no root and no
# running tailscaled, which makes it a better fit for moving one file than
# standing up a control-plane node.
#
# Upstream publishes static linux binaries. This module downloads the release
# tarball at the tag it resolved and verifies it against the release's own
# checksums.txt before installing, so the binary is pinned to something a
# third party published a digest for. It never pipes an installer into a shell
# and never uses sudo.
#
# Sourced by install.sh; relies on section, detect_arch and github_latest_tag
# from the installer.

# The managed copy. A .deb or distro package puts tailcat in /usr/bin, and an
# apt upgrade is not ours to perform, so the version probe only ever looks at
# the copy this module owns.
TAILCAT_BIN="$HOME/.local/bin/tailcat"

# Version of the managed install, empty when there is none.
#
# The probe is the managed binary rather than `command -v`: a .deb copy is
# somebody else's package, and treating it as ours would either skip an
# install the user asked for or update a file outside our ownership.
_tailcat_installed_version() {
  local out

  [ -x "$TAILCAT_BIN" ] || return 1
  out="$("$TAILCAT_BIN" --version 2>/dev/null)" || return 1
  # First line only: a multi-line "version" would poison every comparison.
  out="${out%%$'\n'*}"
  # Releases print "v0.8.0"; asset names and tag comparisons use "0.8.0".
  out="${out#v}"
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# Policy, kept separate so the test suite can exercise it without a network,
# an upstream release or a real install.
#   _tailcat_action <installed> <latest>  -> skip | install | update
_tailcat_action() {
  local installed="$1"
  local latest="$2"

  if [ -z "$latest" ]; then
    # Nothing to pin to. An existing install is left alone, and with nothing
    # installed the caller reports the resolution error it already saw.
    echo "skip"
  elif [ -z "$installed" ]; then
    echo "install"
  elif [ "$installed" = "$latest" ]; then
    echo "skip"
  elif [ "$(printf '%s\n%s\n' "$installed" "$latest" | sort -V | tail -n 1)" = "$installed" ]; then
    # Installed is ahead of the published latest - a pinned build, a yanked
    # release or a rollback. Never downgrade on the way past.
    echo "skip"
  else
    echo "update"
  fi
}

install_optional_tailcat() {
  section "Optional tailcat..."

  local arch asset base checksums tmpdir installed latest action foreign

  # detect_arch exits inside the command substitution for an unsupported
  # machine. Catch that so an optional tool cannot take the installer with it.
  arch="$(detect_arch 2>/dev/null)" || arch=""
  case "$arch" in
    aarch64) arch="arm64" ;;
    x86_64)  arch="amd64" ;;
    *)
      echo "Error: unsupported architecture for tailcat (only aarch64 and x86_64 are supported)" >&2
      return 0
      ;;
  esac

  latest="$(github_latest_tag tailscale/tailcat 2>/dev/null)" || latest=""
  latest="${latest#v}"

  installed="$(_tailcat_installed_version || true)"

  # A tailcat from a .deb or another installer is not ours to replace. Only
  # defer when there is no managed copy: ours wins over a foreign one, and a
  # managed copy that fails its probe should be repaired rather than ceded.
  if [ ! -e "$TAILCAT_BIN" ]; then
    if foreign="$(command -v tailcat 2>/dev/null)" && [ -n "$foreign" ]; then
      echo "✓ tailcat found at ${foreign} (not installed by shippi); leaving it"
      return 0
    fi
  fi

  action="$(_tailcat_action "$installed" "$latest")"

  if [ -z "$latest" ]; then
    echo "Error: could not resolve the latest tailcat release (GitHub API unreachable or rate limited)" >&2
    if [ -n "$installed" ]; then
      echo "✓ tailcat ${installed} already installed (could not check for updates)"
    fi
    return 0
  fi

  case "$action" in
    skip)
      if [ "$installed" = "$latest" ]; then
        echo "✓ tailcat ${installed} already up to date"
      else
        echo "✓ tailcat ${installed} is ahead of the release's ${latest}; leaving it"
      fi
      return 0
      ;;
    install)
      # gum is only needed for the prompt, which only this branch has: an
      # update must still work on a box without gum.
      if ! command -v gum &>/dev/null; then
        echo "Skipping tailcat (gum not found)."
        return 0
      fi
      # gum reads the prompt from /dev/tty. Without one (a piped install, a
      # cron run) the redirect would fail with a raw bash error, so decide the
      # answer is "no" up front and say why.
      if ! { : </dev/tty; } 2>/dev/null; then
        echo "Skipping tailcat (no tty for the prompt)."
        return 0
      fi
      if ! gum confirm "Install tailcat (netcat over Tailscale's data plane)?" </dev/tty; then
        return 0
      fi
      ;;
    update)
      echo "Updating tailcat ${installed} -> ${latest}..."
      ;;
  esac

  asset="tailcat_${latest}_linux_${arch}.tar.gz"
  base="https://github.com/tailscale/tailcat/releases/download/v${latest}"

  if ! tmpdir="$(mktemp -d)"; then
    echo "Error: could not create a temporary directory for the tailcat installer" >&2
    return 0
  fi

  if ! curl -fsSL --connect-timeout 10 --max-time 60 \
    "${base}/${asset}" -o "$tmpdir/${asset}"; then
    rm -rf "$tmpdir"
    echo "Error: could not download ${asset} for tailcat ${latest}" >&2
    return 0
  fi

  checksums="$tmpdir/checksums.txt"
  if ! curl -fsSL --connect-timeout 10 --max-time 60 \
    "${base}/checksums.txt" -o "$checksums"; then
    rm -rf "$tmpdir"
    echo "Error: could not download checksums.txt for tailcat ${latest}" >&2
    return 0
  fi

  # Fail closed. An unsigned tarball is trivial to substitute, so a missing
  # checksum tool, a missing or duplicate entry, or a mismatch is a refusal
  # rather than a warning: install nothing instead of running whatever the
  # network handed us.
  if ! command -v sha256sum &>/dev/null; then
    rm -rf "$tmpdir"
    echo "Error: sha256sum not found; refusing to install ${asset} unverified" >&2
    return 0
  fi
  if [ "$(grep -c " tailcat_${latest}_linux_${arch}.tar.gz\$" "$checksums" 2>/dev/null || true)" -ne 1 ]; then
    rm -rf "$tmpdir"
    echo "Error: checksums.txt has no unique entry for ${asset}" >&2
    return 0
  fi
  if ! (cd "$tmpdir" && grep " tailcat_${latest}_linux_${arch}.tar.gz\$" checksums.txt | sha256sum -c -); then
    rm -rf "$tmpdir"
    echo "Error: sha256 verification failed for ${asset}; refusing to install it" >&2
    return 0
  fi

  if ! tar -xzf "$tmpdir/${asset}" -C "$tmpdir" tailcat; then
    rm -rf "$tmpdir"
    echo "Error: could not extract tailcat from ${asset}" >&2
    return 0
  fi

  if ! mkdir -p "$HOME/.local/bin"; then
    rm -rf "$tmpdir"
    echo "Error: could not create $HOME/.local/bin for tailcat" >&2
    return 0
  fi
  if ! install -m 0755 "$tmpdir/tailcat" "$TAILCAT_BIN"; then
    rm -rf "$tmpdir"
    echo "Error: could not install tailcat to $HOME/.local/bin" >&2
    return 0
  fi

  rm -rf "$tmpdir"

  if ! installed="$(_tailcat_installed_version)" || [ -z "$installed" ]; then
    echo "Error: tailcat was installed, but --version reported nothing" >&2
    return 0
  fi
  echo "✓ tailcat ${installed}"
}
