#!/usr/bin/env bash
#
# Tests for shippi-backup.
#
# Offline and self-contained: every run gets a throwaway $HOME, a fake docker
# shim earlier in PATH, and a throwaway destination on the same filesystem as /
# with --allow-unmounted. The real $HOME is never read or written.
#
# Run: ./test/shippi-backup-test.sh
set -uo pipefail
umask 022

# Changing HOME does not isolate git's location variables: an inherited
# GIT_DIR overrides `git -C`, so fixture commits could land in the developer's
# own repository. Drop them before any fixture exists and again in the helpers
# that run git or the script under test.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$TEST_DIR/bin/shippi-backup"
PASS=0
FAIL=0

# Keep the suite's own scratch space out of the real $HOME even when TMPDIR
# points there (some agent and CI environments do). The script under test gets
# its own HOME below; this is only about where the fixture lives.
TEST_TMP_BASE="${TMPDIR:-/tmp}"
case "$TEST_TMP_BASE" in
  "${HOME:-/nonexistent}"/*) TEST_TMP_BASE="/tmp" ;;
esac

ROOT="$(mktemp -d "$TEST_TMP_BASE/shippi-backup-test.XXXXXX")" 2>/dev/null || {
  echo "could not create a temporary directory" >&2
  exit 1
}
TEST_HOME="$ROOT/home"
FAKE_BIN="$ROOT/fakebin"
DEST="$ROOT/dest"

# A throwaway HOME alone does not isolate git: inherited config variables take
# precedence over it. Export scratch config paths once so fixture commands and
# every script-under-test subprocess (including the GIT_DIR decoy) are covered.
GIT_CONFIG_GLOBAL="$ROOT/gitconfig"
GIT_CONFIG_SYSTEM=/dev/null
XDG_CONFIG_HOME="$ROOT/xdg-config"
export GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM XDG_CONFIG_HOME
mkdir -p "$XDG_CONFIG_HOME"
: >"$GIT_CONFIG_GLOBAL"

cleanup() {
  rm -rf -- "$ROOT"
}
trap cleanup EXIT

t() {
  local name="$1" fn="$2"
  if "$fn"; then
    printf '  ok    %s\n' "$name"
    PASS=$((PASS + 1))
  else
    printf '  FAIL  %s\n' "$name"
    FAIL=$((FAIL + 1))
  fi
}

# run_backup keeps the real environment out of the run: no destination or keep
# value leaks in from the developer's shell, and no git location override can
# redirect the repositories the script bundles.
run_backup() {
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE \
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_PREFIX \
    -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" "$@" </dev/null
}

# Fixture git commands also run with the throwaway HOME and without inherited
# repository overrides, so neither the script nor the setup reads or writes the
# developer's real git config or repository.
test_git() {
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE \
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_PREFIX \
    HOME="$TEST_HOME" git "$@"
}

host_dir() {
  local d
  for d in "$DEST/shippi-backup"/*/; do
    [[ -d $d ]] || continue
    printf '%s\n' "${d%/}"
    return 0
  done
  return 1
}

snapshot_dirs() {
  local hostdir d
  if (( $# > 0 )); then
    hostdir="$1"
  else
    hostdir="$(host_dir)" || return 1
  fi
  for d in "$hostdir"/*/; do
    # Strip the trailing slash before -L: a slash would make -L dereference the
    # symlink, and latest/ would then look like a snapshot directory.
    d="${d%/}"
    [[ -d $d && ! -L $d && -f "$d/.shippi-snapshot" ]] || continue
    printf '%s\n' "$d"
  done
}

newest_snapshot() {
  snapshot_dirs | tail -n 1
}

make_fake_docker() {
  mkdir -p "$FAKE_BIN/image"
  printf 'image contents\n' >"$FAKE_BIN/image/file.txt"
  cat >"$FAKE_BIN/docker" <<'SHIM'
#!/usr/bin/env bash
set -u
# One image, whose tags come from <shim dir>/tags (one tag per line) so a test
# can simulate a tag being added between runs. Defaults to a single tag.
IMAGE_ID=1111111111111111111111111111111111111111111111111111111111111111
here="$(dirname "$0")"
TAGS=(fakeimage:latest)
if [[ -f $here/tags ]]; then
  mapfile -t TAGS <"$here/tags"
fi
case "${1:-}" in
  info)
    printf 'Server Version: fake\n'
    exit 0
    ;;
  context)
    if [[ ${2:-} == inspect ]]; then
      if [[ -f $here/context-fail ]]; then
        exit 1
      fi
      if [[ -f $here/context-host ]]; then
        cat "$here/context-host"
      else
        printf 'unix:///var/run/docker.sock\n'
      fi
      exit 0
    fi
    ;;
  version)
    printf '1.57\n'
    exit 0
    ;;
  image)
    if [[ ${2:-} == ls ]]; then
      # Every tag of the image, a digest-only ref for the same image (which
      # lists as repo:<none>), and one dangling-only image. Both <none> forms
      # must be skipped rather than handed to `docker save`.
      for t in "${TAGS[@]}"; do
        printf 'sha256:%s\t%s\n' "$IMAGE_ID" "$t"
      done
      printf 'sha256:%s\tfakeimage:<none>\n' "$IMAGE_ID"
      printf 'sha256:2222222222222222222222222222222222222222222222222222222222222222\t<none>:<none>\n'
      exit 0
    fi
    if [[ ${2:-} == inspect ]]; then
      # `.Descriptor` is the OCI descriptor of the image target: an index
      # mediaType marks a multi-platform image (the case the platform-reuse
      # test exercises). Mutable via <shim dir>/descriptor; the default is a
      # single-platform manifest, so most tests never reach the daemon API.
      if [[ -f $here/descriptor ]]; then
        cat "$here/descriptor"
      else
        printf '{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:%s","size":528}\n' "$IMAGE_ID"
      fi
      exit 0
    fi
    ;;
  save)
    # Record every save so a test can prove an unchanged image is not saved
    # twice. The archive mirrors a legacy `docker save`: a config JSON named
    # after the image ID plus a manifest that points at it, so the script's
    # "does this archive really hold this image" check has something real to
    # find. The config file is written first on purpose - if the check greps a
    # pipe and exits at the first match, the writers take SIGPIPE and pipefail
    # reports a perfectly good archive as bad.
    printf '%s\n' "$*" >>"$here/save.log"
    tags=""
    for a in "$@"; do
      case "$a" in
        save) continue ;;
      esac
      tags="${tags:+${tags},}\"${a}\""
    done
    tmp="$(mktemp -d "$here/tmp.XXXXXX")"
    printf '{"architecture":"amd64","os":"linux"}\n' >"$tmp/$IMAGE_ID.json"
    printf '[{"Config":"%s.json","RepoTags":[%s],"Layers":[]}]' "$IMAGE_ID" "$tags" >"$tmp/manifest.json"
    # A little incompressible filler so the archive is not 200 bytes of text.
    head -c 65536 /dev/urandom >"$tmp/body.bin" 2>/dev/null || printf 'image contents\n' >"$tmp/body.bin"
    if [[ -f $here/archive-index.json ]]; then
      cp "$here/archive-index.json" "$tmp/index.json"
      tar -cf - -C "$tmp" "./$IMAGE_ID.json" ./manifest.json ./body.bin ./index.json 2>/dev/null
    else
      tar -cf - -C "$tmp" "./$IMAGE_ID.json" ./manifest.json ./body.bin 2>/dev/null
    fi
    rm -rf "$tmp"
    exit 0
    ;;
  inspect)
    printf '[]\n'
    exit 0
    ;;
  ps)
    if [[ " $* " == *" -aq "* ]]; then
      exit 0
    fi
    printf 'CONTAINER ID   IMAGE   COMMAND   STATUS   NAMES\n'
    exit 0
    ;;
  volume)
    if [[ " $* " == *" -q "* ]]; then
      exit 0
    fi
    printf 'DRIVER    VOLUME NAME\n'
    exit 0
    ;;
  system)
    printf 'TYPE            TOTAL     ACTIVE    SIZE      RECLAIMABLE\n'
    exit 0
    ;;
  network)
    printf 'NETWORK ID     NAME      DRIVER    SCOPE\n'
    exit 0
    ;;
  run)
    exit 0
    ;;
esac
exit 0
SHIM
  chmod +x "$FAKE_BIN/docker"
}

setup_fixture() {
  mkdir -p "$ROOT/tmp"
  mkdir -p "$TEST_HOME"/.config \
    "$TEST_HOME"/.hermes/cache \
    "$TEST_HOME"/work/project \
    "$TEST_HOME"/.cache \
    "$TEST_HOME"/.npm/_cacache \
    "$TEST_HOME"/proj/node_modules \
    "$TEST_HOME"/.local/share/Trash \
    "$TEST_HOME"/.bun/install/cache

  printf 'config-data\n' >"$TEST_HOME/.config/keep.conf"
  printf 'hermes-data\n' >"$TEST_HOME/.hermes/data.txt"
  printf 'work-data\n' >"$TEST_HOME/work/project/file.txt"
  printf 'junk\n' >"$TEST_HOME/.cache/junk"
  printf 'junk\n' >"$TEST_HOME/.npm/_cacache/junk"
  printf 'junk\n' >"$TEST_HOME/proj/node_modules/junk"
  printf 'junk\n' >"$TEST_HOME/.hermes/cache/junk"
  printf 'junk\n' >"$TEST_HOME/.local/share/Trash/junk"
  printf 'junk\n' >"$TEST_HOME/.bun/install/cache/junk"

  mkdir -p "$TEST_HOME/work/repo"
  test_git -C "$TEST_HOME/work/repo" init -q
  test_git -C "$TEST_HOME/work/repo" config user.email test@example.com
  test_git -C "$TEST_HOME/work/repo" config user.name Test
  printf 'one\n' >"$TEST_HOME/work/repo/README.md"
  test_git -C "$TEST_HOME/work/repo" add README.md
  test_git -C "$TEST_HOME/work/repo" commit -qm 'initial'

  # Two repositories whose paths flatten onto the same bundle name if "/" is
  # simply rewritten to "__": work/a/b and work/a__b. Both must survive.
  local r
  for r in "$TEST_HOME/work/a/b" "$TEST_HOME/work/a__b"; do
    mkdir -p "$r"
    test_git -C "$r" init -q
    test_git -C "$r" config user.email test@example.com
    test_git -C "$r" config user.name Test
    printf 'data\n' >"$r/file.txt"
    test_git -C "$r" add file.txt
    test_git -C "$r" commit -qm 'initial'
  done

  make_fake_docker
}

# ---------------------------------------------------------------------------

test_help_and_unknown_flag() {
  local out rc=0
  out="$(run_backup --help 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || return 1
  [[ $out == *"--dest"* ]] || return 1

  out="$(run_backup --nope 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || return 1
  [[ $out == *"unknown option"* ]]
}

test_no_dest_without_tty_writes_nothing() {
  local out rc
  out="$(run_backup 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        expected exit 2, got %s\n' "$rc"
    return 1
  }
  [[ $out == *"candidate"* ]] || {
    printf '        candidate list was not printed to stderr\n'
    return 1
  }
  [[ ! -e $DEST ]] || {
    printf '        a destination was written without one being given\n'
    return 1
  }
}

# ---------------------------------------------------------------------------

test_same_filesystem_guard() {
  local d="$ROOT/samefs" out rc
  if [[ $(stat -c %d -- "$ROOT") != "$(stat -c %d -- /)" ]]; then
    printf '        skipped: %s and / are different filesystems\n' "$ROOT"
    return 0
  fi

  out="$(run_backup --dest "$d" --yes 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        same-filesystem destination exited %s, expected 2\n' "$rc"
    return 1
  }
  [[ ! -e $d ]] || {
    printf '        the refused destination was created anyway\n'
    return 1
  }

  out="$(run_backup --dest "$d" --allow-unmounted --yes --dry-run 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --allow-unmounted --dry-run exited %s, expected 0\n' "$rc"
    return 1
  }
  [[ ! -e $d ]] || {
    printf '        --dry-run wrote the destination\n'
    return 1
  }
}

test_vfat_stat_fallback_is_refused() {
  # Without findmnt, filesystem_type falls back to `stat -f -c %T`, and GNU
  # coreutils reports a vfat filesystem as "msdos" rather than "vfat". The
  # guard must refuse that spelling too, or a --dest on a vfat drive would be
  # accepted and the home rsync would fail only after a partial copy.
  local shim="$ROOT/nofindmnt" dest="$ROOT/vfatdest" out rc b
  mkdir -p "$shim"
  cat >"$shim/stat" <<'SHIM'
#!/usr/bin/env bash
printf 'msdos\n'
SHIM
  chmod +x "$shim/stat"
  # The shim PATH omits findmnt entirely (so the stat fallback runs) but must
  # still provide the tools validate_destination needs on the way to the guard.
  for b in bash basename date realpath dirname; do
    ln -s "$(command -v "$b")" "$shim/$b"
  done

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$shim" bash "$SCRIPT" \
    --dest "$dest" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        a vfat destination without findmnt exited %s, expected 2:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"cannot store symlinks"* ]] || {
    printf '        the refusal did not mention symlinks:\n%s\n' "$out"
    return 1
  }
}

test_refuses_unsafe_destinations() {
  local out rc

  out="$(run_backup --dest / --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        destination / exited %s, expected 2\n' "$rc"
    return 1
  }

  # $ROOT is the parent of $TEST_HOME, i.e. an ancestor of $HOME.
  out="$(run_backup --dest "$ROOT" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        ancestor destination exited %s, expected 2\n' "$rc"
    return 1
  }

  out="$(run_backup --dest "$TEST_HOME" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        destination == \$HOME exited %s, expected 2\n' "$rc"
    return 1
  }
}

# ---------------------------------------------------------------------------

test_happy_path() {
  local out rc snap bundle archive
  out="$(run_backup --dest "$DEST" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }

  snap="$(newest_snapshot)" || return 1
  [[ -f "$snap/.shippi-snapshot" ]] || {
    printf '        no .shippi-snapshot marker\n'
    return 1
  }
  cmp -s "$TEST_HOME/work/project/file.txt" "$snap/home/work/project/file.txt" || {
    printf '        home file content differs\n'
    return 1
  }

  bundle="$snap/repos/bundles/work/repo.bundle"
  [[ -s $bundle ]] || {
    printf '        repo bundle missing or empty\n'
    return 1
  }
  test_git -C "$TEST_HOME/work/repo" bundle verify "$bundle" >/dev/null 2>&1 || {
    printf '        repo bundle does not verify\n'
    return 1
  }

  archive="$(find "$snap/docker/images" -type f -name '*.tar.gz' | head -n 1)"
  [[ -n $archive && -s $archive ]] || {
    printf '        docker image archive missing or empty\n'
    return 1
  }
  gzip -t "$archive" 2>/dev/null || {
    printf '        docker image archive is corrupt\n'
    return 1
  }
  # Restoring an untagged image is not a restore, so the archive must carry the
  # tag it was saved under.
  gzip -dc "$archive" 2>/dev/null | tar -xO ./manifest.json 2>/dev/null |
    grep -q '"RepoTags":\["fakeimage:latest"\]' || {
    printf '        image archive does not carry its repo tag\n'
    return 1
  }
  grep -q 'fakeimage:latest' "$FAKE_BIN/save.log" 2>/dev/null || {
    printf '        docker save was not called with the tag (saved by ID?)\n'
    return 1
  }
  if grep -q 'sha256:' "$FAKE_BIN/save.log" 2>/dev/null; then
    printf '        docker save was called with a bare image ID\n'
    return 1
  fi

  ( cd "$snap" && sha256sum -c CHECKSUMS.sha256 >/dev/null 2>&1 ) || {
    printf '        CHECKSUMS.sha256 does not verify\n'
    return 1
  }

  local c
  for c in home docker repos system; do
    grep -qE "^  ${c}: " "$snap/MANIFEST.txt" || {
      printf '        MANIFEST does not list component %s\n' "$c"
      return 1
    }
  done
  grep -q "restore:" "$snap/MANIFEST.txt" || return 1
}

test_checksum_enumeration_failure_prevents_completion() {
  local findbin="$ROOT/checksumfindfail" d="$ROOT/checksumfindfaildest"
  local real_find out rc s
  real_find="$(command -v find)" || return 1
  mkdir -p "$findbin"
  cat >"$findbin/find" <<'SHIM'
#!/usr/bin/env bash
set -u
# Fail only when the checksum walk reaches the existing system directory.
# Other find calls, including repository discovery, keep working.
for a in "$@"; do
  case "$a" in
    "$CHECKSUM_FAIL_ROOT"/*/*/system)
      printf 'injected checksum enumeration failure\n' >&2
      exit 1
      ;;
  esac
done
exec "$REAL_FIND" "$@"
SHIM
  chmod +x "$findbin/find"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$findbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    REAL_FIND="$real_find" CHECKSUM_FAIL_ROOT="$d/shippi-backup" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        a checksum enumeration failure exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"could not enumerate artifacts"* ]] || {
    printf '        the enumeration failure was not reported:\n%s\n' "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  [[ -n $s && ! -e "$s/CHECKSUMS.sha256" ]] || {
    printf '        a partial artifact list was published as CHECKSUMS.sha256\n'
    return 1
  }
  [[ ! -e "$s/.shippi-complete" ]] || {
    printf '        a checksum enumeration failure still completed the snapshot\n'
    return 1
  }
}

