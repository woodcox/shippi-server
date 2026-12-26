# shippi-backup: design note and restore runbook

`bin/shippi-backup` backs a Shippi box up to an external drive without sudo.
It copies the data that matters and the context needed to put it back:

- a mirror of `$HOME`;
- every tagged Docker image, plus container, volume, network and disk metadata;
- every git repository under `$HOME` as a portable bundle;
- a small read-only system manifest.

The point is a backup a normal user can run and a normal user can restore from.
Nothing here needs root or sudo, and the command does not start its own Docker
daemon. It does expect a reachable daemon, and `--with-volumes` may pull an
uncached helper image with `docker run`.

## What a snapshot contains

```
<dest>/shippi-backup/.shippi-backup-target   # hostname + created date
<dest>/shippi-backup/<host>/latest -> <ts>   # relative symlink
<dest>/shippi-backup/<host>/<ts>/
    .shippi-snapshot                         # marker; --prune only deletes these
    .shippi-complete                         # written last; only these are reused
    MANIFEST.txt
    CHECKSUMS.sha256
    home/                                    # rsync mirror of $HOME
    docker/images/<ref>-<shortid>-<taghash>.tar.gz
    docker/containers.json                   # docker inspect of every container
    docker/volumes.json                      # docker volume inspect of every volume
    docker/containers.txt                    # docker ps -a
    docker/volumes.txt                       # docker volume ls
    docker/disk.txt                          # docker system df
    docker/network.txt                       # docker network ls
    docker/info.txt                          # docker info summary
    repos/bundles/<relpath>.bundle           # git bundle --all
    repos/repos.txt                          # path, branch, HEAD, uncommitted count
    system/host.txt
    system/os-release.txt
    system/dpkg-selections.txt
    system/enabled-services.txt
    system/cron.txt
    system/fstab.txt
    system/lsblk.txt
    system/df.txt
```

`<ts>` is local time in `YYYY-MM-DDTHH-MM-SS` form. `--label NAME` prefixes it,
so a drive can hold `pre-upgrade-2026-12-01T03-00-00` next to plain snapshots.

Two files are markers, not data. `.shippi-snapshot` is created before anything
else and is what `--prune` trusts to decide a directory belongs to this tool.
`.shippi-complete` is written only after every component and the checksums
succeeded, so an interrupted run is recognisable and can never be used as the
source for hardlink reuse.

A component's status in `MANIFEST.txt` is one of:

- `ok`: it ran and succeeded;
- `skipped: <why>`: it does not apply on this host (no Docker, no repositories);
- `FAILED: <why>`: it should have worked and did not.

A skipped component does not fail the run. A failed one does: the exit code is
`1`, the snapshot and manifest are kept, and the manifest names what failed.
One bad image does not lose the home snapshot.

## What is covered

- **The whole home directory.** `rsync -aHAX --numeric-ids --delete --partial`
  copies permissions, ACLs and extended attributes, and preserves numeric
  ownership. Caches and build artefacts (`.cache`, npm and bun caches, Go
  module cache, `node_modules`, Trash, `lost+found`, sockets and temp files)
  are excluded because they are large, reproducible, and not data.
  `.hermes`, `.config`, `.local/share`, `.ssh`, `work`, `stacks` and
  `project-boards` are deliberately **not** excluded. That last one is the
  Tuiboard boards: plain markdown under `$HOME/project-boards`, so they are
  covered by this mirror and need no component of their own.
- **Docker images.** Named images are saved by tag with
  `docker save <tag> | gzip -1`, so the archive carries its `RepoTags` and
  `docker load` restores the name; saving a bare image ID would write
  `"RepoTags": null` and load back an untagged image. Every tag of an image ID
  goes into the same archive, and the archive name carries a hash of the whole
  tag set and the image's platform set: an image that gains a second tag, or a
  platform variant without changing the preferred platform, gets a new name, so
  the new tag or variant is never silently left out of a snapshot. Dangling-only
  images are skipped because they have no usable name.
  Each archive is written to `<name>.partial` and renamed into place only after
  the check passes, so a killed `docker save | gzip` cannot leave a truncated
  file at the real path. The check reads the archive's own table of contents
  and requires it to contain the recorded image ID: a tag that moved between
  the listing and the save, or a truncated stream, fails the component instead
  of producing a mislabelled backup.
  An image whose archive name (image ID plus tag-set and platform-set hash)
  matches one in the previous *completed* snapshot is hardlinked instead of
  re-saved, so a static
  image set is paid for once.
