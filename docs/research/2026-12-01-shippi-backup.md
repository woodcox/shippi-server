# shippi-backup: design note and restore runbook

`bin/shippi-backup` backs a Shippi box up to an external drive without sudo.
It copies the data that matters and the context needed to put it back:

- a mirror of `$HOME`;
- every Docker image, plus container, volume, network and disk metadata;
- every git repository under `$HOME` as a portable bundle;
- a small read-only system manifest.

The point is a backup a normal user can run and a normal user can restore from.
Nothing here needs root, a daemon, or a network connection.

## What a snapshot contains

```
<dest>/shippi-backup/.shippi-backup-target   # hostname + created date
<dest>/shippi-backup/<host>/latest -> <ts>   # relative symlink
<dest>/shippi-backup/<host>/<ts>/
    .shippi-snapshot                         # marker; --prune only deletes these
    MANIFEST.txt
    CHECKSUMS.sha256
    home/                                    # rsync mirror of $HOME
    docker/images/<ref>-<shortid>.tar.gz
    docker/containers.json                   # docker inspect of every container
    docker/volumes.json                      # docker volume inspect of every volume
    docker/containers.txt                    # docker ps -a
    docker/volumes.txt                       # docker volume ls
    docker/disk.txt                          # docker system df
    docker/network.txt                       # docker network ls
    docker/info.txt                          # docker info summary
    repos/<relpath>.bundle                   # git bundle --all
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
  `project-boards` are deliberately **not** excluded.
- **Docker images.** Named images are saved by tag with
  `docker save <tag> | gzip -1`, so the archive carries its `RepoTags` and
  `docker load` restores the name; saving a bare image ID would write
  `"RepoTags": null` and load back an untagged image. Every tag of an image ID
  goes into the same archive, and the archive is immediately tested with
  `gzip -t`. Dangling-only images are skipped because they have no usable
  name. An image whose ID and name match the previous snapshot is hardlinked
  instead of re-saved, so a static image set is paid for once.
- **Docker metadata.** Container inspection, the container list, volume list,
  disk usage, network list and the `docker info` summary are always written.
- **Git repositories.** Every repository under `$HOME` becomes a full-history
  bundle and is verified with `git bundle verify` while the repo is still on
  the box. Uncommitted changes are counted in `repos.txt`.
- **System context.** Hostname, OS release, dpkg selections, enabled systemd
  units, crontab, fstab, block devices and disk usage. All read-only.

## What is not covered

- **Docker volume contents are off by default.** `docker volume ls` and
  `docker volume inspect` are recorded, but the contents need a helper
  container to read `/var/lib/docker`. Add `--with-volumes` to export each
  volume as `docker/volumes/<volume>.tar.gz`; the helper image is
  `alpine:3` by default and can be changed with
  `SHIPPI_BACKUP_HELPER_IMAGE`. A volume export failure is a warning in
  `MANIFEST.txt`, not a failed run, because the rest of the backup is still
  useful without it.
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
- **Git bundles only carry commits.** Stashes, untracked files, ignored files
  and uncommitted edits are not in the bundle. They are in `home/` if they are
  under `$HOME`, which is why `repos.txt` records how much uncommitted work
  exists. A bundle restores history, not your working tree.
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
the new snapshot instead of copied. Docker images whose archive has the same
name and image ID as in the previous snapshot are hardlinked too, so an
unchanged 4 GiB image set is not rewritten. The new snapshot only costs space
for changes, and deleting an old snapshot with `--prune` frees only the blocks
no other snapshot still references.

Snapshots are never overwritten. Two runs in the same second would collide, so
the second refuses and writes nothing. `--prune N` keeps the N newest snapshots
for this host and deletes older ones; `latest` always points at the newest. A
run with any `FAILED` component does not prune at all: the older snapshots may
still be the only complete copy, and deleting them next to a partial one is how
a backup becomes data loss.
Directories without the `.shippi-snapshot` marker are never deleted, even if
they sit inside the host directory, and the snapshot a run just created is
never pruned away.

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
- Fewer than 1 GiB free is refused. If free space is below the estimated
  source size, the run asks first, or requires `--yes` when there is no
  terminal.
- With stdin not a TTY and no destination, the candidate list is printed to
  stderr and the command exits `2` instead of waiting for a prompt.

Exit codes: `0` fully ok; `1` backup completed but a component failed;
`2` usage or destination error, nothing written.

## Verify a snapshot

`--verify <snapshot-dir>` re-runs `sha256sum -c CHECKSUMS.sha256` and
`git bundle verify` on every bundle, prints a one-line verdict per artefact,
and exits `1` on any mismatch. `CHECKSUMS.sha256` covers Docker archives,
bundles, the system files and `MANIFEST.txt`, using paths relative to the
snapshot directory.

The `home/` tree is deliberately not hashed. Walking every file a second time
costs more than the backup itself, and it would only prove that the copy is
consistent with itself. Instead, unless `--fast` is passed, the home component
runs a second rsync pass in dry-run mode with `--itemize-changes` against the
finished snapshot and `--link-dest` pointing at that same snapshot. Any
itemized output means files did not land, and the component is marked
`FAILED`. That is a scan, not a copy, so it is cheap.

`--fast` skips that second pass. It still produces a complete snapshot and
checksums; it just trusts the first rsync.

## Restore runbook

Restore with plain tools. `shippi-backup` itself is not needed on the restore
machine; its `--verify` mode is only a convenience wrapper around
`sha256sum -c` and `git bundle verify`. Everything below also works directly
with `rsync`, `gzip`, `docker` and `git`.

1. **Pick a snapshot** and verify it first. If the repo (or a copy of the
   script) is available, `shippi-backup --verify` does both checks:

   ```bash
   snap=/media/user/USB/shippi-backup/box/2026-12-01T03-00-00
   shippi-backup --verify "$snap"      # or: cd "$snap" && sha256sum -c CHECKSUMS.sha256
   cat "$snap/MANIFEST.txt"
   ```

   Do not restore from a snapshot whose checksums fail or whose manifest has
   a component you need marked `FAILED`.

2. **Restore the home directory.** Log in as the target user (or boot a live
   system and mount the old disk). From a shell that is not using the home
   directory you are about to overwrite:

   ```bash
   rsync -aHAX --numeric-ids --delete "$snap/home/" "$HOME/"
   ```

   If restoring to a fresh user, create the user first, then run rsync as that
   user or fix ownership with `chown -R`. `--delete` makes the destination
   match the snapshot; omit it if you are merging into a directory that has
   newer files you want to keep.

3. **Load Docker images.** Every `docker/images/*.tar.gz` is a
   `docker save` archive that was gzipped:

   ```bash
   for f in "$snap"/docker/images/*.tar.gz; do
     gzip -dc "$f" | docker load
   done
   ```

   The archive names are `<repository>_<tag>-<shortid>.tar.gz`; the real image
   name and tag travel inside the archive, so `docker load` restores them.

4. **Re-create containers and volumes.** The metadata is JSON and text, not a
   compose file, so use it as the reference:

   ```bash
   cat "$snap/docker/containers.json"   # full docker inspect output
   cat "$snap/docker/containers.txt"    # running/stopped containers
   cat "$snap/docker/volumes.json"      # volume names, drivers, mountpoints
   cat "$snap/docker/network.txt"
   ```

   Re-create named volumes with `docker volume create <name>`, then recreate
   containers from their original `docker run` or compose definition. If you
   backed up volume contents with `--with-volumes`, restore each one:

   ```bash
   docker volume create mydata
   docker run --rm --network none \
     -v mydata:/data \
     -v "$snap/docker/volumes:/backup:ro" \
     alpine:3 tar -xzf /backup/mydata.tar.gz -C /data
   ```

   Do this before starting the container that uses the volume.

5. **Restore git repositories.** Each bundle is a full-history clone source:

   ```bash
   cd "$HOME/work"
   git clone /media/user/USB/shippi-backup/box/<ts>/repos/work__myrepo.bundle myrepo
   cd myrepo
   git remote set-url origin <the real remote>
   ```

   The bundle contains commits only. Any uncommitted work was captured in
   `home/`, not in the bundle; copy it back from the restored home tree if
   needed. `repos.txt` lists each repository's path, branch, HEAD and
   uncommitted-change count so you know what to look for.

6. **Rebuild the system.** The files under `system/` are a record, not an
   installer. Use `install.sh` on the fresh box, then restore home, images and
   repositories. `system/dpkg-selections.txt` and
   `system/enabled-services.txt` tell you what was installed and enabled;
   `system/fstab.txt`, `system/lsblk.txt` and `system/df.txt` help reconstruct
   mounts.

7. **Verify after restoring.** Compare a few files against the snapshot,
   start the containers, and run whatever checks the services need. The
   checksums only prove the backup was readable; they cannot prove a restore
   was complete, so exercise the restored services.

## Why not restic or borg?

They are good tools, but they bring their own repository format, retention
model and restore commands, and this project already had rsync, git and
Docker. A plain directory of snapshots is inspectable with `ls`, `cp` and
`rsync`, works on any filesystem the drive already has, and does not add a
dependency to the box. Hardlinks are what make later runs cheap: a filesystem
without hardlink support (some exFAT or NTFS mounts) cannot use that path, so
budget for a full copy per snapshot there. The cost of the plain layout is that
there is no deduplication across renamed files and no encryption; both are
called out above rather than hidden.