test_excludes_caches_but_keeps_data() {
  local snap
  snap="$(newest_snapshot)" || return 1

  [[ ! -e "$snap/home/.cache" ]] || {
    printf '        .cache was copied\n'
    return 1
  }
  [[ ! -e "$snap/home/.npm/_cacache" ]] || {
    printf '        .npm/_cacache was copied\n'
    return 1
  }
  [[ ! -e "$snap/home/proj/node_modules" ]] || {
    printf '        node_modules was copied\n'
    return 1
  }
  [[ ! -e "$snap/home/.hermes/cache" ]] || {
    printf '        .hermes/cache was copied\n'
    return 1
  }

  [[ -f "$snap/home/.config/keep.conf" ]] || {
    printf '        .config was not copied\n'
    return 1
  }
  [[ -f "$snap/home/.hermes/data.txt" ]] || {
    printf '        .hermes was not copied\n'
    return 1
  }
  [[ -d "$snap/home/work" ]] || {
    printf '        work was not copied\n'
    return 1
  }
}

# ---------------------------------------------------------------------------

test_second_run_hardlinks_unchanged_files() {
  local snap1 snap2 keep1 keep2 file1 file2 out rc
  snap1="$(newest_snapshot)" || return 1
  keep1="$(stat -c %i "$snap1/home/.config/keep.conf")"
  file1="$(stat -c %i "$snap1/home/work/project/file.txt")"

  sleep 1
  printf 'changed-data\n' >"$TEST_HOME/work/project/file.txt"

  out="$(run_backup --dest "$DEST" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        second backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }

  snap2="$(newest_snapshot)" || return 1
  [[ $snap1 != "$snap2" ]] || {
    printf '        second run reused the first snapshot\n'
    return 1
  }

  # The image did not change, so its archive must be shared, not re-saved:
  # a 4 GiB image set re-saved on every run is how a backup drive fills up.
  local img1 img2 saves
  img1="$(find "$snap1/docker/images" -name '*.tar.gz' | head -n 1)"
  img2="$(find "$snap2/docker/images" -name '*.tar.gz' | head -n 1)"
  [[ -n $img1 && -n $img2 ]] || {
    printf '        image archive missing in one of the snapshots\n'
    return 1
  }
  [[ $(stat -c %i "$img1") == "$(stat -c %i "$img2")" ]] || {
    printf '        unchanged image archive was re-saved instead of hardlinked\n'
    return 1
  }
  saves="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  [[ $saves -eq 1 ]] || {
    printf '        docker save ran %s times for one unchanged image\n' "$saves"
    return 1
  }

  keep2="$(stat -c %i "$snap2/home/.config/keep.conf")"
  [[ $keep1 == "$keep2" ]] || {
    printf '        unchanged file was not hardlinked (inode changed)\n'
    return 1
  }
  [[ $(stat -c %h "$snap2/home/.config/keep.conf") -eq 2 ]] || {
    printf '        unchanged file link count is not 2\n'
    return 1
  }

  file2="$(stat -c %i "$snap2/home/work/project/file.txt")"
  [[ $file1 != "$file2" ]] || {
    printf '        modified file kept the old inode\n'
    return 1
  }
  [[ $(cat "$snap2/home/work/project/file.txt") == "changed-data" ]] || {
    printf '        modified file did not get the new content\n'
    return 1
  }

  [[ $(readlink "$(host_dir)/latest") == "${snap2##*/}" ]] || {
    printf '        latest does not point at the newest snapshot\n'
    return 1
  }
}

test_prune_keeps_foreign_directories() {
  local hostdir older out rc count
  hostdir="$(host_dir)" || return 1
  older="$(snapshot_dirs | head -n 1)"
  mkdir -p "$hostdir/foreign-dir"
  printf 'keep me\n' >"$hostdir/foreign-dir/keep.txt"

  sleep 1
  out="$(run_backup --dest "$DEST" --allow-unmounted --yes --prune 1 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --prune run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }

  [[ ! -e $older ]] || {
    printf '        the older snapshot was not pruned\n'
    return 1
  }
  [[ -f "$hostdir/foreign-dir/keep.txt" ]] || {
    printf '        a foreign directory without .shippi-snapshot was deleted\n'
    return 1
  }

  count="$(snapshot_dirs | wc -l | tr -d ' ')"
  [[ $count -eq 1 ]] || {
    printf '        expected 1 snapshot after --prune 1, found %s\n' "$count"
    return 1
  }
}

# ---------------------------------------------------------------------------

test_verify_passes_then_fails_on_corruption() {
  local snap out rc
  snap="$(newest_snapshot)" || return 1

  out="$(run_backup --verify "$snap" 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --verify on a good snapshot exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"verify: "*" ok, 0 failed"* ]] || {
    printf '        --verify did not print a summary: %s\n' "$out"
    return 1
  }

  printf 'corrupted\n' >>"$snap/system/host.txt"
  out="$(run_backup --verify "$snap" 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        --verify on a corrupted snapshot exited %s, expected 1\n' "$rc"
    return 1
  }
  [[ $out == *FAILED* ]] || {
    printf '        --verify did not name the failed artefact\n'
    return 1
  }
}

test_dry_run_writes_nothing() {
  local d="$ROOT/dryrun-dest" out rc
  out="$(run_backup --dest "$d" --allow-unmounted --yes --dry-run 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --dry-run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ ! -e $d ]] || {
    printf '        --dry-run created %s\n' "$d"
    return 1
  }
  [[ $out == *"Dry run: nothing written."* ]] || {
    printf '        --dry-run did not print its plan\n'
    return 1
  }
}

test_fast_still_produces_a_valid_snapshot() {
  local out rc snap
  sleep 1
  out="$(run_backup --dest "$DEST" --allow-unmounted --yes --fast 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --fast run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }

  snap="$(newest_snapshot)" || return 1
  [[ -f "$snap/.shippi-snapshot" ]] || return 1
  grep -q '^  home: ok$' "$snap/MANIFEST.txt" || {
    printf '        --fast did not report home as ok\n'
    return 1
  }
  ( cd "$snap" && sha256sum -c CHECKSUMS.sha256 >/dev/null 2>&1 ) || {
    printf '        --fast snapshot checksums do not verify\n'
    return 1
  }
}

test_component_failure_keeps_home_and_exits_1() {
  local failbin="$ROOT/failbin" d="$ROOT/faildest" out rc snap
  mkdir -p "$failbin"
  cat >"$failbin/docker" <<'SHIM'
#!/usr/bin/env bash
if [[ ${1:-} == info ]]; then
  exit 1
fi
exit 0
SHIM
  chmod +x "$failbin/docker"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$failbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        a failed component exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }

  snap="$(find "$d/shippi-backup" -name .shippi-snapshot -printf '%h\n' 2>/dev/null | head -n 1)"
  [[ -n $snap && -f "$snap/.shippi-snapshot" ]] || {
    printf '        the snapshot was not kept after a component failure\n'
    return 1
  }
  cmp -s "$TEST_HOME/work/project/file.txt" "$snap/home/work/project/file.txt" || {
    printf '        the home snapshot was lost when docker failed\n'
    return 1
  }
  grep -q '^  docker: FAILED: ' "$snap/MANIFEST.txt" || {
    printf '        MANIFEST does not name the docker failure\n'
    return 1
  }
  grep -q '^  home: ok$' "$snap/MANIFEST.txt" || {
    printf '        MANIFEST does not report home as ok\n'
    return 1
  }
}

# ---------------------------------------------------------------------------

test_failed_run_does_not_prune() {
  local d="$ROOT/prunedest" failbin="$ROOT/prunefail" out rc before after i
  mkdir -p "$failbin"
  printf '#!/usr/bin/env bash\n[[ ${1:-} == info ]] && exit 1\nexit 0\n' >"$failbin/docker"
  chmod +x "$failbin/docker"

  # Two clean snapshots, then a failing run that asks for --prune 1. The older
  # snapshot must survive: a partial snapshot is not a replacement for a good
  # one, so pruning next to a failure is how a backup becomes data loss.
  for i in 1 2; do
    out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)" || {
      printf '        clean run %s exited non-zero:\n%s\n' "$i" "$out"
      return 1
    }
    sleep 1
  done
  before="$(find "$d" -name .shippi-snapshot -printf '%h\n' | wc -l | tr -d ' ')"
  [[ $before -eq 2 ]] || {
    printf '        expected 2 snapshots before the failing run, found %s\n' "$before"
    return 1
  }

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$failbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --prune 1 </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        the failing run exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }

  after="$(find "$d" -name .shippi-snapshot -printf '%h\n' | wc -l | tr -d ' ')"
  [[ $after -eq 3 ]] || {
    printf '        the failing run pruned old snapshots (%s -> %s)\n' "$before" "$after"
    return 1
  }
  [[ $out == *"not pruning"* ]] || {
    printf '        the failing run did not say it skipped pruning\n'
    return 1
  }
}

test_prune_counts_only_completed_snapshots() {
  local d="$ROOT/prunecomplete" failbin="$ROOT/prunecomplete-fail"
  local out rc first failed newest count
  mkdir -p "$failbin"
  printf '#!/usr/bin/env bash\n[[ ${1:-} == info ]] && exit 1\nexit 0\n' >"$failbin/docker"
  chmod +x "$failbin/docker"

  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first clean run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  first="$(snapshot_of "$d")"
  [[ -f "$first/.shippi-complete" ]] || return 1

  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$failbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        failed run exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  failed="$(snapshot_of "$d")"
  [[ $failed != "$first" && ! -e "$failed/.shippi-complete" ]] || {
    printf '        the failed run did not leave a distinct incomplete snapshot\n'
    return 1
  }

  # The pruning run adds a complete snapshot, so keep=2 is the smallest count
  # where the incomplete snapshot can steal the older complete snapshot's slot.
  sleep 1
  out="$(run_backup --dest "$d" --allow-unmounted --yes --prune 2 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --prune 2 run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  newest="$(snapshot_of "$d")"
  [[ -d $first && -f "$first/.shippi-complete" ]] || {
    printf '        an incomplete snapshot displaced a completed retention slot\n'
    return 1
  }
  [[ ! -e $failed ]] || {
    printf '        the incomplete snapshot was not pruned\n'
    return 1
  }
  [[ -d $newest && -f "$newest/.shippi-complete" ]] || {
    printf '        the newest completed snapshot was not retained\n'
    return 1
  }
  count="$(find "$d" -name .shippi-complete -printf '%h\n' | wc -l | tr -d ' ')"
  [[ $count -eq 2 ]] || {
    printf '        expected 2 completed snapshots after --prune 2, found %s\n' "$count"
    return 1
  }
}

# ---------------------------------------------------------------------------
# Regressions for the CodeRabbit review and the two-axis review
# ---------------------------------------------------------------------------

snapshot_of() {
  find "$1/shippi-backup" -name .shippi-snapshot -printf '%h\n' 2>/dev/null |
    grep -vF -e '/.shippi-retiring-' -e '/.shippi-retiring/' | sort | tail -n 1
}

test_concurrent_run_cannot_prune_an_active_snapshot() {
  # Two overlapping runs would race: the later run could finish first and
  # --prune the earlier run's still-in-progress snapshot (its ownership marker
  # is on disk before its data). The host lock must make the second run fail
  # without pruning, and the next run must proceed once the lock is released.
  local d="$ROOT/lockdest" out rc snap1 hostdir lockfile lockfd
  if ! command -v flock >/dev/null 2>&1; then
    printf '        skip: flock(1) is not available to hold the lock\n'
    return 0
  fi

  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  snap1="$(snapshot_of "$d")"
  hostdir="$(dirname "$snap1")"
  lockfile="$hostdir/.lock"

  # Simulate an earlier run that is still active by holding the host lock.
  exec {lockfd}>"$lockfile"
  flock -n "$lockfd" || {
    printf '        could not hold the host lock\n'
    return 1
  }

  # A second run with --prune 1 must fail (lock held) and must not delete the
  # active snapshot.
  out="$(run_backup --dest "$d" --allow-unmounted --yes --prune 1 2>&1)"; rc=$?
  [[ $rc -ne 0 ]] || {
    printf '        the second run succeeded while the lock was held\n'
    return 1
  }
  [[ $out == *"already running"* ]] || {
    printf '        the second run did not report the lock:\n%s\n' "$out"
    return 1
  }
  [[ -d $snap1 ]] || {
    printf '        the active snapshot was pruned by the blocked run\n'
    return 1
  }
  [[ $(find "$hostdir" -name .shippi-snapshot -printf '%h\n' | wc -l | tr -d ' ') -eq 1 ]] || {
    printf '        the blocked run still created a snapshot\n'
    return 1
  }

  # Release the lock; the next run must proceed and prune the older snapshot.
  flock -u "$lockfd"
  exec {lockfd}>&-
  sleep 1
  out="$(run_backup --dest "$d" --allow-unmounted --yes --prune 1 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        the run after release exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ ! -e $snap1 ]] || {
    printf '        the released run did not prune the older snapshot\n'
    return 1
  }
}

test_bundle_paths_preserve_structure() {
  local d="$ROOT/structure-dest" out rc s
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  # Preserving "/" must not let work/a/b and work/a__b collide on one bundle.
  [[ -s "$s/repos/bundles/work/a/b.bundle" ]] || {
    printf '        nested repo bundle missing (%s)\n' "$s/repos/bundles/work/a/b.bundle"
    return 1
  }
  [[ -s "$s/repos/bundles/work/a__b.bundle" ]] || {
    printf '        underscore repo bundle missing\n'
    return 1
  }
  # Identical repositories can produce byte-identical bundles, so the inode (not
  # the content) is what proves they were not flattened onto one file.
  [[ $(stat -c %i "$s/repos/bundles/work/a/b.bundle") != "$(stat -c %i "$s/repos/bundles/work/a__b.bundle")" ]] || {
    printf '        two repositories share one inode\n'
    return 1
  }
  test_git -C "$TEST_HOME/work/a/b" bundle verify "$s/repos/bundles/work/a/b.bundle" >/dev/null 2>&1 || {
    printf '        nested bundle does not verify\n'
    return 1
  }
  grep -q '^path: work/a/b$' "$s/repos/repos.txt" || {
    printf '        repos.txt does not record the nested path\n'
    return 1
  }
  grep -q '^  bundle: bundles/work/a/b.bundle$' "$s/repos/repos.txt" || {
    printf '        repos.txt does not record the bundles/ path\n'
    return 1
  }
  # --verify must find bundles in subdirectories too.
  out="$(run_backup --verify "$s" 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --verify on structure-preserving bundles exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
}

test_repo_named_repos_txt_does_not_block_inventory() {
  # A repository under $HOME/repos.txt/ must not collide with the repos/repos.txt
  # inventory file: bundles live in repos/bundles/, so the run succeeds.
  local hh="$ROOT/repostxthome" d="$ROOT/repostxtdest" r out rc s
  r="$hh/repos.txt/service"
  mkdir -p "$r"
  test_git -C "$r" init -q || return 1
  test_git -C "$r" config user.email test@example.com
  test_git -C "$r" config user.name Test
  printf 'data\n' >"$r/file.txt"
  test_git -C "$r" add file.txt
  test_git -C "$r" commit -qm 'initial' || return 1

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup with a repo named repos.txt exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  [[ -f "$s/repos/repos.txt" &&
     -s "$s/repos/bundles/repos.txt/service.bundle" ]] || {
    printf '        the repos.txt inventory or its bundle is missing\n'
    return 1
  }
  grep -q '^  bundle: bundles/repos.txt/service.bundle$' "$s/repos/repos.txt" || {
    printf '        repos.txt does not record the bundles/ path\n'
    return 1
  }
}

test_dest_with_glob_chars_is_excluded() {
  # Its own throwaway HOME: a destination inside $HOME is the case under test,
  # and nesting that backup inside the shared fixture would balloon every
  # later snapshot.
  local gh="$ROOT/globhome" out rc s
  mkdir -p "$gh/work" "$gh/backup1"
  printf 'data\n' >"$gh/work/file.txt"
  test_git -C "$gh/backup1" init -q
  test_git -C "$gh/backup1" config user.email test@example.com
  test_git -C "$gh/backup1" config user.name Test
  printf 'sibling\n' >"$gh/backup1/file.txt"
  test_git -C "$gh/backup1" add file.txt
  test_git -C "$gh/backup1" commit -qm 'initial'

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$gh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$gh/backup[1]" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup into a bracketed path exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$gh/backup[1]")"
  # Escaping stops rsync from treating [1] as a character class and copying the
  # destination into its own source tree. find -path needs the same escaping:
  # unescaped, its prune would also hide the literal backup1 sibling's repo.
  [[ ! -e "$s/home/backup[1]" ]] || {
    printf '        the destination was copied into the snapshot\n'
    return 1
  }
  [[ -f "$s/home/backup1/file.txt" && -s "$s/repos/bundles/backup1.bundle" ]] || {
    printf '        the bracketed prune excluded the literal backup1 sibling\n'
    return 1
  }
  [[ -f "$s/home/work/file.txt" ]] || {
    printf '        home data was lost\n'
    return 1
  }
}