- **Docker metadata.** Container inspection, the container list, volume list,
  disk usage, network list and the `docker info` summary are always written.
- **Git repositories.** Every repository under `$HOME` becomes a full-history
  bundle at `repos/bundles/<relpath>.bundle` and is verified with
  `git bundle verify` while the repo is still on the box, then cloned into a
  disposable bare repository to check that it can stand alone. The clone
  catches missing boundary objects that `git bundle verify` does not. Both
  working-tree
  repositories (with a `.git` entry) and bare repositories (for example
  `$HOME/project.git`) are discovered, using the same cache and destination
  exclusions. Bundle creation runs with `GIT_NO_LAZY_FETCH=1` so a partial
  clone missing objects is reported as a failed repository instead of lazily
  fetching objects into the source repository in `$HOME`; fetch or backfill
  the missing objects before backing it up. Keeping the relative path means
  `work/a/b` and `work/a__b` cannot collide; a pair of paths that would still
  produce nested bundle paths fails the component instead of overwriting.
  Uncommitted changes are counted in `repos.txt`.
- **System context.** Hostname, OS release, dpkg selections, enabled systemd
  units, crontab, fstab, block devices and disk usage. All read-only.

## What is not covered

- **Docker volume contents are off by default.** `docker volume ls` and
  `docker volume inspect` are recorded, but the contents need a helper
  container to read `/var/lib/docker`. Add `--with-volumes` to export each
  volume as `docker/volumes/<volume>.tar.gz`; the helper image is
  `alpine:3` by default and can be changed with
  `SHIPPI_BACKUP_HELPER_IMAGE`. The helper mounts the volume read-only with
  copy-up disabled (`volume-nocopy`), so files from the helper image can never
  be copied into an empty source volume and archived as user data. Volume
  identity is compared against the same inspect result that supplies
  `volumes.json`, and a volume replaced during export is rejected. A volume
  export failure is a warning in `MANIFEST.txt`, not a failed run, because the
  rest of the backup is still useful without it.

  `--with-volumes` reads the live volume directory without quiescing the
  application or taking a storage snapshot, so a service that updates several
  related files while the export runs (a database, a mail store, anything with
  multi-file state) can produce a readable but inconsistent recovery point. For
  such services the capture has a precondition: stop or quiesce the app first,
  or take an app-consistent export (for example `pg_dump` or `mysqldump`) and
  back that file up under `$HOME` instead of relying on the raw volume.
- **Secrets in `$HOME` are copied in the clear.** SSH keys, tokens in
  dotfiles, `.env` files, browser profiles and anything else under `$HOME` are
  in `home/` exactly as they are on the box. There is no encryption, no
  password and no redaction. Treat the backup drive as sensitive as the
  machine itself: keep it somewhere physically controlled, and do not hand it
  to someone who should not have your keys.
- **There is no encryption.** A lost or stolen drive is a lost or stolen copy
  of your home directory. If that matters, put the backup on an encrypted
  filesystem or encrypt the drive separately; this tool deliberately does not
  manage keys.
- **There is no scheduling.** `shippi-backup` is a command, not a timer. Run
  it when you plug the drive in, or add your own systemd timer or cron entry.
  It is safe to run repeatedly: each run creates a new snapshot.
- **Git bundles only carry commits.** Untracked files, ignored files and
  uncommitted edits are not in the bundle. They are in `home/` if they are
  under `$HOME`, which is why `repos.txt` records how much uncommitted work
  exists. A bundle restores history, not your working tree. With Git 2.56.1,
  `git bundle create --all` included the current `refs/stash` in a disposable
  repository, so the current stash may be recoverable from the bundle, but a
  normal `git clone` from the bundle will not restore that stash ref. The full
  stash reflog lives in the home mirror (`home/`).
