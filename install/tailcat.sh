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

# Normalise a tailcat binary's --version output for comparison: first line
# only, then the leading v dropped. Releases print "v0.8.0" while asset names
# and tag comparisons use "0.8.0", and a multi-line "version" would poison
# every comparison.
_tailcat_version_of() {
  local path="$1"
  local out

  [ -x "$path" ] || return 1
  out="$("$path" --version 2>/dev/null)" || return 1
  out="${out%%$'\n'*}"
  out="${out#v}"
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# Version of the managed install, empty when there is none.
#
# The probe is the managed binary rather than `command -v`: a .deb copy is
# somebody else's package, and treating it as ours would either skip an
# install the user asked for or update a file outside our ownership.
_tailcat_installed_version() {
  _tailcat_version_of "$TAILCAT_BIN"
}

# Policy, kept separate so the test suite can exercise it without a network,
# an upstream release or a real install.
#   _tailcat_action <installed> <latest> [managed]  -> skip | install | repair | update
#
# <installed> is empty both when nothing is managed and when the managed copy
# fails its probe, so [managed] says a file is there anyway. That case is a
# repair, not an install: the policy above is that a managed copy failing its
# probe gets fixed, and asking the install question again (or skipping when
# there is no gum or no tty) would leave it broken forever.
_tailcat_action() {
  local installed="$1"
  local latest="$2"
  local managed="${3:-}"

  if [ -z "$latest" ]; then
    # Nothing to pin to. An existing install is left alone, and with nothing
    # installed the caller reports the resolution error it already saw.
    echo "skip"
  elif [ -z "$installed" ]; then
    if [ -n "$managed" ]; then
      echo "repair"
    else
      echo "install"
    fi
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

  local arch asset base checksums tmpdir installed latest action foreign staged managed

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

  latest="$(_latest_release tailscale/tailcat tailcat 2>/dev/null)" || latest=""

  installed="$(_tailcat_installed_version || true)"

  # An empty probe is ambiguous: nothing is installed, or the managed copy is
  # there but broken. Remember which, so the policy can tell a repair from a
  # first install.
  #
  # A directory at the managed path is refused outright. `mv -f staged
  # $TAILCAT_BIN` moves the binary *into* a directory and exits zero, so the
  # run would report a successful install while the path stayed unusable, and
  # each later run would pile another binary inside it.
  if [ -d "$TAILCAT_BIN" ]; then
    echo "Error: $TAILCAT_BIN is a directory; remove it to install tailcat" >&2
    return 0
  fi

  managed=""
  if [ -e "$TAILCAT_BIN" ]; then
    managed=1
  fi

  # A tailcat from a .deb or another installer is not ours to replace. Only
  # defer when there is no managed copy: ours wins over a foreign one, and a
  # managed copy that fails its probe should be repaired rather than ceded.
  if [ ! -e "$TAILCAT_BIN" ]; then
    if foreign="$(command -v tailcat 2>/dev/null)" && [ -n "$foreign" ]; then
      echo "✓ tailcat found at ${foreign} (not installed by shippi); leaving it"
      return 0
    fi
  fi

  action="$(_tailcat_action "$installed" "$latest" "$managed")"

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
    repair)
      # The managed copy is there but did not answer --version: a lost
      # executable bit, a truncated download, a foreign file at our path. No
      # prompt - the user already chose shippi's tailcat, and a piped install
      # has no tty to answer one.
      echo "Repairing tailcat at ${TAILCAT_BIN} (version probe failed); installing ${latest}..."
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
  # Count the asset's checksum line by exact filename, not by regex. The old
  # unescaped grep treated the asset name as a pattern, so a decoy like
  # tailcat_0.8.0_linux_arm64xtar.gz matched the arm64 line's `.` wildcards and
  # double-counted. awk field equality has no wildcards to be fooled by.
  if [ "$(awk -v asset="$asset" '$2 == asset { n++ } END { print n + 0 }' "$checksums")" -ne 1 ]; then
    rm -rf "$tmpdir"
    echo "Error: checksums.txt has no unique entry for ${asset}" >&2
    return 0
  fi
  if ! (cd "$tmpdir" && awk -v asset="$asset" '$2 == asset' checksums.txt | sha256sum -c -); then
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

  # Stage the binary under a throwaway name and prove it runs before it
  # replaces the managed copy. Installing straight onto $TAILCAT_BIN would
  # truncate the working binary the instant the copy started, so a copy that
  # dies part-way (ENOSPC on a full disk) would leave nothing to restore.
  # Every failure before the rename removes only the staged file, so an
  # existing tailcat survives an abort and no *.new.* file is left behind.
  staged="$TAILCAT_BIN.new.$$"
  if ! install -m 0755 "$tmpdir/tailcat" "$staged"; then
    rm -f "$staged"
    rm -rf "$tmpdir"
    echo "Error: could not install tailcat to $HOME/.local/bin" >&2
    return 0
  fi

  # Probe the staged copy, not the managed path: a fresh install has no managed
  # copy yet, and an update must not report the version of the binary it is
  # about to replace.
  if ! installed="$(_tailcat_version_of "$staged")"; then
    rm -f "$staged"
    rm -rf "$tmpdir"
    echo "Error: staged tailcat failed its --version probe; leaving any installed copy in place" >&2
    return 0
  fi

  rm -rf "$tmpdir"

  if ! mv -f "$staged" "$TAILCAT_BIN"; then
    rm -f "$staged"
    echo "Error: could not install tailcat to $HOME/.local/bin" >&2
    return 0
  fi

  echo "✓ tailcat ${installed}"
}