test_dest_with_literal_backslash_is_excluded() {
  # A destination with a literal backslash has no wildcard, so rsync matches it
  # literally. Doubling the backslash in the exclude rule would stop it matching
  # and let the destination be copied into its own source tree.
  local gh="$ROOT/backslashhome" out rc s
  mkdir -p "$gh/work" "$gh/backupb"
  printf 'data\n' >"$gh/work/file.txt"
  test_git -C "$gh/backupb" init -q
  test_git -C "$gh/backupb" config user.email test@example.com
  test_git -C "$gh/backupb" config user.name Test
  printf 'sibling\n' >"$gh/backupb/file.txt"
  test_git -C "$gh/backupb" add file.txt
  test_git -C "$gh/backupb" commit -qm 'initial'

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$gh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$gh/backup\b" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup into a backslash path exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$gh/backup\b")"
  [[ ! -e "$s/home/backup\b" ]] || {
    printf '        the destination was copied into the snapshot\n'
    return 1
  }
  # find -path is different: its backslash is always an escape, so the literal
  # destination needs a doubled backslash or the prune also hides backupb.
  [[ -f "$s/home/backupb/file.txt" && -s "$s/repos/bundles/backupb.bundle" ]] || {
    printf '        the backslash prune excluded the literal backupb sibling\n'
    return 1
  }
  [[ -f "$s/home/work/file.txt" ]] || {
    printf '        home data was lost\n'
    return 1
  }
}

test_destination_with_newline_is_refused() {
  # A destination whose basename ends in a newline: command substitution strips
  # the trailing newline, so without a guard the script would validate one
  # directory (name minus the newline) and write there. It must refuse before
  # writing anything, leaving neither the newline path nor its stripped form.
  local d="$ROOT/nl-dest"$'\n'
  local out rc
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        a destination ending in a newline exited %s, expected 2:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"newline"* ]] || {
    printf '        the refusal did not mention the newline:\n%s\n' "$out"
    return 1
  }
  [[ ! -e "$d" ]] || {
    printf '        the newline destination was written\n'
    return 1
  }
  [[ ! -e "$ROOT/nl-dest" ]] || {
    printf '        the newline-stripped destination was written\n'
    return 1
  }
}

test_symlinked_home_repos_are_discovered() {
  # GNU find (default -P) does not descend into a symlink given as a starting
  # point, so a $HOME that is itself a symlink used to make find_home_repos see
  # nothing and record every repo as skipped. The walk must use the resolved
  # home (HOME_ABS), not $HOME.
  local realhome="$ROOT/symlink-real-home"
  local linkhome="$ROOT/symlink-home"
  local d="$ROOT/symlinkdest"
  local out rc s

  mkdir -p "$realhome/work/repo"
  printf 'data\n' >"$realhome/work/repo/file.txt"
  test_git -C "$realhome/work/repo" init -q
  test_git -C "$realhome/work/repo" config user.email test@example.com
  test_git -C "$realhome/work/repo" config user.name Test
  test_git -C "$realhome/work/repo" add file.txt
  test_git -C "$realhome/work/repo" commit -qm 'initial'
  ln -s "$realhome" "$linkhome"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$linkhome" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup with a symlinked HOME exited %s:\n%s\n' "$rc" "$out"
    return 1
  }

  s="$(snapshot_of "$d")"
  cmp -s "$realhome/work/repo/file.txt" "$s/home/work/repo/file.txt" || {
    printf '        home data was not copied under a symlinked HOME\n'
    return 1
  }
  [[ -s "$s/repos/bundles/work/repo.bundle" ]] || {
    printf '        repo bundle missing under a symlinked HOME\n'
    return 1
  }
  test_git -C "$realhome/work/repo" bundle verify "$s/repos/bundles/work/repo.bundle" >/dev/null 2>&1 || {
    printf '        repo bundle under a symlinked HOME does not verify\n'
    return 1
  }
  grep -q '^  repos: ok$' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report repos as ok:\n%s\n' "$(grep '^  repos:' "$s/MANIFEST.txt")"
    return 1
  }
}

test_tag_set_change_forces_resave() {
  local d="$ROOT/tagdest" out rc s1 s2 before after
  printf 'fakeimage:latest\n' >"$FAKE_BIN/tags"
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"
  before="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"

  # The image gains a second tag while tags[0] and the ID stay the same: the
  # old archive no longer describes this image, so it must be saved again.
  printf 'fakeimage:latest\nfakeimage:release\n' >"$FAKE_BIN/tags"
  sleep 1
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        second run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s2="$(snapshot_of "$d")"
  after="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  [[ $after -gt $before ]] || {
    printf '        a changed tag set reused the old archive (saves %s -> %s)\n' "$before" "$after"
    return 1
  }
  local a1 a2
  a1="$(find "$s1/docker/images" -name '*.tar.gz' | head -n 1)"
  a2="$(find "$s2/docker/images" -name '*.tar.gz' | head -n 1)"
  [[ ${a1##*/} != "${a2##*/}" ]] || {
    printf '        archive name did not change with the tag set\n'
    return 1
  }
  gzip -dc "$a2" 2>/dev/null | tar -xO ./manifest.json 2>/dev/null |
    grep -q 'fakeimage:release' || {
    printf '        the new archive does not carry the new tag\n'
    return 1
  }
  printf 'fakeimage:latest\n' >"$FAKE_BIN/tags"
}

test_platform_set_change_forces_resave() {
  # `docker save` (no --platform) writes every locally available platform, but
  # the image ID is the stable index digest, so pulling a variant leaves the ID
  # and tag unchanged while changing what a fresh save would write. Reuse must
  # key on the available platform set read from the daemon's manifests=1 API.
  local d="$ROOT/platformdest" out rc s1 s2 before after curlbin="$ROOT/platformcurl"
  local a1 a2
  rm -f "$FAKE_BIN/descriptor"
  # Any early return must not leak the index descriptor into later tests.
  trap 'rm -f "$FAKE_BIN/descriptor"' RETURN
  printf 'fakeimage:latest\n' >"$FAKE_BIN/tags"
  # The image is multi-platform: its target descriptor is an OCI index.
  printf '{"mediaType":"application/vnd.oci.image.index.v1+json","digest":"sha256:%s","size":994}\n' \
    '1111111111111111111111111111111111111111111111111111111111111111' >"$FAKE_BIN/descriptor"

  # Fake curl answers the daemon's /images/<id>/json?manifests=1 with a canned
  # response (mutable so the test can add a variant between runs).
  mkdir -p "$curlbin"
  printf '%s\n' '{"Manifests":[{"Available":true,"Descriptor":{"digest":"sha256:aaaa1111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","platform":{"os":"linux","architecture":"arm64"}}}]}' \
    >"$curlbin/manifests.json"
  cat >"$curlbin/curl" <<'SHIM'
#!/usr/bin/env bash
set -u
here="$(dirname "$0")"
cat "$here/manifests.json"
SHIM
  chmod +x "$curlbin/curl"

  run_platform_backup() {
    env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP -u DOCKER_HOST \
      HOME="$TEST_HOME" PATH="$curlbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
      bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null
  }

  out="$(run_platform_backup 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"
  before="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"

  # The image gains a non-preferred variant; the listed ID and tag are unchanged.
  printf '%s\n' '{"Manifests":[{"Available":true,"Descriptor":{"digest":"sha256:aaaa1111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","platform":{"os":"linux","architecture":"arm64"}}},{"Available":true,"Descriptor":{"digest":"sha256:bbbb2222bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","platform":{"os":"linux","architecture":"amd64"}}}]}' \
    >"$curlbin/manifests.json"
  sleep 1
  out="$(run_platform_backup 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        second run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s2="$(snapshot_of "$d")"
  after="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  [[ $after -gt $before ]] || {
    printf '        a changed platform set reused the old archive (saves %s -> %s)\n' "$before" "$after"
    return 1
  }
  a1="$(find "$s1/docker/images" -name '*.tar.gz' | head -n 1)"
  a2="$(find "$s2/docker/images" -name '*.tar.gz' | head -n 1)"
  [[ ${a1##*/} != "${a2##*/}" ]] || {
    printf '        archive name did not change with the platform set\n'
    return 1
  }
  rm -f "$FAKE_BIN/descriptor"
}

test_interrupted_snapshot_is_not_reused() {
  local d="$ROOT/truncdest" out rc s1 s2 before after arch
  # Pin the tag set: the tag test above leaves a second tag behind when it
  # fails, and a changing name would hide a reuse bug.
  printf 'fakeimage:latest\n' >"$FAKE_BIN/tags"
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"

  # A run killed mid-copy leaves a truncated archive and no completion marker.
  arch="$(find "$s1/docker/images" -name '*.tar.gz' | head -n 1)"
  printf 'not a gzip stream\n' >"$arch"
  rm -f -- "$s1/.shippi-complete"

  before="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  sleep 1
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        second run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  after="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  [[ $after -gt $before ]] || {
    printf '        the truncated archive was hardlinked instead of re-saved\n'
    return 1
  }
  s2="$(snapshot_of "$d")"
  arch="$(find "$s2/docker/images" -name '*.tar.gz' | head -n 1)"
  gzip -t "$arch" 2>/dev/null || {
    printf '        the new archive is not a valid gzip stream\n'
    return 1
  }
  [[ -z "$(find "$d" -name '*.partial' -print -quit 2>/dev/null)" ]] || {
    printf '        a .partial file was left behind\n'
    return 1
  }
}

test_corrupted_archive_is_not_reused() {
  # .shippi-complete only proves the previous run finished, not that the
  # archive bytes are still intact. Damage the archive *after* completion and
  # leave the marker in place: the reuse path must notice the checksum mismatch
  # and re-save, rather than hardlinking the damaged bytes into the new
  # snapshot (where write_checksums would then bless them as the new baseline).
  local d="$ROOT/corruptdest" out rc s1 s2 before after arch
  printf 'fakeimage:latest\n' >"$FAKE_BIN/tags"
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"

  arch="$(find "$s1/docker/images" -name '*.tar.gz' | head -n 1)"
  printf 'not a gzip stream\n' >"$arch"
  [[ -f "$s1/.shippi-complete" ]] || {
    printf '        the first snapshot lost its completion marker\n'
    return 1
  }

  before="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  sleep 1
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        second run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  after="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  [[ $after -gt $before ]] || {
    printf '        a corrupted archive was hardlinked instead of re-saved\n'
    return 1
  }
  s2="$(snapshot_of "$d")"
  arch="$(find "$s2/docker/images" -name '*.tar.gz' | head -n 1)"
  gzip -t "$arch" 2>/dev/null || {
    printf '        the new archive is not a valid gzip stream\n'
    return 1
  }
}

test_archive_without_recorded_id_is_rejected() {
  printf 'fakeimage:latest\n' >"$FAKE_BIN/tags"
  local badbin="$ROOT/idlessbin" d="$ROOT/idlessdest" out rc s
  mkdir -p "$badbin"
  cat >"$badbin/docker" <<'SHIM'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  info) printf 'Server Version: fake\n'; exit 0 ;;
  image)
    if [[ ${2:-} == ls ]]; then
      printf 'sha256:3333333333333333333333333333333333333333333333333333333333333333\tfakeimage:latest\n'
      exit 0
    fi
    ;;
  save)
    # A tag that moved between the listing and the save: the archive holds a
    # different image than the one whose ID the filename records.
    tmp="$(mktemp -d)"
    printf '{"architecture":"amd64"}\n' >"$tmp/444444444444.json"
    printf '[{"Config":"444444444444.json","RepoTags":["fakeimage:latest"],"Layers":[]}]' >"$tmp/manifest.json"
    tar -cf - -C "$tmp" ./444444444444.json ./manifest.json 2>/dev/null
    rm -rf "$tmp"
    exit 0
    ;;
esac
exit 0
SHIM
  chmod +x "$badbin/docker"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$badbin:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        a mislabelled archive exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  docker: FAILED: ' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report the docker failure\n'
    return 1
  }
  [[ -z "$(find "$s/docker/images" -name '*.tar.gz' -print -quit 2>/dev/null)" ]] || {
    printf '        a mislabelled archive was kept\n'
    return 1
  }
  [[ -z "$(find "$d" -name '*.partial' -print -quit 2>/dev/null)" ]] || {
    printf '        a .partial file was left behind\n'
    return 1
  }
}

test_archive_with_corrupt_gzip_crc_is_rejected() {
  # A gzip stream whose tar bytes are intact but whose trailing CRC is wrong
  # still lists cleanly: gzip only reports the CRC mismatch at end-of-stream,
  # after it has already written the whole listing for tar, so the listing
  # pipeline's `set +o pipefail` cannot see it. The validation must run an
  # explicit full-stream gzip integrity check first, or the corrupt archive is
  # published as if it were good.
  local crcbin="$ROOT/crcbin" d="$ROOT/crcdest" out rc s
  mkdir -p "$crcbin"
  cat >"$crcbin/gzip" <<'SHIM'
#!/usr/bin/env bash
set -u
# Intercept the script's `gzip -1` compression: produce a valid stream, then
# zero the trailing CRC so `gzip -t` fails while the tar bytes stay complete.
if [[ ${1:-} == -1 ]]; then
  tmp="$(mktemp)"
  /bin/gzip -1 >"$tmp" || exit $?
  size="$(stat -c %s "$tmp")"
  printf '\000\000\000\000' | dd of="$tmp" bs=1 seek=$((size - 8)) conv=notrunc 2>/dev/null
  cat "$tmp"
  rm -f -- "$tmp"
  exit 0
fi
exec /bin/gzip "$@"
SHIM
  chmod +x "$crcbin/gzip"

  printf 'fakeimage:latest\n' >"$FAKE_BIN/tags"
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$crcbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        a corrupt-CRC archive exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  docker: FAILED: ' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report the docker failure\n'
    return 1
  }
  [[ -z "$(find "$s/docker/images" -name '*.tar.gz' -print -quit 2>/dev/null)" ]] || {
    printf '        a corrupt-CRC archive was kept\n'
    return 1
  }
  [[ -z "$(find "$d" -name '*.partial' -print -quit 2>/dev/null)" ]] || {
    printf '        a .partial file was left behind\n'
    return 1
  }
}

test_tag_moved_between_listing_and_save_is_rejected() {
  local badbin="$ROOT/movedbin" d="$ROOT/moveddest" out rc s
  mkdir -p "$badbin"
  cat >"$badbin/docker" <<'SHIM'
#!/usr/bin/env bash
set -u
A=3333333333333333333333333333333333333333333333333333333333333333
B=4444444444444444444444444444444444444444444444444444444444444444
case "${1:-}" in
  info) printf 'Server Version: fake\n'; exit 0 ;;
  image)
    if [[ ${2:-} == ls ]]; then
      printf 'sha256:%s\tfakeimage:latest\n' "$A"
      printf 'sha256:%s\tfakeimage:v2\n' "$A"
      exit 0
    fi
    ;;
  save)
    # fakeimage:v2 moved to image B between the listing and the save. The
    # archive still contains the recorded image (via fakeimage:latest), so a
    # presence-only check would pass, but v2 now maps onto a different image.
    tmp="$(mktemp -d)"
    printf '{"architecture":"amd64"}\n' >"$tmp/$A.json"
    printf '{"architecture":"arm64"}\n' >"$tmp/$B.json"
    printf '[{"Config":"%s.json","RepoTags":["fakeimage:latest"],"Layers":[]},{"Config":"%s.json","RepoTags":["fakeimage:v2"],"Layers":[]}]' "$A" "$B" >"$tmp/manifest.json"
    tar -cf - -C "$tmp" "./$A.json" "./$B.json" ./manifest.json 2>/dev/null
    rm -rf "$tmp"
    exit 0
    ;;
esac
exit 0
SHIM
  chmod +x "$badbin/docker"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$badbin:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        a moved tag exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  docker: FAILED: ' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report the docker failure\n'
    return 1
  }
  [[ -z "$(find "$s/docker/images" -name '*.tar.gz' -print -quit 2>/dev/null)" ]] || {
    printf '        an archive with a moved tag was kept\n'
    return 1
  }
  [[ -z "$(find "$d" -name '*.partial' -print -quit 2>/dev/null)" ]] || {
    printf '        a .partial file was left behind\n'
    return 1
  }
}

test_failed_archive_rename_marks_component_failed() {
  local mvbin="$ROOT/mvfail" d="$ROOT/mvfaildest" out rc s
  mkdir -p "$mvbin"
  cat >"$mvbin/mv" <<'SHIM'
#!/usr/bin/env bash
# Only the archive rename carries a .partial source; the manifest and checksum
# writes must keep working, so everything else falls through to the real mv.
for a in "$@"; do
  case "$a" in
    *.partial) exit 1 ;;
  esac