- **`/etc` is not mirrored.** Only the listed read-only system files are
  captured. Rebuild the OS with `install.sh`; the backup is for data, not for
  cloning a machine image.
- **Docker needs to be usable.** If the daemon is unreachable or the user
  cannot talk to it, the Docker component is reported `FAILED` rather than
  silently skipped. Fix the permission and run again; an external drive with
  half the images is worse than a clear failure.

## Hardlinks and repeated runs

The first run is a full copy and costs roughly the size of `$HOME` plus the
images. Later runs use `rsync --link-dest` against the previous snapshot of the
same host: a file whose content and metadata did not change is hardlinked into
the new snapshot instead of copied. `rsync` compares file contents with
`--checksum` instead of trusting size and mtime, so a file whose bytes changed
while size and mtime stayed the same is copied rather than hardlinked with its
stale previous bytes. The tradeoff is extra read I/O: computing checksums reads
both the source file and its previous copy for every file, in addition to the
copy and the post-copy verification pass, where the old quick check only read
metadata. Docker images whose archive name (image ID plus tag-set and
platform-set hash) is present in the previous *completed* snapshot are
hardlinked too, so an unchanged 4 GiB image set is not rewritten. A snapshot
without `.shippi-complete` is never a reuse source: its archives and home
mirror may be partial. Reuse (both `rsync --link-dest` and the Docker archive
hardlinks) skips an incomplete snapshot and falls back to the newest completed
one. The new snapshot only costs space
for changes, and deleting an old snapshot with `--prune` frees only the blocks
no other snapshot still references.

Snapshots are never overwritten. Two runs in the same second would collide, so
the second refuses and writes nothing. `--prune N` keeps the N newest completed
snapshots for this host and deletes older completed ones. Incomplete snapshots
do not count toward N and are removed during pruning: they are neither valid
restore points nor reuse sources. Before removing a victim's contents, pruning
retires it by renaming it into a tool-owned `.shippi-retiring/` directory under
the host directory (created with mode 700 and marked with an empty
`.shippi-retiring-owner` file), outside the eligible snapshot
namespace, so an interrupted deletion cannot leave a damaged directory that
counts as a retained completed snapshot; the next prune retries removing entries
inside `.shippi-retiring/` only when that directory carries the owner marker,
deletes only entries that themselves carry `.shippi-snapshot`, and never touches
plain `.shippi-retiring-*` entries in the host directory. A pre-existing
`.shippi-retiring/` without the owner marker is refused rather than adopted, and
unmarked entries inside an owned retirement directory are preserved. If pruning
cannot enumerate snapshots or remove a victim, the run keeps the newly published
`latest` and completed snapshot but exits non-zero so the next run can retry
retention. `latest` points at the newest
snapshot that completed; a run with a `FAILED` component leaves it on the
previous clean snapshot. Such a run does not prune at all either: the older
snapshots may still be the only complete copy, and deleting them next to a
partial one is how a backup becomes data loss. A failed `latest` link update
also fails the run; a user-owned non-symlink entry at that path is preserved
without failing the run, but publication and pruning are skipped.
Directories without the `.shippi-snapshot` marker are never deleted, even if
they sit inside the host directory, and the snapshot a run just created is
never pruned away.

## Options

- `--dest PATH` (or `SHIPPI_BACKUP_DEST`) - the drive to write to. Without it
  an interactive run picks from the mounted filesystems; with no TTY it prints
  the candidates and exits `2`.
- `--list` - print the candidate drives as `path<TAB>fstype<TAB>free bytes` and
  exit, so a script can choose one. vfat and exFAT mounts are not listed; they
  cannot hold the symlinks a `$HOME` mirror needs.
- `--label NAME` - prefix the snapshot directory name. Labels starting with
  `.shippi-retiring` are rejected because that namespace is reserved for
  retirement state.
- `--prune N` (or `SHIPPI_BACKUP_KEEP`) - keep the N newest completed snapshots
  for this host. `0`, the default, never deletes anything.
