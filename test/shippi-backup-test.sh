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
  hostdir="$(host_dir)" || return 1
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
    tar -cf - -C "$tmp" "./$IMAGE_ID.json" ./manifest.json ./body.bin 2>/dev/null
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

  bundle="$snap/repos/work/repo.bundle"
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

# ---------------------------------------------------------------------------
# Regressions for the CodeRabbit review and the two-axis review
# ---------------------------------------------------------------------------

snapshot_of() {
  find "$1/shippi-backup" -name .shippi-snapshot -printf '%h\n' 2>/dev/null | sort | tail -n 1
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
  [[ -s "$s/repos/work/a/b.bundle" ]] || {
    printf '        nested repo bundle missing (%s)\n' "$s/repos/work/a/b.bundle"
    return 1
  }
  [[ -s "$s/repos/work/a__b.bundle" ]] || {
    printf '        underscore repo bundle missing\n'
    return 1
  }
  # Identical repositories can produce byte-identical bundles, so the inode (not
  # the content) is what proves they were not flattened onto one file.
  [[ $(stat -c %i "$s/repos/work/a/b.bundle") != "$(stat -c %i "$s/repos/work/a__b.bundle")" ]] || {
    printf '        two repositories share one inode\n'
    return 1
  }
  test_git -C "$TEST_HOME/work/a/b" bundle verify "$s/repos/work/a/b.bundle" >/dev/null 2>&1 || {
    printf '        nested bundle does not verify\n'
    return 1
  }
  grep -q '^path: work/a/b$' "$s/repos/repos.txt" || {
    printf '        repos.txt does not record the nested path\n'
    return 1
  }
  # --verify must find bundles in subdirectories too.
  out="$(run_backup --verify "$s" 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --verify on structure-preserving bundles exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
}

test_dest_with_glob_chars_is_excluded() {
  # Its own throwaway HOME: a destination inside $HOME is the case under test,
  # and nesting that backup inside the shared fixture would balloon every
  # later snapshot.
  local gh="$ROOT/globhome" out rc s
  mkdir -p "$gh/work"
  printf 'data\n' >"$gh/work/file.txt"

  out="$(env -u SHIPPI_BACKUP_DEST -u SHIPPI_BACKUP_KEEP \
    HOME="$gh" PATH="$FAKE_BIN:$PATH" TMPDIR="$ROOT/tmp" \
    bash "$SCRIPT" --dest "$gh/backup[1]" --allow-unmounted --yes </dev/null 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        backup into a bracketed path exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  s="$(snapshot_of "$gh/backup[1]")"
  # The escape is what stops rsync from treating [1] as a character class and
  # copying the destination into its own source tree.
  [[ ! -e "$s/home/backup[1]" && ! -e "$s/home/backup1" ]] || {
    printf '        the destination was copied into the snapshot\n'
    return 1
  }
  [[ ! -e "$gh/backup1" ]] || {
    printf '        the exclusion created or matched backup1\n'
    return 1
  }
  [[ -f "$s/home/work/file.txt" ]] || {
    printf '        home data was lost\n'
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
  [[ -s "$s/repos/work/.private/repo.bundle" ]] || {
    printf '        hidden repo bundle missing\n'
    return 1
  }
  out="$(run_backup --verify "$s" 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || {
    printf '        --verify exited %s:\n%s\n' "$rc" "$out"
    return 1
  }
  [[ $out == *".private/repo.bundle: bundle OK"* ]] || {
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
  [[ -s "$s/repos/work/repo.bundle" ]] || {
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

setup_fixture

printf '\nargument handling\n'
t '--help exits 0 and mentions --dest'            test_help_and_unknown_flag
t 'no --dest without a tty exits 2, writes nothing' test_no_dest_without_tty_writes_nothing

printf '\ndestination safety\n'
t 'same-filesystem destination needs --allow-unmounted' test_same_filesystem_guard
t 'refuses /, $HOME and its ancestors'               test_refuses_unsafe_destinations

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

printf '\nreview regressions\n'
t 'bundle paths keep the repo structure'           test_bundle_paths_preserve_structure
t 'a glob-character destination is excluded'       test_dest_with_glob_chars_is_excluded
t 'a changed tag set re-saves the archive'         test_tag_set_change_forces_resave
t 'an interrupted snapshot is not reused'          test_interrupted_snapshot_is_not_reused
t 'an archive without the recorded id is rejected' test_archive_without_recorded_id_is_rejected
t 'a tag moved between listing and save is rejected' test_tag_moved_between_listing_and_save_is_rejected
t 'a failed archive rename fails the component'      test_failed_archive_rename_marks_component_failed
t '--verify covers hidden-directory bundles'          test_verify_includes_hidden_directory_bundles
t 'a containerd-store archive is accepted'            test_containerd_store_archive_is_accepted
t 'a failed run does not repoint latest'              test_failed_run_does_not_update_latest
t 'an incomplete snapshot is not a link-dest source'  test_incomplete_snapshot_is_not_a_link_dest_source
t 'a failed system probe is reported'              test_system_probe_failure_is_reported
t '--verify accepts a relative path'               test_verify_accepts_a_relative_path
t 'sourcing the script is safe'                    test_sourcing_helpers_is_safe
t 'the archive check survives a long listing'      test_archive_check_survives_a_long_listing

printf '\nbackup safety\n'
t 'snapshot directories are mode 0700'               test_snapshot_directory_is_private
t 'a digest-only image ref is skipped'               test_digest_only_image_ref_is_skipped
t 'an inherited GIT_DIR does not change the repo'    test_inherited_git_dir_does_not_redirect_bundles
t '--yes without --dest exits 2 without prompting'   test_yes_without_dest_does_not_prompt

printf '\n%s passed, %s failed\n\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]] || exit 1