done
exec /bin/mv "$@"
SHIM
  chmod +x "$mvbin/mv"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$mvbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        a failed rename exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  docker: FAILED: ' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report the docker failure\n'
    return 1
  }
  [[ -z "$(find "$d" -name '*.partial' -print -quit 2>/dev/null)" ]] || {
    printf '        a .partial file was left behind\n'
    return 1
  }
  [[ -z "$(find "$s/docker/images" -name '*.tar.gz' -print -quit 2>/dev/null)" ]] || {
    printf '        an unrenamed archive was reported as ok\n'
    return 1
  }
}

test_verify_includes_hidden_directory_bundles() {
  # Its own throwaway HOME so a hidden repo does not disturb the shared fixture.
  local hh="$ROOT/hiddenhome" d="$ROOT/hiddendest" out rc s
  mkdir -p "$hh/work/.private/repo"
  printf 'secret\n' >"$hh/work/.private/repo/README.md"
  HOME="$hh" git -C "$hh/work/.private/repo" init -q
  HOME="$hh" git -C "$hh/work/.private/repo" config user.email test@example.com
  HOME="$hh" git -C "$hh/work/.private/repo" config user.name Test
  HOME="$hh" git -C "$hh/work/.private/repo" add README.md
  HOME="$hh" git -C "$hh/work/.private/repo" commit -qm 'initial'

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  [[ -s "$s/repos/bundles/work/.private/repo.bundle" ]] || {
    printf '        hidden repo bundle missing\n'
    return 1
  }
  out="$(run_backup --verify "$s" 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --verify exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"repos/bundles/work/.private/repo.bundle: bundle OK"* ]] || {
    printf '        --verify did not verify the hidden-directory bundle:\n%s\n' "$out"
    return 1
  }
}

test_containerd_store_archive_is_accepted() {
  # The containerd image store (Moby 28+) reports the *manifest* digest as the
  # image ID, while the compat manifest.json's Config field holds the *config*
  # digest. A config-only comparison would reject this valid archive; presence
  # of the manifest digest in the listing plus a single-entry manifest is what
  # accepts it.
  local cbin="$ROOT/c8dbin" d="$ROOT/c8ddest" out rc s
  mkdir -p "$cbin"
  cat >"$cbin/docker" <<'SHIM'
#!/usr/bin/env bash
set -u
MD=5555555555555555555555555555555555555555555555555555555555555555
CD=6666666666666666666666666666666666666666666666666666666666666666
case "${1:-}" in
  info) printf 'Server Version: fake\n'; exit 0 ;;
  image)
    if [[ ${2:-} == ls ]]; then
      printf 'sha256:%s\tfakeimage:latest\n' "$MD"
      exit 0
    fi
    ;;
  save)
    tmp="$(mktemp -d)"
    mkdir -p "$tmp/blobs/sha256"
    printf '{"architecture":"amd64"}\n' >"$tmp/blobs/sha256/$CD"
    printf '{"schemaVersion":2,"config":{"digest":"sha256:%s","size":100},"layers":[]}' "$CD" >"$tmp/blobs/sha256/$MD"
    printf '[{"Config":"blobs/sha256/%s","RepoTags":["fakeimage:latest"],"Layers":[]}]' "$CD" >"$tmp/manifest.json"
    printf '{"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:%s","size":100,"annotations":{"org.opencontainers.image.ref.name":"latest"}}]}' "$MD" >"$tmp/index.json"
    tar -cf - -C "$tmp" ./manifest.json ./index.json ./blobs 2>/dev/null
    rm -rf "$tmp"
    exit 0
    ;;
esac
exit 0
SHIM
  chmod +x "$cbin/docker"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$cbin:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        a containerd-store archive exited %s, expected 0:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  docker: ok$' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report docker as ok\n'
    return 1
  }
  [[ -n "$(find "$s/docker/images" -name '*.tar.gz' -print -quit 2>/dev/null)" ]] || {
    printf '        the valid archive was discarded\n'
    return 1
  }
}

test_with_volumes_streams_archives_client_side() {
  # A remote Docker context resolves `-v "$dir/volumes:/backup"` on the daemon
  # host, so tar writing into the container could succeed there while the
  # selected backup drive (on the client) gets nothing. The archive must be
  # streamed to stdout and written by the client, then checked before it is
  # published, so a failed or corrupt export never becomes a finalized archive.
  local volbin="$ROOT/volbin" d="$ROOT/voldest" out rc s arch
  mkdir -p "$volbin"
  cat >"$volbin/docker" <<'SHIM'
#!/usr/bin/env bash
set -u
here="$(dirname "$0")"
us=$'\x1f'
case "${1:-}" in
  info) printf 'Server Version: fake\n'; exit 0 ;;
  image)
    # No images: this test exercises the volume export path only.
    exit 0
    ;;
  volume)
    if [[ ${2:-} == ls && " $* " == *" -q "* ]]; then
      printf 'goodvol\nbadvol\ncorruptvol\nrecreatedvol\n'
      exit 0
    fi
    if [[ ${2:-} == inspect ]]; then
      fmt=""
      vols=()
      want_fmt=0
      for a in "${@:3}"; do
        if (( want_fmt )); then
          fmt="$a"
          want_fmt=0
          continue
        fi
        if [[ $a == --format ]]; then
          want_fmt=1
          continue
        fi
        vols+=("$a")
      done
      if [[ $fmt == *'{{.Name}}'* ]]; then
        for vol in "${vols[@]}"; do
          if [[ $vol == recreatedvol && -f $here/recreated ]]; then
            created='2026-12-17T01:00:00Z'
          else
            created='2026-12-17T00:00:00Z'
          fi
          printf '%s%s%s%s{"Name":"%s","CreatedAt":"%s","Driver":"local"}\n' \
            "$vol" "$us" "$created" "$us" "$vol" "$created"
        done
        exit 0
      fi
      if [[ $fmt == *'{{.CreatedAt}}'* ]]; then
        vol="${vols[0]:-${@: -1}}"
        if [[ $vol == recreatedvol && -f $here/recreated ]]; then
          printf '2026-12-17T01:00:00Z\n'
        else
          printf '2026-12-17T00:00:00Z\n'
        fi
        exit 0
      fi
      printf '[]\n'
      exit 0
    fi
    printf 'DRIVER    VOLUME NAME\n'
    exit 0
    ;;
  run)
    # The script runs: docker run --rm --network none \
    #   --mount type=volume,source="$vol",target=/data,readonly,volume-nocopy \
    #   HELPER_IMAGE tar -cz -C /data . -> write the tarball to stdout.
    printf '%s\n' "$*" >>"$here/run.log"
    vol=""
    for a in "$@"; do
      case "$a" in
        type=volume,source=*,target=/data*)
          vol="${a#type=volume,source=}"
          vol="${vol%%,*}"
          ;;
        *:/data:ro) vol="${a%%:*}" ;;
      esac
    done
    case "$vol" in
      goodvol|recreatedvol)
        # Simulate an authorized operator replacing recreatedvol while its
        # export is running: the post-export CreatedAt must no longer match.
        [[ $vol != recreatedvol ]] || : >"$here/recreated"
        tmp="$(mktemp -d)"
        printf 'volume payload\n' >"$tmp/payload.txt"
        tar -cz -C "$tmp" . 2>/dev/null
        rm -rf "$tmp"
        exit 0
        ;;
      corruptvol)
        # Exit 0 but a stream that is not a gzip archive: the client-side
        # integrity check must reject it rather than publish it.
        printf 'this is not a gzip stream\n'
        exit 0
        ;;
      *)
        # badvol (and anything unexpected) fails to export.
        exit 1
        ;;
    esac
    ;;
  ps|system|network|save)
    exit 0
    ;;
esac
exit 0
SHIM
  chmod +x "$volbin/docker"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$volbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --with-volumes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --with-volumes exited %s, expected 0:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"

  # The good volume's archive is written client-side into the snapshot.
  arch="$s/docker/volumes/goodvol.tar.gz"
  [[ -s $arch ]] || {
    printf '        the exported volume archive is missing or empty\n'
    return 1
  }
  gzip -t "$arch" 2>/dev/null || {
    printf '        the exported volume archive is corrupt\n'
    return 1
  }
  gzip -dc "$arch" 2>/dev/null | tar -xO ./payload.txt 2>/dev/null |
    grep -q 'volume payload' || {
    printf '        the volume archive does not contain the volume data\n'
    return 1
  }

  # A failed export and a corrupt-but-successful export must not become
  # finalized archives, and no .partial may survive.
  [[ ! -e "$s/docker/volumes/badvol.tar.gz" ]] || {
    printf '        a failed volume export left an archive\n'
    return 1
  }
  [[ ! -e "$s/docker/volumes/corruptvol.tar.gz" ]] || {
    printf '        a corrupt volume export was published\n'
    return 1
  }
  [[ ! -e "$s/docker/volumes/recreatedvol.tar.gz" ]] || {
    printf '        a volume recreated during export was published\n'
    return 1
  }
  [[ -z "$(find "$d" -name '*.partial' -print -quit 2>/dev/null)" ]] || {
    printf '        a .partial file was left behind\n'
    return 1
  }

  # Volume failures stay warning-only: docker is still ok, but the warnings are
  # recorded so the run is auditable.
  grep -q '^  docker: ok$' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report docker as ok\n'
    return 1
  }
  grep -q 'badvol: export failed' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not warn about the failed volume\n'
    return 1
  }
  grep -q 'corruptvol: export failed' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not warn about the corrupt volume\n'
    return 1
  }
  grep -q 'recreatedvol: export failed' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not warn about the recreated volume\n'
    return 1
  }
  # A read-only bind alone still lets Docker copy files from the helper image
  # into an empty volume; volume-nocopy must disable that copy-up.
  grep -qF 'type=volume,source=goodvol,target=/data,readonly,volume-nocopy' \
    "$volbin/run.log" || {
    printf '        helper mount did not disable volume copy-up:\n%s\n' \
      "$(cat "$volbin/run.log" 2>/dev/null)"
    return 1
  }
}

test_failed_run_does_not_update_latest() {
  local d="$ROOT/latestdest" failbin="$ROOT/latestfail" out rc h target
  mkdir -p "$failbin"
  printf '#!/usr/bin/env bash\n[[ ${1:-} == info ]] && exit 1\nexit 0\n' >"$failbin/docker"
  chmod +x "$failbin/docker"

  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)" || {
    printf '        clean run failed:\n%s\n' "$out"
    return 1
  }
  h="$(dirname "$(snapshot_of "$d")")"
  target="$(readlink "$h/latest")"

  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$failbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        failed run exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ "$(readlink "$h/latest")" == "$target" ]] || {
    printf '        latest was repointed at a failed snapshot\n'
    return 1
  }
}

test_prune_never_removes_latest_target() {
  # With --prune 1 the run must repoint latest before pruning, so latest never
  # dangles at a pruned snapshot: two snapshots, then a --prune 1 run that
  # deletes the first, leaving latest naming the surviving snapshot.
  local d="$ROOT/latestprune" out rc h first target
  local rmbin="$ROOT/latestprune-bin" real_rm prune_log prune_target
  local mvbin="$ROOT/latestprune-mv" real_mv retire_log retire_target
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)" || {
    printf '        first backup failed:\n%s\n' "$out"
    return 1
  }
  h="$(dirname "$(snapshot_of "$d")")"
  first="$(readlink "$h/latest")"

  # Final-state checks alone also pass if prune deletes the old latest target
  # and repoints the link afterwards. Observe the link at the retirement rename
  # (before the old snapshot name disappears) and in the deletion window.
  real_rm="$(command -v rm)" || return 1
  real_mv="$(command -v mv)" || return 1
  prune_log="$ROOT/latestprune-target"
  retire_log="$ROOT/latestprune-retire"
  mkdir -p "$rmbin" "$mvbin"
  cat >"$mvbin/mv" <<'SHIM'
#!/usr/bin/env bash
set -u
src=""
dst=""
for a in "$@"; do
  case "$a" in
    -T|--) continue ;;
  esac
  src="$dst"
  dst="$a"
done
case "$dst" in
  "$PRUNE_HOST_DIR"/.shippi-retiring/*)
    target="$(readlink "$PRUNE_HOST_DIR/latest" 2>/dev/null)" || exit 1
    printf '%s\n' "$target" >"$RETIRE_LOG" || exit 1
    [[ "$target" != "${src##*/}" &&
       -d "$PRUNE_HOST_DIR/$target" &&
       -f "$PRUNE_HOST_DIR/$target/.shippi-snapshot" ]] || exit 1
    ;;
esac
exec "$REAL_MV" "$@"
SHIM
  chmod +x "$mvbin/mv"
  cat >"$rmbin/rm" <<'SHIM'
#!/usr/bin/env bash
set -u
for a in "$@"; do
  case "$a" in
    "$PRUNE_HOST_DIR"/*)
      [[ -f "$a/.shippi-snapshot" ]] || continue
      target="$(readlink "$PRUNE_HOST_DIR/latest" 2>/dev/null)" || exit 1
      printf '%s\n' "$target" >"$PRUNE_LOG" || exit 1
      [[ "$target" != "${a##*/}" &&
         -d "$PRUNE_HOST_DIR/$target" &&
         -f "$PRUNE_HOST_DIR/$target/.shippi-snapshot" ]] || exit 1
      ;;
  esac
done
exec "$REAL_RM" "$@"
SHIM
  chmod +x "$rmbin/rm"

  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$mvbin:$rmbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    REAL_RM="$real_rm" PRUNE_HOST_DIR="$h" PRUNE_LOG="$prune_log" \
    REAL_MV="$real_mv" RETIRE_LOG="$retire_log" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --prune 1 </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --prune run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }

  [[ -f "$retire_log" ]] || {
    printf '        latest was not observed at the retirement rename:\n%s\n' "$out"
    return 1
  }
  retire_target="$(cat "$retire_log")"
  [[ "$retire_target" != "$first" ]] || {
    printf '        latest still pointed at the old snapshot when it was retired\n'
    return 1
  }

  [[ -f "$prune_log" ]] || {
    printf '        latest was missing or invalid when prune removed a snapshot:\n%s\n' "$out"
    return 1
  }
  prune_target="$(cat "$prune_log")"
  [[ "$prune_target" != "$first" ]] || {
    printf '        latest still pointed at the first snapshot when it was pruned\n'
    return 1
  }
  [[ ! -e "$h/$first" ]] || {
    printf '        the first snapshot was not pruned\n'
    return 1
  }

  target="$(readlink "$h/latest")"
  [[ "$target" != "$first" ]] || {
    printf '        latest still points at the first snapshot after --prune 1\n'
    return 1
  }
  [[ "$retire_target" == "$target" ]] || {
    printf '        latest changed after the retirement rename instead of before it\n'
    return 1
  }
  [[ "$prune_target" == "$target" ]] || {
    printf '        latest changed after pruning instead of before it\n'
    return 1
  }
  [[ -L "$h/latest" && -e "$h/latest" ]] || {
    printf '        latest does not point at an existing snapshot (target %s)\n' "$target"
    return 1
  }
  [[ -d "$h/$target" && -f "$h/$target/.shippi-snapshot" ]] || {
    printf '        latest target %s is not a snapshot directory\n' "$target"
    return 1
  }
}

test_user_file_at_latest_is_preserved_and_not_published() {
  # A regular (non-symlink) entry at the latest path is user data, not the
  # backup's pointer. The run must leave it in place, skip pruning that could
  # remove snapshots a restore would still use, and not report latest as
  # published.
  local d="$ROOT/latestfile" out rc h count
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)" || {
    printf '        first backup failed:\n%s\n' "$out"
    return 1
  }
  h="$(dirname "$(snapshot_of "$d")")"
  rm -f -- "$h/latest"
  printf 'user data\n' >"$h/latest"

  sleep 1
  out="$(run_backup --dest "$d" --allow-unmounted --yes --prune 1 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        run with a user file at latest exited %s:\n%s\n' "$rc" "$out"
    return 1
  }

  [[ -f "$h/latest" && ! -L "$h/latest" ]] || {
    printf '        the user file at latest was overwritten or replaced\n'
    return 1
  }
  [[ $(cat "$h/latest") == "user data" ]] || {
    printf '        the user file content changed\n'
    return 1
  }
  [[ $out != *"latest:   "* ]] || {
    printf '        the run reported latest as published:\n%s\n' "$out"
    return 1
  }
  [[ $out == *"not a symlink"* ]] || {
    printf '        the run did not report preserving the user entry:\n%s\n' "$out"
    return 1
  }
  [[ $out == *"not pruning"* ]] || {
    printf '        the run did not say it skipped pruning:\n%s\n' "$out"
    return 1
  }
  # Pruning must be skipped so both snapshots survive (the old one a restore
  # could still use, and the new one just created).
  count="$(find "$d" -name .shippi-snapshot -printf '%h\n' | wc -l | tr -d ' ')"
  [[ $count -eq 2 ]] || {
    printf '        expected 2 snapshots (prune skipped), found %s\n' "$count"
    return 1
  }
}