- `--with-volumes` - also export the contents of every Docker volume through a
  helper container (`SHIPPI_BACKUP_HELPER_IMAGE`, default `alpine:3`).
- `--fast` - skip the post-copy home verification pass.
- `--dry-run` - print the plan and write nothing, not even the snapshot
  directory.
- `--yes` - answer the free-space question with yes and never prompt.
- `--allow-unmounted` - allow a destination on the same filesystem as `/`.
- `--verify DIR` - verify an existing snapshot and exit.

## Safety rules

- Nothing is written or deleted outside `<dest>/shippi-backup/`.
- The destination must be on a different filesystem than `/` (checked with
  `stat -c %d`). An unmounted USB path silently becomes a directory on the
  root filesystem, and the backup then fills the disk the box needs. Refuse
  unless `--allow-unmounted` is given; that flag exists for tests and for
  backing up to another directory on purpose.
- `/`, `/boot*`, `/proc`, `/sys` and any ancestor of `$HOME` are refused. A
  destination inside `$HOME` is allowed with a warning and excluded from the
  home snapshot.
- vfat and exFAT destinations are refused by name: they cannot store symlinks,
  and a `$HOME` almost always has some, so the home copy would otherwise fail
  only after hours of copying. `format-drive` still creates exFAT, so format a
  backup drive ext4 (or point `--dest` at an ext4/ntfs/xfs drive).
- Fewer than 1 GiB free is refused. If free space is below the estimated
  source size, the run asks first, or requires `--yes` when there is no
  terminal. The estimate counts `$HOME` only: Docker image archives and git
  bundles are not included, so a first run can still need more space than the
  estimate suggests. It is a warning, not a guarantee - a full disk fails the
  run, it never corrupts a snapshot.
- With stdin not a TTY and no destination, the candidate list is printed to
  stderr and the command exits `2` instead of waiting for a prompt.

Exit codes: `0` fully ok; `1` backup completed but a component, `latest`
publication or pruning failed; `2` usage or destination error, nothing written;
`3` setup failed after creating host state (for example lock contention or a
snapshot setup failure): no snapshot was produced, though a partial directory
or marker may remain.

## Verify a snapshot

`--verify <snapshot-dir>` re-runs `sha256sum --strict -c CHECKSUMS.sha256` and
checks each git bundle by cloning it into a disposable bare repository, so a
bundle that cannot stand alone is reported `FAILED`. `--strict` makes a
malformed checksum record fail verification instead of being skipped with only
a warning. A `repos/` directory that exists but cannot be enumerated also fails
verification rather than looking like an empty walk. It prints a one-line
verdict per artefact and exits `1` on any failed check. `CHECKSUMS.sha256`
covers Docker archives, bundles, the system files and `MANIFEST.txt`, using
paths relative to the snapshot directory.

The `home/` tree is deliberately not hashed. Walking every file a second time
costs more than the backup itself, and it would only prove that the copy is
consistent with itself. Instead, unless `--fast` is passed, the home component
runs a second rsync pass in dry-run mode with `--itemize-changes`,
`--checksum` and `--link-dest` pointing at that same snapshot. Any itemized
output means files did not land, and the component is marked `FAILED`. That is
a scan, not a copy, so it avoids writing but still reads file contents to
compare checksums.

`--fast` skips that second pass. It still produces a complete snapshot and
checksums; it just trusts the first rsync.

## Restore runbook

Restore with plain tools. `shippi-backup` itself is not needed on the restore
machine; its `--verify` mode is only a convenience wrapper around
`sha256sum --strict -c` and a check that clones each bundle into a disposable
bare repository. Everything below also works directly with `rsync`, `gzip`,
`docker` and `git`.