test_failed_latest_update_exits_1() {
  local lnbin="$ROOT/latestlnfail" d="$ROOT/latestlnfaildest"
  local real_ln out rc s h
  real_ln="$(command -v ln)" || return 1
  mkdir -p "$lnbin"
  cat >"$lnbin/ln" <<'SHIM'
#!/usr/bin/env bash
# Only the latest symlink update fails; hardlink reuse keeps the real ln.
[[ ${1:-} == -sfn ]] && exit 1
exec "$REAL_LN" "$@"
SHIM
  chmod +x "$lnbin/ln"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$lnbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    REAL_LN="$real_ln" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        a failed latest link update exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"could not update"* ]] || {
    printf '        the failed latest link update was not reported:\n%s\n' "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  h="$(dirname "$s")"
  [[ -f "$s/.shippi-complete" ]] || {
    printf '        the completed snapshot was invalidated by the publication failure\n'
    return 1
  }
  [[ ! -e $h/latest && ! -L $h/latest ]] || {
    printf '        the failed link operation still created latest\n'
    return 1
  }
}

test_incomplete_snapshot_is_not_a_link_dest_source() {
  local d="$ROOT/linkdest" out rc s1 s2 i1 i2
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)" || {
    printf '        first backup failed:\n%s\n' "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"
  i1="$(stat -c %i "$s1/home/work/project/file.txt")"

  # Simulate an interrupted run: the snapshot exists but never completed.
  rm -f -- "$s1/.shippi-complete"

  sleep 1
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)" || {
    printf '        second backup failed:\n%s\n' "$out"
    return 1
  }
  s2="$(snapshot_of "$d")"
  i2="$(stat -c %i "$s2/home/work/project/file.txt")"

  [[ $i1 != "$i2" ]] || {
    printf '        an incomplete snapshot was reused as a home link-dest source\n'
    return 1
  }
}

test_system_probe_failure_is_reported() {
  local sbin="$ROOT/sysfail" d="$ROOT/sysfaildest" out rc s
  mkdir -p "$sbin"
  cat >"$sbin/df" <<'SHIM'
#!/usr/bin/env bash
# Only `df -h` (the system component's probe) fails; the free-space check
# calls `df -B1 --output=avail` and must keep working.
for a in "$@"; do
  [[ $a == -h ]] && exit 1
done
exec /bin/df "$@"
SHIM
  chmod +x "$sbin/df"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$sbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        a failed system probe exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  system: FAILED: probes failed: df$' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report the system probe failure\n'
    return 1
  }
  [[ ! -f "$s/.shippi-complete" ]] || {
    printf '        a failed run wrote the completion marker\n'
    return 1
  }
}

test_os_release_copy_failure_marks_system_failed() {
  # `cp /etc/os-release` failing must fail the system component just like any
  # other required probe: the empty fallback file stays so the manifest still
  # lists the probe, but `failed`/`failed_items` are recorded and the run must
  # not complete or repoint latest.
  local cbin="$ROOT/cpfail" d="$ROOT/cpfaildest" out rc s h
  mkdir -p "$cbin"
  cat >"$cbin/cp" <<'SHIM'
#!/usr/bin/env bash
# Only the os-release copy fails; the fstab copy and everything else keep working.
[[ ${1:-} == /etc/os-release ]] && exit 1
exec /bin/cp "$@"
SHIM
  chmod +x "$cbin/cp"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$cbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        a failed os-release copy exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  system: FAILED: probes failed: os-release$' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report the os-release probe failure\n'
    return 1
  }
  [[ ! -f "$s/.shippi-complete" ]] || {
    printf '        a failed run wrote the completion marker\n'
    return 1
  }
  h="$(dirname "$s")"
  [[ ! -e "$h/latest" ]] || {
    printf '        a failed run repointed latest\n'
    return 1
  }
}

test_verify_accepts_a_relative_path() {
  local s out rc
  s="$(newest_snapshot)" || return 1
  out="$( cd "$(dirname "$s")" &&
    env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP HOME="$TEST_HOME" \
      TMPDIR="$ROOT/tmp" bash "$SCRIPT" --verify "./$(basename "$s")" 2>&1 )"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --verify ./<snapshot> exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"bundle OK"* ]] || {
    printf '        relative --verify did not confirm the bundles\n'
    return 1
  }
}

test_sourcing_helpers_is_safe() {
  # bin/AGENTS.md: test files source the script under test. Sourcing must not
  # start a backup, hijack the EXIT trap, or exit.
  (
    trap - EXIT
    set +eu
    set +o pipefail
    # shellcheck disable=SC1090
    source "$SCRIPT" || exit 1
    set +eu
    set +o pipefail
    [[ "$(human_bytes 1536)" == "1.5 KiB" ]] || exit 1
    [[ "$(human_bytes 512)" == "512 B" ]] || exit 1
    [[ "$(nearest_existing /usr/bin/env)" == "/usr/bin/env" ]] || exit 1
    [[ "$(nearest_existing /nonexistent-$$/aa/bb)" == "/" ]] || exit 1
    declare -F main >/dev/null || exit 1
    # Sourcing must not install the backup run's EXIT trap in the caller.
    [[ -z "$(trap -p EXIT)" ]] || exit 1
    exit 0
  )
}

test_archive_check_survives_a_long_listing() {
  # The archive's config entry comes first, so a check that pipes the listing
  # into `grep -q` closes the pipe while tar is still writing. With enough
  # entries to overflow the pipe buffer, `pipefail` then reports 141 and a
  # perfectly good archive would be thrown away.
  local pbin="$ROOT/pipebin" d="$ROOT/pipedest" out rc s
  mkdir -p "$pbin"
  cat >"$pbin/docker" <<'SHIM'
#!/usr/bin/env bash
set -u
ID=5555555555555555555555555555555555555555555555555555555555555555
case "${1:-}" in
  info) printf 'Server Version: fake\n'; exit 0 ;;
  image)
    if [[ ${2:-} == ls ]]; then
      printf 'sha256:%s\tfakeimage:latest\n' "$ID"
      exit 0
    fi
    ;;
  save)
    tmp="$(mktemp -d)"
    printf '{"architecture":"amd64"}\n' >"$tmp/$ID.json"
    printf '[{"Config":"%s.json","RepoTags":["fakeimage:latest"],"Layers":[]}]' "$ID" >"$tmp/manifest.json"
    mkdir -p "$tmp/filler"
    for (( i = 1; i <= 1500; i++ )); do
      : >"$tmp/filler/entry-$i-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    done
    tar -cf - -C "$tmp" "./$ID.json" ./manifest.json ./filler 2>/dev/null
    rm -rf "$tmp"
    exit 0
    ;;
esac
exit 0
SHIM
  chmod +x "$pbin/docker"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$pbin:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  grep -q '^  docker: ok$' "$(snapshot_of "$d")/MANIFEST.txt" || {
    printf '        a valid archive was rejected\n'
    return 1
  }
  [[ -n "$(find "$(snapshot_of "$d")/docker/images" -name '*.tar.gz' -print -quit)" ]] || {
    printf '        no archive was kept\n'
    return 1
  }
}

test_prune_overflow_is_rejected() {
  # Bash arithmetic is signed 64-bit, so a --prune value past 9223372036854775807
  # wraps instead of erroring (2^64+1 comes back as 1) and would prune the wrong
  # snapshots. Both a 20-digit value and a 19-digit value past the signed maximum
  # must be refused before anything is written, while the exact maximum stays
  # representable and is accepted.
  local d="$ROOT/overflowdest" out rc
  out="$(run_backup --dest "$d" --allow-unmounted --yes --prune 18446744073709551617 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        --prune 2^64+1 exited %s, expected 2:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"too large"* ]] || {
    printf '        the refusal did not name the oversized value:\n%s\n' "$out"
    return 1
  }
  [[ ! -e $d ]] || {
    printf '        an oversized --prune wrote the destination\n'
    return 1
  }

  out="$(run_backup --dest "$d" --allow-unmounted --yes --prune 9223372036854775808 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        --prune 2^63 exited %s, expected 2:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ ! -e $d ]] || {
    printf '        --prune 2^63 wrote the destination\n'
    return 1
  }

  out="$(run_backup --dest "$d" --allow-unmounted --yes --dry-run --prune 9223372036854775807 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --prune 2^63-1 exited %s, expected 0:\n%s\n' "$rc" "$out"
    return 1
  }
}

# ---------------------------------------------------------------------------

test_snapshot_directory_is_private() {
  local d="$ROOT/modest" out rc s mode
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  [[ -n $s ]] || {
    printf '        no snapshot directory was created\n'
    return 1
  }
  mode="$(stat -c %a "$s")"
  [[ $mode == 700 ]] || {
    printf '        snapshot directory mode is %s, expected 700\n' "$mode"
    return 1
  }
}

test_scratch_directory_is_created_and_removed() {
  # WORK_TMP must be a directory the run itself creates with mktemp, never a
  # predictable path a crashed earlier run left behind that the EXIT trap would
  # then adopt and rm -rf. A completed run leaves no scratch directory under the
  # backup root, and a pre-existing directory there survives untouched.
  local d="$ROOT/scratchdest"
  local sentinel="$d/shippi-backup/.tmp.sentinel"
  local out rc leftovers
  mkdir -p "$sentinel"
  printf 'keep me\n' >"$sentinel/keep.txt"

  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ -n "$(snapshot_of "$d")" ]] || {
    printf '        no snapshot was produced\n'
    return 1
  }
  [[ -f "$sentinel/keep.txt" ]] || {
    printf '        a pre-existing directory under the backup root was removed\n'
    return 1
  }
  leftovers="$(find "$d/shippi-backup" -mindepth 1 -maxdepth 1 -name '.tmp.*' -type d ! -name '.tmp.sentinel' -print 2>/dev/null)"
  [[ -z $leftovers ]] || {
    printf '        a scratch directory was left behind: %s\n' "$leftovers"
    return 1
  }
}

test_target_marker_does_not_follow_symlink() {
  # A shared destination may already hold a `.shippi-backup-target` symlink
  # planted by another local user. Writing the marker with a plain `>` redirect
  # would follow that symlink and truncate whatever it points at. The marker
  # must be published by rename so the symlink entry is replaced, not
  # dereferenced: the victim keeps its bytes and the marker is a regular file.
  local d="$ROOT/markerdest" victim="$ROOT/marker-victim" out rc marker
  mkdir -p "$d/shippi-backup"
  printf 'precious\n' >"$victim"
  ln -s "$victim" "$d/shippi-backup/.shippi-backup-target"

  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }

  [[ $(cat "$victim") == "precious" ]] || {
    printf '        the victim file was clobbered: %s\n' "$(cat "$victim")"
    return 1
  }

  marker="$d/shippi-backup/.shippi-backup-target"
  [[ -f $marker && ! -L $marker ]] || {
    printf '        the marker is not a regular file\n'
    return 1
  }
  grep -q '^hostname: ' "$marker" || {
    printf '        the marker does not record the hostname\n'
    return 1
  }
}

test_digest_only_image_ref_is_skipped() {
  local d="$ROOT/digestdest" out rc s archive
  printf 'fakeimage:latest\n' >"$FAKE_BIN/tags"
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup with a digest-only image ref exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  docker: ok$' "$s/MANIFEST.txt" || {
    printf '        docker component did not complete\n'
    return 1
  }
  archive="$(find "$s/docker/images" -name '*.tar.gz' | head -n 1)"
  [[ -n $archive && -s $archive ]] || {
    printf '        no image archive was kept\n'
    return 1
  }
  gzip -dc "$archive" 2>/dev/null | tar -xO ./manifest.json 2>/dev/null |
    grep -q '"RepoTags":\["fakeimage:latest"\]' || {
    printf '        the archived tag set contains something other than the real tag\n'
    return 1
  }
  [[ "$(tail -n 1 "$FAKE_BIN/save.log")" == 'save fakeimage:latest' ]] || {
    printf '        docker save did not receive exactly the real tag: %s\n' \
      "$(tail -n 1 "$FAKE_BIN/save.log")"
    return 1
  }
  if grep -q '<none>' "$FAKE_BIN/save.log"; then
    printf '        docker save was called with a <none> ref\n'
    return 1
  fi
}

test_inherited_git_dir_does_not_redirect_bundles() {
  local d="$ROOT/gitdirdest" decoy="$ROOT/decoy-repo" out rc s head
  mkdir -p "$decoy"
  test_git -C "$decoy" init -q
  test_git -C "$decoy" config user.email decoy@example.com
  test_git -C "$decoy" config user.name Decoy
  printf 'decoy\n' >"$decoy/README.md"
  test_git -C "$decoy" add README.md
  test_git -C "$decoy" commit -qm 'decoy commit'
  head="$(test_git -C "$TEST_HOME/work/repo" log -1 --format='%H %s')"

  # Deliberately set GIT_DIR to the decoy: before the script clears it, `git -C`
  # would ignore the fixture repo and bundle the decoy instead.
  out="$(env -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE \
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_PREFIX \
    -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    GIT_DIR="$decoy/.git" bash "$SCRIPT" --dest "$d" --allow-unmounted --yes \
    </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup with GIT_DIR set exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -qF "  head: $head" "$s/repos/repos.txt" || {
    printf '        repos.txt does not record the real fixture HEAD:\n%s\n' \
      "$(cat "$s/repos/repos.txt")"
    return 1
  }
  [[ -s "$s/repos/bundles/work/repo.bundle" ]] || {
    printf '        the real fixture bundle is missing\n'
    return 1
  }
}

test_yes_without_dest_does_not_prompt() {
  local out rc
  if ! command -v script >/dev/null 2>&1; then
    printf '        skip: script(1) is not available for a pseudo-tty\n'
    return 0
  fi
  # --yes promises "never prompt"; a missing destination must not open gum just
  # because stdin is a TTY. script(1) gives the child a pseudo-tty. Each argv
  # word is quoted for the shell script(1) re-parses, so a checkout path or
  # TMPDIR containing an apostrophe cannot break the command line.
  local -a cmd=(
    env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_PREFIX
    -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP
    HOME="$TEST_HOME" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp"
    bash "$SCRIPT" --yes
  )
  out="$(script -qec "$(printf '%q ' "${cmd[@]}")" /dev/null 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        --yes without --dest on a tty exited %s, expected 2:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"--dest is required with --yes"* ]] || {
    printf '        --yes without --dest did not explain the required flag:\n%s\n' "$out"
    return 1
  }
  [[ $out != *"Choose a backup drive"* && $out != *"gum"* ]] || {
    printf '        --yes without --dest tried to prompt:\n%s\n' "$out"
    return 1
  }
}

# ---------------------------------------------------------------------------

test_full_repo_bundle_restores_and_is_ok() {
  # The positive half of the shallow-bundle regression: a full (non-shallow)
  # repo's bundle must survive the standalone restore check — cloning it in a
  # throwaway repo must resolve every ref — and record repos as ok.
  local hh="$ROOT/fullhome" d="$ROOT/fulldest" out rc s bundle
  mkdir -p "$hh/work/repo"
  test_git -C "$hh/work/repo" init -q
  test_git -C "$hh/work/repo" config user.email test@example.com
  test_git -C "$hh/work/repo" config user.name Test
  printf 'one\n' >"$hh/work/repo/README.md"
  test_git -C "$hh/work/repo" add README.md
  test_git -C "$hh/work/repo" commit -qm 'initial'
  printf 'two\n' >"$hh/work/repo/README.md"
  test_git -C "$hh/work/repo" add README.md
  test_git -C "$hh/work/repo" commit -qm 'second'

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        full-repo backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  repos: ok$' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report repos as ok\n'
    return 1
  }
  bundle="$s/repos/bundles/work/repo.bundle"
  [[ -s $bundle ]] || {
    printf '        full repo bundle missing or empty\n'
    return 1
  }
}

test_empty_repo_is_skipped_without_failing() {
  # An unborn HEAD has no history for git bundle --all. That is a valid empty
  # repository, so record the skip and still publish a completed snapshot.
  local hh="$ROOT/emptyhome" d="$ROOT/emptydest" out rc s
  mkdir -p "$hh/work/empty"
  test_git -C "$hh/work/empty" init -q

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        empty-repo backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  [[ -f "$s/.shippi-complete" ]] || {
    printf '        an empty repository prevented snapshot completion\n'
    return 1
  }
  grep -q '^  repos: ok$' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report repos as ok\n'
    return 1
  }
  grep -q 'bundle: skipped (no commits)' "$s/repos/repos.txt" || {
    printf '        repos.txt does not record the empty repository as skipped\n'
    return 1
  }
  [[ ! -e "$s/repos/bundles/work/empty.bundle" ]] || {
    printf '        an empty repository produced a bundle\n'
    return 1
  }
}