1. **Prepare the restore host.** On a fresh minimal box, run `install.sh` first
   so the tools the restore steps need (`rsync`, `git`, `gzip`, Docker, and
   `shippi-backup` if you want to use `--verify`) are installed before any
   restore command runs. The files under `system/` are a record, not an
   installer: `system/dpkg-selections.txt` and `system/enabled-services.txt`
   tell you what was installed and enabled, and `system/fstab.txt`,
   `system/lsblk.txt` and `system/df.txt` help reconstruct mounts. Before any
   Docker step below, confirm the chosen account can access the intended
   daemon (`docker info` exits 0). `install.sh` makes non-sudo Docker access
   optional, so if it was not enabled, fix the group/permissions or use an
   account with access now rather than halfway through a restore.

2. **Pick a snapshot, pin a stable copy, and verify it.** Choose a concrete
   timestamped snapshot, not the `latest` symlink: a concurrent backup can
   republish `latest` between steps, making later commands read a different
   snapshot than the one verified. A concurrent run with `--prune` can also
   retire the selected timestamped snapshot, because the host lock serializes
   backup writers but does not protect restore readers. If retention removes the
   source during the copy, `cp -a` leaves a partial tree whose already-copied
   artifacts can still pass `--verify`. Stop `--prune` backups (or otherwise hold
   retention) before starting the copy, copy into a fresh staging directory
   unique to this snapshot so two hosts' same-timestamp snapshots can never
   merge into one directory, check that `cp` succeeded and stop on error, and
   verify and use only the staged copy for every later step:

   ```bash
   src=/media/user/USB/shippi-backup/box/2026-12-01T03-00-00
   restore_root=/media/user/USB/shippi-backup-restore
   mkdir -p "$restore_root"
   stage="$(mktemp -d "$restore_root/${src##*/}.XXXXXX")" || exit 1
   snap="$stage/${src##*/}"
   cp -a -- "$src" "$snap" || { echo "copy failed; not restoring" >&2; exit 1; }
   shippi-backup --verify "$snap"      # or: cd "$snap" && sha256sum --strict -c CHECKSUMS.sha256
   cat "$snap/MANIFEST.txt"
   ```

   Once the copy has completed successfully, retention may resume; keep the
   staged copy until every restore step is complete. If stopping `--prune`
   backups while the copy runs is not practical, coordinate a retention hold
   instead: stop backups that use `--prune` for the full restore (including the
   copy), resolve `latest` to a concrete timestamp once, and keep that snapshot
   until every restore step is complete.

   Do not restore from a snapshot whose checksums fail or whose manifest has
   a component you need marked `FAILED`.

3. **Restore the home directory.** Log in as the target user (or boot a live
   system and mount the old disk). From a shell that is not using the home
   directory you are about to overwrite:

   First make sure the backup destination is **not inside the `$HOME` you are
   about to overwrite**. A destination under `$HOME` (for example
   `--dest "$HOME/backups"`) is allowed but is excluded from the home mirror,
   so `--delete` sees the whole destination as an extra receiver directory and
   removes it while the copy runs. Staging one snapshot in step 2 protects only
   that one copy: every *other* snapshot in that history, and the `latest`
   pointer, still lives under `$HOME` and is deleted by the `--delete` form
   below. Before any `--delete` restore, move or copy the **entire** backup
   destination — the complete history, not just the snapshot you are restoring —
   to another filesystem, or use the non-deleting restore; the drive the
   snapshots came from is the simplest place to move them to.

   ```bash
   rsync -aHAX --numeric-ids --checksum --delete "$snap/home/" "$HOME/"
   ```

   `--checksum` compares file contents rather than size and mtime, so a
   same-size same-mtime file with different bytes is still restored.

   If the snapshot cannot be moved, run the fallback **without `--delete`**:

   ```bash
   rsync -aHAX --numeric-ids --checksum "$snap/home/" "$HOME/"
   ```

   Omitting `--delete` only keeps paths that are absent from the snapshot; it
   still overwrites any file that exists in both trees with the snapshot's
   older copy. It does not preserve a newer target file at a path the snapshot
   also contains. If the destination may hold newer work, restore into a
   separate directory first and compare before copying (for example
   `rsync -aHAX --numeric-ids --checksum "$snap/home/" /mnt/restore-home/`, then
   `diff -ru` against `$HOME`), or preview an in-place merge with
   `rsync -aHAX --numeric-ids --checksum --itemize-changes -n "$snap/home/" "$HOME/"`
   and review which existing files would be overwritten. Keep `--delete` out of
   this in-home preview and merge: `--exclude=/backups` protects only that one
   path, and a snapshot under a custom destination such as `$HOME/archives` is a
   different subtree that `--delete` would remove, taking the snapshot itself
   with it. Use the deletion form above only after the snapshot copy is outside
   the target `$HOME`.

   If restoring to a fresh user, create the user first, then run rsync as that
   user or fix ownership with `chown -R`. `--delete` makes the destination
   match the snapshot; use the separate-directory restore or preview above
   when merging into a directory with newer files you want to keep.