test_shallow_repo_bundle_is_flagged_failed() {
  # A bundle made from a shallow clone passes `git bundle verify` (it reports "a
  # complete history") yet cannot be cloned in a fresh repo: the shallow
  # boundary's parents are missing. The repos component must detect the shallow
  # source, record FAILED instead of ok, and leave no bundle behind.
  local hh="$ROOT/shallowhome" d="$ROOT/shallowdest" origin="$ROOT/shallow-origin"
  local out rc s
  mkdir -p "$hh" "$origin"
  test_git -C "$origin" init -q
  test_git -C "$origin" config user.email test@example.com
  test_git -C "$origin" config user.name Test
  printf 'one\n' >"$origin/README.md"
  test_git -C "$origin" add README.md
  test_git -C "$origin" commit -qm 'initial'
  printf 'two\n' >"$origin/README.md"
  test_git -C "$origin" add README.md
  test_git -C "$origin" commit -qm 'second'
  test_git clone -q --depth 1 "file://$origin" "$hh/work/shallow" || {
    printf '        could not create the shallow fixture clone\n'
    return 1
  }

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        shallow-repo backup exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  repos: FAILED: ' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report repos as failed:\n%s\n' "$(grep '^  repos:' "$s/MANIFEST.txt")"
    return 1
  }
  [[ ! -e "$s/repos/bundles/work/shallow.bundle" ]] || {
    printf '        a shallow repo produced a bundle that was kept\n'
    return 1
  }
  grep -q 'shallow' "$s/repos/repos.txt" || {
    printf '        repos.txt does not name the shallow source:\n%s\n' "$(cat "$s/repos/repos.txt")"
    return 1
  }
}

# ---------------------------------------------------------------------------

test_prune_leading_zeros() {
  local d="$ROOT/zerodest" out rc
  out="$(run_backup --dest "$d" --allow-unmounted --yes --dry-run --prune 00000000000000000001 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --prune with leading zeros exited %s, expected 0:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"prune       : 1 ("* ]] || {
    printf '        leading zeros were not parsed as the value 1:\n%s\n' "$out"
    return 1
  }
  out="$(run_backup --dest "$d" --allow-unmounted --yes --dry-run --prune 00000000000000000000 2>&1)"; rc=$?
  [[ $rc -eq 0 && $out == *"prune       : 0 ("* ]] || {
    printf '        an all-zero --prune exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  out="$(env -u SHIPPI_BACKUP_DEST -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR \
    -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES \
    -u GIT_PREFIX HOME="$TEST_HOME" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    SHIPPI_BACKUP_KEEP=00000000000000000001 \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --dry-run </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 && $out == *"prune       : 1 ("* ]] || {
    printf '        SHIPPI_BACKUP_KEEP with leading zeros exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ ! -e $d ]] || {
    printf '        a dry run wrote the destination\n'
    return 1
  }
}

test_symlink_to_newline_destination_is_refused() {
  local real="$ROOT/link-nl-real"$'\n' stripped="$ROOT/link-nl-real"
  local alias="$ROOT/link-nl-alias" out rc
  mkdir -p "$real"
  ln -s -- "$real" "$alias"

  out="$(run_backup --dest "$alias" --allow-unmounted --yes --dry-run 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        a symlink resolving to a newline path exited %s, expected 2:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"newline"* ]] || {
    printf '        the refusal did not mention the newline:\n%s\n' "$out"
    return 1
  }
  [[ ! -e $stripped ]] || {
    printf '        the validation used the newline-stripped destination instead\n'
    return 1
  }
}

test_candidate_mount_with_tab_is_skipped() {
  local mounts="$ROOT/fake-mounts" out
  cat >"$mounts" <<'EOF'
dev /mnt/good ext4 rw 0 0
dev /mnt/tab\011name ext4 rw 0 0
EOF
  out="$(
    trap - EXIT
    set +eu
    set +o pipefail
    # shellcheck disable=SC1090
    source "$SCRIPT" || exit 1
    set +eu
    set +o pipefail
    free_bytes() { printf '1073741824\n'; }
    list_candidates "$mounts" 2>/dev/null
  )"
  if [[ $out != $'/mnt/good\text4\t1073741824' ]]; then
    printf '        a mount with a tab was offered or the good mount was lost: %q\n' "$out"
    return 1
  fi
}

test_changed_content_same_size_and_mtime_not_hardlinked() {
  local hh="$ROOT/checksumhome" d="$ROOT/checksumdest" out rc s1 s2
  mkdir -p "$hh/work"
  printf 'aaaa\n' >"$hh/work/file.txt"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"

  local mtime_ref="$ROOT/checksum-mtime-ref" size1 mtime1
  touch -r "$hh/work/file.txt" "$mtime_ref"
  size1="$(stat -c %s "$hh/work/file.txt")"
  mtime1="$(stat -c %y "$hh/work/file.txt")"
  printf 'bbbb\n' >"$hh/work/file.txt"
  touch -r "$mtime_ref" "$hh/work/file.txt"
  [[ $(stat -c %s "$hh/work/file.txt") == "$size1" &&
     $(stat -c %y "$hh/work/file.txt") == "$mtime1" ]] || {
    printf '        fixture did not preserve size and mtime\n'
    return 1
  }

  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        second backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s2="$(snapshot_of "$d")"
  [[ $(cat "$s2/home/work/file.txt") == "bbbb" ]] || {
    printf '        stale content was reused for a same-size same-mtime change\n'
    return 1
  }
  [[ $(stat -c %i "$s1/home/work/file.txt") != "$(stat -c %i "$s2/home/work/file.txt")" ]] || {
    printf '        changed file was hardlinked from the previous snapshot\n'
    return 1
  }
}

test_volume_identity_uses_saved_metadata() {
  local hh="$ROOT/volidentityhome" d="$ROOT/volidentitydest"
  local vbin="$ROOT/volidentitybin" out rc s
  mkdir -p "$hh/work" "$vbin"
  printf 'data\n' >"$hh/work/file.txt"
  cat >"$vbin/docker" <<'SHIM'
#!/usr/bin/env bash
set -u
here="$(dirname "$0")"
us=$'\x1f'
case "${1:-}" in
  info) printf 'Server Version: fake\n'; exit 0 ;;
  image) exit 0 ;;
  volume)
    if [[ ${2:-} == ls && " $* " == *" -q "* ]]; then
      printf 'swapvol\n'
      exit 0
    fi
    if [[ ${2:-} == inspect ]]; then
      count=0
      [[ -f $here/inspect-count ]] && count="$(cat "$here/inspect-count")"
      count=$((count + 1))
      printf '%s\n' "$count" >"$here/inspect-count"
      if (( count == 1 )); then
        created='2026-12-17T00:00:00Z'
      else
        created='2026-12-17T01:00:00Z'
      fi
      fmt=""
      for a in "${@:3}"; do
        if [[ $a == *'{{'* ]]; then
          fmt="$a"
        fi
      done
      if [[ $fmt == *'{{.Name}}'* ]]; then
        printf 'swapvol%s%s%s{"Name":"swapvol","CreatedAt":"%s","Driver":"local"}\n' \
          "$us" "$created" "$us" "$created"
      elif [[ $fmt == *'{{.CreatedAt}}'* ]]; then
        printf '%s\n' "$created"
      else
        printf '[{"Name":"swapvol","CreatedAt":"%s","Driver":"local"}]\n' "$created"
      fi
      exit 0
    fi
    printf 'DRIVER    VOLUME NAME\n'
    exit 0
    ;;
  run)
    tmp="$(mktemp -d)"
    printf 'volume payload\n' >"$tmp/payload.txt"
    tar -cz -C "$tmp" . 2>/dev/null
    rm -rf -- "$tmp"
    exit 0
    ;;
  ps|system|network|save) exit 0 ;;
esac
exit 0
SHIM
  chmod +x "$vbin/docker"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$vbin:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --with-volumes \
    </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --with-volumes exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '2026-12-17T00:00:00Z' "$s/docker/volumes.json" || {
    printf '        volumes.json did not come from the saved metadata inspect\n'
    return 1
  }
  [[ ! -e "$s/docker/volumes/swapvol.tar.gz" ]] || {
    printf '        a replacement volume was archived as if it matched the metadata\n'
    return 1
  }
  grep -q 'swapvol: export failed (volume identity changed)' "$s/MANIFEST.txt" || {
    printf '        the replacement volume did not produce an identity warning\n'
    return 1
  }
}

test_bare_repository_is_discovered() {
  local hh="$ROOT/barehome" d="$ROOT/baredest" out rc s
  mkdir -p "$hh/work" "$hh/.cache"
  test_git clone -q --bare "$TEST_HOME/work/repo" "$hh/project.git" || return 1
  test_git clone -q --bare "$TEST_HOME/work/repo" "$hh/work/plainbare" || return 1
  test_git clone -q --bare "$TEST_HOME/work/repo" "$hh/.cache/cached.git" || return 1

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        bare-repo backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  [[ -s "$s/repos/bundles/project.git.bundle" ]] || {
    printf '        bare repository at $HOME/project.git was not bundled\n'
    return 1
  }
  [[ -s "$s/repos/bundles/work/plainbare.bundle" ]] || {
    printf '        bare repository without a .git suffix was not bundled\n'
    return 1
  }
  [[ ! -e "$s/repos/.cache" && ! -e "$s/repos/bundles/cached.git.bundle" ]] || {
    printf '        a bare repository inside a cache directory was bundled\n'
    return 1
  }
  grep -q '^path: project.git$' "$s/repos/repos.txt" || {
    printf '        repos.txt does not list project.git\n'
    return 1
  }
  test_git -C "$hh/project.git" bundle verify "$s/repos/bundles/project.git.bundle" \
    >/dev/null 2>&1 || {
    printf '        bare repository bundle does not verify\n'
    return 1
  }
  grep -q '^  repos: ok$' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report repos as ok\n'
    return 1
  }
}

test_bundle_create_blocks_lazy_fetch() {
  local hh="$ROOT/lazyhome" d="$ROOT/lazydest" gbin="$ROOT/lazygit"
  local glog="$ROOT/lazygit.log" real_git out rc
  mkdir -p "$hh/work/repo" "$gbin"
  test_git -C "$hh/work/repo" init -q
  test_git -C "$hh/work/repo" config user.email test@example.com
  test_git -C "$hh/work/repo" config user.name Test
  printf 'data\n' >"$hh/work/repo/file.txt"
  test_git -C "$hh/work/repo" add file.txt
  test_git -C "$hh/work/repo" commit -qm 'initial'

  real_git="$(command -v git)" || return 1
  cat >"$gbin/git" <<'SHIM'
#!/usr/bin/env bash
if [[ " $* " == *" bundle create "* ]]; then
  printf '%s\n' "${GIT_NO_LAZY_FETCH:-unset}" >>"$BUNDLE_ENV_LOG"
fi
exec "$REAL_GIT" "$@"
SHIM
  chmod +x "$gbin/git"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP -u GIT_NO_LAZY_FETCH \
    HOME="$hh" PATH="$gbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    REAL_GIT="$real_git" BUNDLE_ENV_LOG="$glog" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup with bundle-create wrapper exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ -s $glog ]] || {
    printf '        bundle create did not run\n'
    return 1
  }
  [[ $(sort -u "$glog") == "1" ]] || {
    printf '        bundle create ran without GIT_NO_LAZY_FETCH=1:\n%s\n' "$(cat "$glog")"
    return 1
  }
}

test_missing_objects_are_reported_as_failure() {
  local hh="$ROOT/missinghome" d="$ROOT/missingdest" gbin="$ROOT/missinggit"
  local real_git out rc s
  mkdir -p "$hh/work/partial" "$gbin"
  test_git -C "$hh/work/partial" init -q
  test_git -C "$hh/work/partial" config user.email test@example.com
  test_git -C "$hh/work/partial" config user.name Test
  printf 'data\n' >"$hh/work/partial/file.txt"
  test_git -C "$hh/work/partial" add file.txt
  test_git -C "$hh/work/partial" commit -qm 'initial'

  real_git="$(command -v git)" || return 1
  cat >"$gbin/git" <<'SHIM'
#!/usr/bin/env bash
if [[ " $* " == *"/work/partial"* ]]; then
  if [[ " $* " == *" bundle create "* ]]; then
    printf 'fatal: missing required object\n' >&2
    exit 1
  fi
  if [[ " $* " == *" rev-list "* && " $* " == *" --missing=print "* ]]; then
    printf '?deadbeef\n'
    exit 0
  fi
fi
exec "$REAL_GIT" "$@"
SHIM
  chmod +x "$gbin/git"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$gbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    REAL_GIT="$real_git" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        missing-object repository exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  repos: FAILED: ' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report repos as failed\n'
    return 1
  }
  grep -q 'FAILED missing objects' "$s/repos/repos.txt" || {
    printf '        repos.txt does not name the missing objects:\n%s\n' "$(cat "$s/repos/repos.txt")"
    return 1
  }
  [[ ! -e "$s/repos/bundles/work/partial.bundle" ]] || {
    printf '        a bundle was kept for a repository with missing objects\n'
    return 1
  }
}

test_verify_strict_rejects_malformed_checksums() {
  local snap="$ROOT/strict-snap" out rc hash
  mkdir -p "$snap/system"
  printf 'data\n' >"$snap/system/host.txt"
  hash="$(sha256sum "$snap/system/host.txt" | awk '{print $1}')"
  {
    printf '%s  system/host.txt\n' "$hash"
    printf 'this-is-not-a-valid-checksum-line\n'
  } >"$snap/CHECKSUMS.sha256"

  out="$(run_backup --verify "$snap" 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        --verify with a malformed checksum line exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out != *"0 failed"* ]] || {
    printf '        --verify reported success despite the malformed line:\n%s\n' "$out"
    return 1
  }
}

test_verify_fails_when_bundle_enumeration_fails() {
  local snap="$ROOT/verifyenum" fbin="$ROOT/verifyenumfind"
  local snap2="$ROOT/verifynorepos" real_find out rc hash
  mkdir -p "$snap/system" "$snap/repos"
  printf 'data\n' >"$snap/system/host.txt"
  hash="$(sha256sum "$snap/system/host.txt" | awk '{print $1}')"
  printf '%s  system/host.txt\n' "$hash" >"$snap/CHECKSUMS.sha256"

  real_find="$(command -v find)" || return 1
  mkdir -p "$fbin"
  cat >"$fbin/find" <<'SHIM'
#!/usr/bin/env bash
set -u
for a in "$@"; do
  if [[ $a == "$FAIL_REPOS" ]]; then
    printf 'injected repos enumeration failure\n' >&2
    exit 1
  fi
done
exec "$REAL_FIND" "$@"
SHIM
  chmod +x "$fbin/find"

  out="$(env PATH="$fbin:$PATH" REAL_FIND="$real_find" FAIL_REPOS="$snap/repos" \
    bash "$SCRIPT" --verify "$snap" 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        --verify with failed bundle enumeration exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"FAILED to enumerate bundles"* ]] || {
    printf '        the bundle enumeration failure was not reported:\n%s\n' "$out"
    return 1
  }
  [[ $out != *"no bundles to verify"* ]] || {
    printf '        an enumeration failure looked like an empty walk:\n%s\n' "$out"
    return 1
  }

  mkdir -p "$snap2/system"
  printf 'data\n' >"$snap2/system/host.txt"
  hash="$(sha256sum "$snap2/system/host.txt" | awk '{print $1}')"
  printf '%s  system/host.txt\n' "$hash" >"$snap2/CHECKSUMS.sha256"
  out="$(run_backup --verify "$snap2" 2>&1)"; rc=$?
  [[ $rc -eq 0 && $out == *"no bundles to verify"* ]] || {
    printf '        an absent repos/ directory no longer verifies as no bundles:\n%s\n' "$out"
    return 1
  }
  mkdir -p "$snap2/repos"
  out="$(run_backup --verify "$snap2" 2>&1)"; rc=$?
  [[ $rc -eq 0 && $out == *"no bundles to verify"* ]] || {
    printf '        an empty repos/ directory no longer verifies as no bundles:\n%s\n' "$out"
    return 1
  }
}

test_prune_enumeration_failure_exits_1() {
  local d="$ROOT/pruneenumdest" fbin="$ROOT/pruneenumfind" real_find
  local out rc s1 s2 h count
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"
  h="$(dirname "$s1")"

  real_find="$(command -v find)" || return 1
  mkdir -p "$fbin"
  cat >"$fbin/find" <<'SHIM'
#!/usr/bin/env bash
set -u
target=0
for a in "$@"; do
  case "$a" in
    "$PRUNE_ROOT"/*)
      rest="${a#"$PRUNE_ROOT"/}"
      if [[ $rest != */* ]]; then
        target=1
      fi
      ;;
  esac
done
if (( target )); then
  n=0
  [[ -f $PRUNE_COUNT ]] && n="$(cat "$PRUNE_COUNT")"
  n=$((n + 1))
  printf '%s\n' "$n" >"$PRUNE_COUNT"
  if (( n >= 2 )); then
    printf 'injected snapshot enumeration failure\n' >&2
    exit 1
  fi