4. **Load Docker images.** Every `docker/images/*.tar.gz` is a
   `docker save` archive that was gzipped:

   ```bash
   for f in "$snap"/docker/images/*.tar.gz; do
     gzip -dc "$f" | docker load
   done
   ```

   The archive names are `<repository>_<tag>-<shortid>-<taghash>.tar.gz`; the
   real image
   name and tag travel inside the archive, so `docker load` restores them.

5. **Re-create containers and volumes.** The metadata is JSON and text, not a
   compose file, so use it as the reference:

   ```bash
   cat "$snap/docker/containers.json"   # full docker inspect output
   cat "$snap/docker/containers.txt"    # running/stopped containers
   cat "$snap/docker/volumes.json"      # volume names, drivers, mountpoints
   cat "$snap/docker/network.txt"
   ```

   Re-create each named volume from its recorded driver and options in
   `volumes.json`, not just the default local driver:

   ```bash
   docker volume create --driver <driver> --opt key=value <name>
   ```

   Adapt host-specific options (for example device paths or bind mounts) to the
   restored box. For an ordinary volume using the default local driver with no
   options, `docker volume create mydata` is enough. If you backed up volume
   contents with `--with-volumes`, restore each one before creating and
   starting the container that uses it. The archive is streamed from the client,
   so this works with remote Docker daemons too:

   ```bash
   docker volume create mydata
   gzip -dc "$snap/docker/volumes/mydata.tar.gz" | \
     docker run --rm -i --network none \
       --mount type=volume,source=mydata,target=/data,volume-nocopy \
       alpine:3 tar -xf - -C /data
   ```

   Only after the restore succeeds, recreate and start containers from their
   original `docker run` or compose definition. If a container must exist before
   extraction, create it without starting it, then start it only after the volume
   restore succeeds.

6. **Restore git repositories.** Step 3 already restored `$HOME`, including
   every repository working tree that was there, so the bundle is normally only
   needed for a repository that was *not* restored from `home/` (for example,
   restoring into a fresh account). Clone it into a new directory:

   ```bash
   cd "$HOME/work"
   git clone "$snap/repos/bundles/work/myrepo.bundle" myrepo-from-backup
   cd myrepo-from-backup
   git remote set-url origin <the real remote>
   ```

   Do not delete a restored repository directory to clone over it: it may hold
   uncommitted work that exists only in `home/`, and cloning fails on a
   non-empty directory. The bundle contains commits only; copy any uncommitted
   work back from the restored home tree if needed. `repos.txt` lists each
   repository's path, branch, HEAD and uncommitted-change count so you know what
   to look for.

7. **Verify after restoring.** Compare a few files against the snapshot,
   start the containers, and run whatever checks the services need. The
   checksums only prove the backup was readable; they cannot prove a restore
   was complete, so exercise the restored services.

## Why not restic or borg?

They are good tools, but they bring their own repository format, retention
model and restore commands, and this project already had rsync, git and
Docker. A plain directory of snapshots is inspectable with `ls`, `cp` and
`rsync`, works on the filesystems the tool accepts, and does not add a
dependency to the box. vfat/exFAT destinations are refused because they cannot
store symlinks. Hardlinks are what make later runs cheap; the NTFS caveat still
applies: a mount that cannot create hardlinks falls back to a full copy per
snapshot. The cost of the plain layout is that there is no deduplication across
renamed files and no encryption; both are called out above rather than hidden.