fi
exec "$REAL_FIND" "$@"
SHIM
  chmod +x "$fbin/find"

  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$fbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    PRUNE_ROOT="$d/shippi-backup" PRUNE_COUNT="$ROOT/pruneenum.count" \
    REAL_FIND="$real_find" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --prune 1 \
    </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        a prune enumeration failure exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"could not enumerate snapshots"* ]] || {
    printf '        the prune enumeration failure was not reported:\n%s\n' "$out"
    return 1
  }
  s2="$(snapshot_of "$d")"
  [[ $s2 != "$s1" && -f "$s1/.shippi-snapshot" ]] || {
    printf '        old snapshots were removed despite the enumeration failure\n'
    return 1
  }
  [[ -f "$s2/.shippi-complete" ]] || {
    printf '        the new snapshot was not completed\n'
    return 1
  }
  [[ "$(readlink "$h/latest")" == "${s2##*/}" ]] || {
    printf '        latest did not stay published at the new snapshot\n'
    return 1
  }
  count="$(snapshot_dirs "$h" | wc -l | tr -d ' ')"
  [[ $count -eq 2 ]] || {
    printf '        expected 2 snapshots after the enumeration failure, found %s\n' "$count"
    return 1
  }
}

test_prune_deletion_failure_retires_snapshot() {
  local hh="$ROOT/pruneretirehome" d="$ROOT/pruneretiredest"
  local rmbin="$ROOT/pruneretire-rm" flag="$ROOT/pruneretire.flag"
  local real_rm out rc s1 s2 s3 h retired
  mkdir -p "$hh/work"
  printf 'data\n' >"$hh/work/file.txt"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"
  h="$(dirname "$s1")"

  real_rm="$(command -v rm)" || return 1
  mkdir -p "$rmbin"
  cat >"$rmbin/rm" <<'SHIM'
#!/usr/bin/env bash
set -u
for a in "$@"; do
  case "$a" in
    "$PRUNE_HOST"/.shippi-retiring/*)
      if [[ ! -f $RM_FLAG ]]; then
        : >"$RM_FLAG"
        "$REAL_RM" -f -- "$a/home/work/file.txt" 2>/dev/null || true
        printf 'injected rm failure\n' >&2
        exit 1
      fi
      ;;
  esac
done
exec "$REAL_RM" "$@"
SHIM
  chmod +x "$rmbin/rm"

  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$rmbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    PRUNE_HOST="$h" RM_FLAG="$flag" REAL_RM="$real_rm" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --prune 1 \
    </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        a prune deletion failure exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"could not remove retired snapshot"* ]] || {
    printf '        the deletion failure was not reported:\n%s\n' "$out"
    return 1
  }
  s2="$(snapshot_of "$d")"
  [[ $s2 != "$s1" && ! -e "$s1" ]] || {
    printf '        the old snapshot was not moved out of the eligible namespace\n'
    return 1
  }
  [[ -f "$s2/.shippi-complete" && "$(readlink "$h/latest")" == "${s2##*/}" ]] || {
    printf '        the new snapshot or latest was not left intact\n'
    return 1
  }
  retired="$(find "$h/.shippi-retiring" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n 1)"
  [[ -n $retired && -f "$retired/.shippi-snapshot" ]] || {
    printf '        the interrupted retirement was not distinguishable\n'
    return 1
  }
  [[ "$(stat -c %a "$h/.shippi-retiring")" == 700 ]] || {
    printf '        the retirement directory is not mode 0700\n'
    return 1
  }
  [[ ! -e "$retired/home/work/file.txt" ]] || {
    printf '        the simulated partial deletion did not run\n'
    return 1
  }

  # A retired directory whose name still ends in a timestamp must neither
  # count as a completed snapshot nor survive the next pruning run.
  local fake="$h/.shippi-retiring/fake-2099-01-01T00-00-00"
  mkdir -p "$fake"
  : >"$fake/.shippi-snapshot"
  : >"$fake/.shippi-complete"
  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$rmbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    PRUNE_HOST="$h" RM_FLAG="$flag" REAL_RM="$real_rm" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --prune 2 \
    </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        the retry prune exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s3="$(snapshot_of "$d")"
  [[ $s3 != "$s2" && -f "$s3/.shippi-complete" ]] || {
    printf '        the retry did not produce a completed snapshot\n'
    return 1
  }
  [[ -f "$s2/.shippi-complete" ]] || {
    printf '        an interrupted retirement displaced an intact snapshot\n'
    return 1
  }
  [[ -z "$(find "$h/.shippi-retiring" -mindepth 1 -maxdepth 1 -type d -print -quit 2>/dev/null)" ]] || {
    printf '        retired directories were left behind after the retry\n'
    return 1
  }
}

# ---------------------------------------------------------------------------

test_candidate_mount_with_trailing_newline_is_skipped() {
  local mounts="$ROOT/fake-mounts-newline" out
  cat >"$mounts" <<'EOF'
dev /mnt/good ext4 rw 0 0
dev /mnt/trailing\012 ext4 rw 0 0
EOF
  out="$(
    trap - EXIT
    set +eu
    set +o pipefail
    # shellcheck disable=SC1090
    source "$SCRIPT" || exit 1
    set +eu
    set +o pipefail
    free_bytes() { printf '1073741824\n'; }
    list_candidates "$mounts" 2>/dev/null
  )"
  if [[ $out != $'/mnt/good\text4\t1073741824' ]]; then
    printf '        a mount with a trailing newline was offered or the good mount was lost: %q\n' "$out"
    return 1
  fi
}

test_dry_run_read_only_enumeration() {
  local d="$ROOT/dryreadonlydest" out rc h before after
  local notdir="$ROOT/not-a-tmpdir"
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)" || {
    printf '        seed backup failed:\n%s\n' "$out"
    return 1
  }
  h="$(dirname "$(snapshot_of "$d")")"
  before="$(find "$h" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)"
  printf 'not a directory\n' >"$notdir"
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$FAKE_BIN:$PATH" TMPDIR="$notdir" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --dry-run </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        repeat --dry-run with an unwritable TMPDIR exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"Dry run: nothing written."* ]] || {
    printf '        repeat --dry-run did not print its plan:\n%s\n' "$out"
    return 1
  }
  after="$(find "$h" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)"
  [[ $before == "$after" ]] || {
    printf '        repeat --dry-run changed the host directory (%s -> %s)\n' "$before" "$after"
    return 1
  }

  local d2="$ROOT/dryfindfaildest" fbin="$ROOT/dryfindfail" real_find h2 count
  out="$(run_backup --dest "$d2" --allow-unmounted --yes 2>&1)" || {
    printf '        seed backup for find failure failed:\n%s\n' "$out"
    return 1
  }
  h2="$(dirname "$(snapshot_of "$d2")")"
  real_find="$(command -v find)" || return 1
  mkdir -p "$fbin"
  cat >"$fbin/find" <<'SHIM'
#!/usr/bin/env bash
set -u
for a in "$@"; do
  if [[ $a == "$FAIL_HOST" ]]; then
    printf 'injected find failure\n' >&2
    exit 1
  fi
done
exec "$REAL_FIND" "$@"
SHIM
  chmod +x "$fbin/find"
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$fbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    REAL_FIND="$real_find" FAIL_HOST="$h2" \
    bash "$SCRIPT" --dest "$d2" --allow-unmounted --yes --dry-run </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        dry-run with failed find enumeration exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"could not enumerate snapshots"* ]] || {
    printf '        the find enumeration failure was not reported:\n%s\n' "$out"
    return 1
  }
  count="$(snapshot_dirs "$h2" | wc -l | tr -d ' ')"
  [[ $count -eq 1 ]] || {
    printf '        failed dry-run enumeration changed snapshot count (%s)\n' "$count"
    return 1
  }
}

test_unresolvable_docker_context_disables_reuse() {
  local d="$ROOT/contextdest" out rc before after
  rm -f -- "$FAKE_BIN/descriptor" "$FAKE_BIN/context-host" "$FAKE_BIN/context-fail"
  trap 'rm -f -- "$FAKE_BIN/descriptor" "$FAKE_BIN/context-host" "$FAKE_BIN/context-fail"' RETURN
  printf 'fakeimage:latest\n' >"$FAKE_BIN/tags"
  printf '{"mediaType":"application/vnd.oci.image.index.v1+json","digest":"sha256:%s","size":994}\n' \
    '1111111111111111111111111111111111111111111111111111111111111111' >"$FAKE_BIN/descriptor"
  printf 'tcp://127.0.0.1:2375\n' >"$FAKE_BIN/context-host"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP -u DOCKER_HOST \
    HOME="$TEST_HOME" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup with a non-unix context exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  before="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP -u DOCKER_HOST \
    HOME="$TEST_HOME" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        second backup with a non-unix context exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  after="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  [[ $after -gt $before ]] || {
    printf '        a non-unix context reused an archive (saves %s -> %s)\n' "$before" "$after"
    return 1
  }

  rm -f -- "$FAKE_BIN/context-host"
  : >"$FAKE_BIN/context-fail"
  before="$after"
  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP -u DOCKER_HOST \
    HOME="$TEST_HOME" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup with an unresolvable context exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  after="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  [[ $after -gt $before ]] || {
    printf '        an unresolvable context reused an archive (saves %s -> %s)\n' "$before" "$after"
    return 1
  }
}

test_volume_inspect_empty_field_preserved() {
  local vbin="$ROOT/emptyvolbin" d="$ROOT/emptyvoldest" out rc s
  mkdir -p "$vbin"
  cat >"$vbin/docker" <<'SHIM'
#!/usr/bin/env bash
set -u
us=$'\x1f'
case "${1:-}" in
  info) printf 'Server Version: fake\n'; exit 0 ;;
  image) exit 0 ;;
  volume)
    if [[ ${2:-} == ls && " $* " == *" -q "* ]]; then
      printf 'emptyvol\nsecondvol\n'
      exit 0
    fi
    if [[ ${2:-} == inspect ]]; then
      fmt=""
      for a in "$@"; do
        case "$a" in *'{{.Name}}'*) fmt="$a" ;; esac
      done
      if [[ $fmt == *'{{.Name}}'* ]]; then
        printf 'emptyvol%s%s{"Name":"emptyvol","CreatedAt":"","Driver":"local"}\n' "$us" "$us"
        printf 'secondvol%s%s%s{"Name":"secondvol","CreatedAt":"2026-12-17T00:00:00Z","Driver":"local"}\n' \
          "$us" '2026-12-17T00:00:00Z' "$us"
        exit 0
      fi
      printf '[]\n'
      exit 0
    fi
    printf 'DRIVER    VOLUME NAME\n'
    exit 0
    ;;
  ps|system|network|run|save) exit 0 ;;
esac
exit 0
SHIM
  chmod +x "$vbin/docker"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$TEST_HOME" PATH="$vbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        volume backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -qF '{"Name":"emptyvol","CreatedAt":"","Driver":"local"}' "$s/docker/volumes.json" || {
    printf '        an empty volume inspect field shifted the columns:\n%s\n' "$(cat "$s/docker/volumes.json")"
    return 1
  }
  grep -qF '{"Name":"secondvol","CreatedAt":"2026-12-17T00:00:00Z","Driver":"local"}' "$s/docker/volumes.json" || {
    printf '        the following volume inspect row was lost or shifted:\n%s\n' "$(cat "$s/docker/volumes.json")"
    return 1
  }
  grep -q '^  docker: ok$' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report docker as ok\n'
    return 1
  }
}

test_repo_discovery_failure_marks_repos_failed() {
  local hh="$ROOT/repofailhome" d="$ROOT/repofaildest"
  local fbin="$ROOT/repofailfind" real_find out rc s
  mkdir -p "$hh/work" "$fbin"
  printf 'data\n' >"$hh/work/file.txt"
  real_find="$(command -v find)" || return 1
  cat >"$fbin/find" <<'SHIM'
#!/usr/bin/env bash
set -u
for a in "$@"; do
  if [[ $a == "$FAIL_HOME" ]]; then
    printf 'injected repository walk failure\n' >&2
    exit 1
  fi
done
exec "$REAL_FIND" "$@"
SHIM
  chmod +x "$fbin/find"
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$fbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    REAL_FIND="$real_find" FAIL_HOME="$hh" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        repo discovery failure exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"repos: FAILED"* ]] || {
    printf '        repo discovery failure was not reported in output:\n%s\n' "$out"
    return 1
  }
  s="$(snapshot_of "$d")"
  grep -q '^  repos: FAILED: ' "$s/MANIFEST.txt" || {
    printf '        MANIFEST does not report the repository discovery failure\n'
    return 1
  }
  [[ ! -e "$s/.shippi-complete" ]] || {
    printf '        repo discovery failure still completed the snapshot\n'
    return 1
  }
}

test_checksums_hash_in_bounded_batches() {
  local snap="$ROOT/batchsnap" tmp="$ROOT/batchtmp"
  local sbin="$ROOT/batchsha" real_sha out rc i fail_flag="$ROOT/batch.fail"
  mkdir -p "$snap/system" "$tmp" "$sbin"
  printf 'manifest\n' >"$snap/MANIFEST.txt"
  for i in $(seq 1 250); do
    printf 'file %s\n' "$i" >"$snap/system/file-$i.txt"
  done
  real_sha="$(command -v sha256sum)" || return 1
  cat >"$sbin/sha256sum" <<'SHIM'
#!/usr/bin/env bash
set -u
if [[ ${1:-} == -- ]]; then
  shift
fi
if (( $# > 200 )); then
  printf 'sha256sum received %d arguments\n' "$#" >&2
  exit 1
fi
if [[ -n ${FAIL_ON_SECOND:-} && -f $FAIL_ON_SECOND ]]; then
  n=0
  [[ -f $SHA_COUNT ]] && n="$(cat "$SHA_COUNT")"
  n=$((n + 1))
  printf '%s\n' "$n" >"$SHA_COUNT"
  if (( n >= 2 )); then
    exit 1
  fi
fi
exec "$REAL_SHA" -- "$@"
SHIM
  chmod +x "$sbin/sha256sum"

  out="$(
    trap - EXIT
    set +eu
    set +o pipefail
    # shellcheck disable=SC1090
    source "$SCRIPT" || exit 1
    set +eu
    set +o pipefail
    SNAP_DIR="$snap"
    WORK_TMP="$tmp"
    unset FAIL_ON_SECOND
    export PATH="$sbin:$PATH" REAL_SHA="$real_sha"
    write_checksums
  )"; rc=$?
  [[ $rc -eq 0 && -f "$snap/CHECKSUMS.sha256" ]] || {
    printf '        batched checksum run failed (%s):\n%s\n' "$rc" "$out"
    return 1
  }
  ( cd "$snap" && "$real_sha" --strict -c CHECKSUMS.sha256 >/dev/null 2>&1 ) || {
    printf '        batched checksums do not verify\n'
    return 1
  }

  rm -f -- "$snap/CHECKSUMS.sha256" "$ROOT/batchsha.count"
  : >"$fail_flag"
  out="$(
    trap - EXIT
    set +eu
    set +o pipefail
    # shellcheck disable=SC1090
    source "$SCRIPT" || exit 1
    set +eu
    set +o pipefail
    SNAP_DIR="$snap"
    WORK_TMP="$tmp"
    export PATH="$sbin:$PATH" REAL_SHA="$real_sha"
    export FAIL_ON_SECOND="$fail_flag" SHA_COUNT="$ROOT/batchsha.count"
    write_checksums
  )"; rc=$?
  [[ $rc -ne 0 ]] || {
    printf '        a failed checksum batch still succeeded\n'
    return 1
  }
  [[ ! -e "$snap/CHECKSUMS.sha256" ]] || {
    printf '        a failed checksum batch still published CHECKSUMS.sha256\n'
    return 1
  }
}

test_plain_retiring_like_dir_survives_while_retirement_retried() {
  local hh="$ROOT/retiringhome" d="$ROOT/retiringdest"
  local out rc s1 s2 h
  mkdir -p "$hh/work"
  printf 'data\n' >"$hh/work/file.txt"
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"
  h="$(dirname "$s1")"

  mkdir -p "$h/.shippi-retiring-notes"
  printf 'keep me\n' >"$h/.shippi-retiring-notes/notes.txt"
  mkdir -p "$h/.shippi-retiring/interrupted-old"
  chmod 700 "$h/.shippi-retiring"
  : >"$h/.shippi-retiring/.shippi-retiring-owner"
  : >"$h/.shippi-retiring/interrupted-old/.shippi-snapshot"
  printf 'partial\n' >"$h/.shippi-retiring/interrupted-old/partial.txt"

  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --prune 1 </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        pruning run exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s2="$(snapshot_of "$d")"
  [[ $s2 != "$s1" && ! -e "$s1" ]] || {
    printf '        the new run did not produce a distinct snapshot and prune the old one\n'
    return 1
  }
  [[ -f "$h/.shippi-retiring-notes/notes.txt" ]] || {
    printf '        a plain .shippi-retiring-* user directory was deleted\n'
    return 1
  }
  [[ -z "$(find "$h/.shippi-retiring" -mindepth 1 -maxdepth 1 \
    ! -name .shippi-retiring-owner -print -quit 2>/dev/null)" ]] || {
    printf '        an interrupted retirement inside .shippi-retiring/ was not retried\n'
    return 1
  }
}

test_unowned_retiring_dir_is_preserved() {
  # A plain .shippi-retiring without the owner marker was not created by
  # shippi-backup, so pruning must refuse it and delete nothing inside it even
  # when entries carry .shippi-snapshot markers.
  local hh="$ROOT/unownedretirehome" d="$ROOT/unownedretiredest"
  local out rc s1 h
  mkdir -p "$hh/work"
  printf 'data\n' >"$hh/work/file.txt"
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"
  h="$(dirname "$s1")"

  mkdir -p "$h/.shippi-retiring/marked" "$h/.shippi-retiring/plain"
  chmod 700 "$h/.shippi-retiring"
  : >"$h/.shippi-retiring/marked/.shippi-snapshot"
  printf 'keep\n' >"$h/.shippi-retiring/marked/file.txt"
  printf 'keep too\n' >"$h/.shippi-retiring/plain/file.txt"

  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --prune 1 </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 1 ]] || {
    printf '        pruning with an unowned retirement dir exited %s, expected 1:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"refusing to use retirement directory $h/.shippi-retiring: not created by shippi-backup"* ]] || {
    printf '        the retirement directory refusal was not reported:\n%s\n' "$out"
    return 1
  }
  [[ ! -e "$h/.shippi-retiring/.shippi-retiring-owner" ]] || {
    printf '        an owner marker was written for a pre-existing directory\n'
    return 1
  }
  [[ -f "$h/.shippi-retiring/marked/.shippi-snapshot" &&
     -f "$h/.shippi-retiring/marked/file.txt" &&
     -f "$h/.shippi-retiring/plain/file.txt" ]] || {
    printf '        an entry inside an unowned retirement directory was removed\n'
    return 1
  }
  [[ -d $s1 && -f "$s1/.shippi-snapshot" ]] || {
    printf '        a snapshot was retired despite the unowned retirement directory\n'
    return 1
  }
}

test_marked_retirement_dir_preserves_unmarked_entries() {
  # Inside an owned retirement directory only entries carrying the snapshot
  # marker are deleted; an unmarked directory is preserved user data and does
  # not make the run fail.
  local hh="$ROOT/markedretirehome" d="$ROOT/markedretiredest"
  local out rc s1 s2 h
  mkdir -p "$hh/work"
  printf 'data\n' >"$hh/work/file.txt"
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"
  h="$(dirname "$s1")"

  mkdir -p "$h/.shippi-retiring/retired" "$h/.shippi-retiring/userdata"
  chmod 700 "$h/.shippi-retiring"
  : >"$h/.shippi-retiring/.shippi-retiring-owner"
  : >"$h/.shippi-retiring/retired/.shippi-snapshot"
  printf 'old\n' >"$h/.shippi-retiring/retired/file.txt"
  printf 'keep\n' >"$h/.shippi-retiring/userdata/file.txt"

  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$hh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes --prune 1 </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        pruning with an owned retirement dir exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s2="$(snapshot_of "$d")"
  [[ $s2 != "$s1" && ! -e "$s1" ]] || {
    printf '        the new run did not prune the old snapshot\n'
    return 1
  }
  [[ ! -e "$h/.shippi-retiring/retired" ]] || {
    printf '        a marked entry inside the retirement directory survived\n'
    return 1
  }
  [[ -f "$h/.shippi-retiring/userdata/file.txt" ]] || {
    printf '        an unmarked entry inside the retirement directory was deleted\n'
    return 1
  }
  [[ $out == *"skipping unmarked entry in retirement directory"* ]] || {
    printf '        the unmarked-entry skip was not reported:\n%s\n' "$out"
    return 1
  }
}

test_label_retiring_namespace_rejected_and_daily_prunes() {
  local d1="$ROOT/labelreject" d2="$ROOT/labeldaily" out rc s1 s2
  out="$(run_backup --dest "$d1" --allow-unmounted --yes --label .shippi-retiring --prune 1 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || {
    printf '        reserved label exited %s, expected 2:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *".shippi-retiring"* ]] || {
    printf '        reserved label refusal did not name .shippi-retiring:\n%s\n' "$out"
    return 1
  }
  [[ ! -e $d1 ]] || {
    printf '        a reserved label wrote the destination\n'
    return 1
  }

  out="$(run_backup --dest "$d2" --allow-unmounted --yes --label daily 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        ordinary daily label exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d2")"
  [[ ${s1##*/} == daily-* ]] || {
    printf '        daily label was not reflected in the snapshot name\n'
    return 1
  }
  sleep 1
  out="$(run_backup --dest "$d2" --allow-unmounted --yes --label daily --prune 1 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        daily label prune exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s2="$(snapshot_of "$d2")"
  [[ $s2 != "$s1" && ! -e "$s1" && ${s2##*/} == daily-* ]] || {
    printf '        daily label did not prune the old snapshot cleanly\n'
    return 1
  }
}

test_post_write_setup_failure_exits_3() {
  local d="$ROOT/exit3dest" out rc h lockfile lockfd
  if ! command -v flock >/dev/null 2>&1; then
    printf '        skip: flock(1) is not available to hold the lock\n'
    return 0
  fi
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)" || {
    printf '        seed backup failed:\n%s\n' "$out"
    return 1
  }
  h="$(dirname "$(snapshot_of "$d")")"
  lockfile="$h/.lock"
  exec {lockfd}>"$lockfile"
  flock -n "$lockfd" || {
    printf '        could not hold the host lock\n'
    return 1
  }
  out="$(run_backup --dest "$d" --allow-unmounted --yes 2>&1)"; rc=$?
  flock -u "$lockfd"
  exec {lockfd}>&-
  [[ $rc -eq 3 ]] || {
    printf '        lock contention exited %s, expected 3:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *"already running"* ]] || {
    printf '        lock contention did not report the lock:\n%s\n' "$out"
    return 1
  }
}

test_archive_platform_inventory_keys_name() {
  local d="$ROOT/archiveplatdest" out rc s1 s2 before after
  local curlbin="$ROOT/archiveplatcurl"
  local expected_hash probe_hash arch
  local probe_one=$'linux\tarm64\tv8\tsha256:aaaa1111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
  local probe_two=$'linux\tamd64\t\tsha256:bbbb2222bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
  local archive_one=$'linux\tarm64\tv8\tsha256:aaaa1111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
  rm -f -- "$FAKE_BIN/descriptor" "$FAKE_BIN/archive-index.json"
  trap 'rm -f -- "$FAKE_BIN/descriptor" "$FAKE_BIN/archive-index.json"' RETURN
  printf 'fakeimage:latest\n' >"$FAKE_BIN/tags"
  printf '{"mediaType":"application/vnd.oci.image.index.v1+json","digest":"sha256:%s","size":994}\n' \
    '1111111111111111111111111111111111111111111111111111111111111111' >"$FAKE_BIN/descriptor"
  mkdir -p "$curlbin"
  printf '%s\n' '{"Manifests":[{"Available":true,"Descriptor":{"digest":"sha256:aaaa1111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","platform":{"os":"linux","architecture":"arm64","variant":"v8"}}},{"Available":true,"Descriptor":{"digest":"sha256:bbbb2222bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","platform":{"os":"linux","architecture":"amd64"}}}]}' \
    >"$curlbin/manifests.json"
  cat >"$curlbin/curl" <<'SHIM'
#!/usr/bin/env bash
set -u
here="$(dirname "$0")"
cat "$here/manifests.json"
SHIM
  chmod +x "$curlbin/curl"
  printf '%s\n' '{"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:aaaa1111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size":100,"platform":{"os":"linux","architecture":"arm64","variant":"v8"}}]}' \
    >"$FAKE_BIN/archive-index.json"

  expected_hash="$(printf '%s\n' 'fakeimage:latest' "$archive_one" | LC_ALL=C sort | sha256sum | cut -c1-12)"
  probe_hash="$(printf '%s\n' 'fakeimage:latest' "$probe_one" "$probe_two" | LC_ALL=C sort | sha256sum | cut -c1-12)"
  [[ $expected_hash != "$probe_hash" ]] || {
    printf '        fixture hashes unexpectedly collide\n'
    return 1
  }

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP -u DOCKER_HOST \
    HOME="$TEST_HOME" PATH="$curlbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        first archive-key backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s1="$(snapshot_of "$d")"
  arch="$(find "$s1/docker/images" -name '*.tar.gz' | head -n 1)"
  [[ ${arch##*/} == *"-$expected_hash.tar.gz" ]] || {
    printf '        archive was not named from its own platform inventory (%s, expected hash %s, probe hash %s)\n' \
      "${arch##*/}" "$expected_hash" "$probe_hash"
    return 1
  }
  [[ ${arch##*/} != *"-$probe_hash.tar.gz" ]] || {
    printf '        archive was named from the pre-save probe instead of its index.json\n'
    return 1
  }
  before="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  sleep 1
  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP -u DOCKER_HOST \
    HOME="$TEST_HOME" PATH="$curlbin:$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$d" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        second archive-key backup exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  after="$(wc -l <"$FAKE_BIN/save.log" | tr -d ' ')"
  [[ $after -gt $before ]] || {
    printf '        an archive with fewer platforms than the probe was reused (saves %s -> %s)\n' "$before" "$after"
    return 1
  }
  s2="$(snapshot_of "$d")"
  arch="$(find "$s2/docker/images" -name '*.tar.gz' | head -n 1)"
  [[ ${arch##*/} == *"-$expected_hash.tar.gz" ]] || {
    printf '        second archive was not named from its own platform inventory (%s)\n' "${arch##*/}"
    return 1
  }
}

# ---------------------------------------------------------------------------

setup_fixture

printf '\nargument handling\n'
t '--help exits 0 and mentions --dest'            test_help_and_unknown_flag
t 'no --dest without a tty exits 2, writes nothing' test_no_dest_without_tty_writes_nothing

printf '\ndestination safety\n'
t 'same-filesystem destination needs --allow-unmounted' test_same_filesystem_guard
t 'refuses /, $HOME and its ancestors'               test_refuses_unsafe_destinations
t 'refuses a vfat destination without findmnt (stat msdos)' test_vfat_stat_fallback_is_refused

printf '\nbackup contents\n'
t 'happy path produces a complete snapshot'         test_happy_path
t 'caches excluded, data included'                  test_excludes_caches_but_keeps_data

printf '\nre-running and hardlinks\n'
t 'second run hardlinks unchanged files'            test_second_run_hardlinks_unchanged_files
t '--prune 1 keeps foreign directories'             test_prune_keeps_foreign_directories

printf '\nverify and dry run\n'
t '--verify passes then fails on corruption'        test_verify_passes_then_fails_on_corruption
t '--dry-run writes nothing'                        test_dry_run_writes_nothing
t '--fast still produces a valid snapshot'          test_fast_still_produces_a_valid_snapshot
t 'a component failure exits 1 and keeps home'     test_component_failure_keeps_home_and_exits_1
t 'a failed run does not prune older snapshots'    test_failed_run_does_not_prune
t '--prune counts only completed snapshots'         test_prune_counts_only_completed_snapshots

printf '\nreview regressions\n'
t 'bundle paths keep the repo structure'           test_bundle_paths_preserve_structure
t 'a repo named repos.txt does not block inventory' test_repo_named_repos_txt_does_not_block_inventory
t 'a concurrent run cannot prune an active snapshot' test_concurrent_run_cannot_prune_an_active_snapshot
t 'a glob-character destination is excluded'       test_dest_with_glob_chars_is_excluded
t 'a literal-backslash destination is excluded'    test_dest_with_literal_backslash_is_excluded
t 'a destination ending in a newline is refused'   test_destination_with_newline_is_refused
t 'a symlinked HOME still discovers and bundles repos' test_symlinked_home_repos_are_discovered
t 'a changed tag set re-saves the archive'         test_tag_set_change_forces_resave
t 'a changed platform set re-saves the archive'    test_platform_set_change_forces_resave
t 'an interrupted snapshot is not reused'          test_interrupted_snapshot_is_not_reused
t 'a corrupted archive is re-saved, not hardlinked' test_corrupted_archive_is_not_reused
t 'an archive without the recorded id is rejected' test_archive_without_recorded_id_is_rejected
t 'an archive with a corrupt gzip CRC is rejected' test_archive_with_corrupt_gzip_crc_is_rejected
t 'a tag moved between listing and save is rejected' test_tag_moved_between_listing_and_save_is_rejected
t 'a failed archive rename fails the component'      test_failed_archive_rename_marks_component_failed
t '--verify covers hidden-directory bundles'          test_verify_includes_hidden_directory_bundles
t 'a full repo bundle restores and records ok'        test_full_repo_bundle_restores_and_is_ok
t 'an empty repo is skipped without failing'          test_empty_repo_is_skipped_without_failing
t 'a shallow repo is flagged, not recorded as ok'     test_shallow_repo_bundle_is_flagged_failed
t 'a containerd-store archive is accepted'            test_containerd_store_archive_is_accepted
t '--with-volumes streams archives client-side'       test_with_volumes_streams_archives_client_side
t 'a failed run does not repoint latest'              test_failed_run_does_not_update_latest
t '--prune 1 never removes the snapshot latest points at' test_prune_never_removes_latest_target
t 'a user file at latest is preserved, not published'  test_user_file_at_latest_is_preserved_and_not_published
t 'a failed latest link update exits 1'                 test_failed_latest_update_exits_1
t 'an incomplete snapshot is not a link-dest source'  test_incomplete_snapshot_is_not_a_link_dest_source
t 'a failed system probe is reported'              test_system_probe_failure_is_reported
t 'a failed os-release copy fails the system probe' test_os_release_copy_failure_marks_system_failed
t '--verify accepts a relative path'               test_verify_accepts_a_relative_path
t 'sourcing the script is safe'                    test_sourcing_helpers_is_safe
t 'the archive check survives a long listing'      test_archive_check_survives_a_long_listing
t 'an overflowing --prune is rejected'             test_prune_overflow_is_rejected
t 'checksum enumeration failure prevents completion' test_checksum_enumeration_failure_prevents_completion

printf '\nbackup safety\n'
t 'snapshot directories are mode 0700'               test_snapshot_directory_is_private
t 'scratch directory is created and removed'          test_scratch_directory_is_created_and_removed
t 'the target marker does not follow a symlink'        test_target_marker_does_not_follow_symlink
t 'a digest-only image ref is skipped'               test_digest_only_image_ref_is_skipped
t 'an inherited GIT_DIR does not change the repo'    test_inherited_git_dir_does_not_redirect_bundles
t '--yes without --dest exits 2 without prompting'   test_yes_without_dest_does_not_prompt

printf '\nreview follow-ups\n'
t '--prune strips leading zeros before range check'   test_prune_leading_zeros
t 'a symlink to a newline destination is refused'      test_symlink_to_newline_destination_is_refused
t 'a candidate mount with a tab is skipped'            test_candidate_mount_with_tab_is_skipped
t 'same-size same-mtime changes are not hardlinked'    test_changed_content_same_size_and_mtime_not_hardlinked
t 'volume identity comes from saved metadata'          test_volume_identity_uses_saved_metadata
t 'bare git repositories are discovered and bundled'   test_bare_repository_is_discovered
t 'bundle creation sets GIT_NO_LAZY_FETCH=1'           test_bundle_create_blocks_lazy_fetch
t 'missing objects are reported as a repo failure'     test_missing_objects_are_reported_as_failure
t '--verify --strict fails on malformed checksums'      test_verify_strict_rejects_malformed_checksums
t '--verify fails when bundle enumeration fails'        test_verify_fails_when_bundle_enumeration_fails
t 'prune enumeration failure exits 1 and keeps snapshots' test_prune_enumeration_failure_exits_1
t 'prune deletion failure retires the victim first'    test_prune_deletion_failure_retires_snapshot

printf '\nsecond review regressions\n'
t 'a mount with a trailing newline is skipped'         test_candidate_mount_with_trailing_newline_is_skipped
t 'repeat --dry-run enumerates snapshots read-only'     test_dry_run_read_only_enumeration
t 'a non-unix or unresolvable Docker context disables reuse' test_unresolvable_docker_context_disables_reuse
t 'volume inspect keeps an empty field'                 test_volume_inspect_empty_field_preserved
t 'repo discovery failure reports repos failed'         test_repo_discovery_failure_marks_repos_failed
t 'checksums are hashed in bounded batches'             test_checksums_hash_in_bounded_batches
t 'plain retiring-like dir survives retirement retry'  test_plain_retiring_like_dir_survives_while_retirement_retried
t 'unowned retirement directory is refused and preserved' test_unowned_retiring_dir_is_preserved
t 'owned retirement directory keeps unmarked entries'   test_marked_retirement_dir_preserves_unmarked_entries
t 'reserved retiring label is rejected; daily label prunes' test_label_retiring_namespace_rejected_and_daily_prunes
t 'post-write setup failure exits 3'                    test_post_write_setup_failure_exits_3
t 'archive index platforms override the probe key'      test_archive_platform_inventory_keys_name

printf '\n%s passed, %s failed\n\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]] || exit 1
