# SRV-BackUp

One backup script for several servers. It copies the configured files and directories into a local backup, can upload it off-site with rclone, and can report each run to BackUpTrace.

The script holds no server-specific values. Every setting lives in an env file next to it, so updating all servers is just `git pull`.

## Contents

| File | In git | Purpose |
|---|---|---|
| `execute.sh` | yes | The backup script |
| `.env.example` | yes | Template with every setting, defaults and examples |
| `.env`, `*.env` | **no** | Per-server settings (paths, keys), created on each server |

## Install on a server

```bash
git clone https://github.com/WADPH/SRV-BackUp /opt/srv-backup
cd /opt/srv-backup
cp .env.example .env
chmod 600 .env          # it holds the BackUpTrace API key
nano .env               # paths, items, rclone, BackUpTrace
sudo ./execute.sh       # first run by hand
```

Run it as root, so that it can read `/etc/ssh`, `/root` and similar paths and keep file owners.

Requirements: `bash`, `rsync` (needed in `rsync` mode), `curl` (for BackUpTrace), `rclone` (for uploads), `flock` (optional, prevents overlapping runs).

## Update

```bash
cd /opt/srv-backup && git pull
```

`git pull` never touches `.env`, which is not tracked. If a newer script brings a setting your `.env` doesn't have, the default from `.env.example` is used, so old env files keep working.

## Backup modes (`BACKUP_MODE`)

| | `archive` | `rsync` |
|---|---|---|
| Result | `<BACKUP_DIR>/<BACKUP_NAME>-<DATE>.tar.gz` | directory `<BACKUP_DIR>/<BACKUP_NAME>-<DATE>/` |
| Each run | copies and packs everything again | copies only new and changed files |
| Kept locally | last `RETENTION_COUNT` archives | last `RETENTION_COUNT` snapshot directories |
| rclone uploads | `BACKUP_DIR` with the archives | only the newest snapshot, into `<RCLONE_DEST>/<BACKUP_NAME>/` |

### How `rsync` snapshots work

```
/mnt/backup/daily/
├── services-backup-2026-12-13_02-00/   etc/ srv/ home/ ... meta/
├── services-backup-2026-12-14_02-00/
└── services-backup-2026-12-15_02-00/
```

Each run creates a new directory with `rsync --link-dest` pointing at the previous one:

- Changed and new files are copied.
- Unchanged files become **hard links** to the same data on disk. They are not copied and take no extra space.

Every snapshot is therefore a complete, browsable copy of the backed-up paths at that moment, while three snapshots take roughly the space of one plus the changes.

A hard link is a second name for the same data, not a shortcut. Deleting an old snapshot only removes its names; the data stays as long as another snapshot still uses it. When a file changes on the server, rsync writes a new file into the new snapshot, so older snapshots keep the old version.

A snapshot is first written as `<name>.partial` and renamed only when rsync has finished. An interrupted run never leaves a half snapshot that looks complete; the next run removes the leftover.

Rules:

- **Never edit files inside a snapshot.** An edited file is shared with the other snapshots and changes in all of them. Copy it out first, then edit the copy.
- **Never add `--inplace` or `--append` to `RSYNC_EXTRA_FLAGS`.** They make rsync overwrite shared data in place.
- `BACKUP_DIR` must be on a filesystem with hard links (ext4, xfs, btrfs, zfs, NTFS). On FAT/exFAT every snapshot becomes a full copy.
- Snapshots on one disk are a version history, not independent copies. The off-site upload is what protects against losing the disk.

### Restore

```bash
# rsync mode: copy straight out of a snapshot
cp -a /mnt/backup/daily/services-backup-2026-12-14_02-00/etc/ssh/sshd_config /etc/ssh/

# archive mode
tar -xzf services-backup-2026-12-14_02-00.tar.gz -C /tmp/restore
```

Both layouts mirror the original absolute paths (`etc/...`, `srv/...`). The `meta/` folder holds the package list, `uname -a` and `lsblk` output.

## Running several profiles

One clone can run any number of profiles. Pass the env file as the first argument:

```bash
/opt/srv-backup/execute.sh                          # uses .env next to the script
/opt/srv-backup/execute.sh /opt/srv-backup/nap.env  # uses nap.env
ENV_FILE=/opt/srv-backup/nap.env /opt/srv-backup/execute.sh   # same, via environment
```

Each profile needs its own `BACKUP_NAME`. Retention and the run lock are per `BACKUP_NAME`, so profiles never touch each other's backups and can run at the same time. The log shows which file was used (`Config: ...`).

### Cron

```
# configs: daily at 02:00
0 2 * * * /opt/srv-backup/execute.sh >> /var/log/services-backup.log 2>&1

# media: Sundays at 03:00
0 3 * * 0 /opt/srv-backup/execute.sh /opt/srv-backup/nap.env >> /var/log/nap-backup.log 2>&1
```

Use absolute paths: cron starts in the user's home directory.

## Off-site upload (rclone)

With `RCLONE_ENABLED=true` the local backup is uploaded after every run, unless the local backup failed. Configure the remote once with `rclone config` as root, because cron runs as root and reads `/root/.config/rclone/rclone.conf`.

- **`archive` mode** uploads `BACKUP_DIR` with the archives.
- **`rsync` mode** uploads only the newest snapshot, into the fixed folder `<RCLONE_DEST>/<BACKUP_NAME>/`. Only files changed since the last upload are transferred, and history stays local. Cloud remotes don't understand hard links, so uploading every snapshot would store each one in full.
- rclone prints a one-line progress summary to the log every `RCLONE_STATS_INTERVAL` (default `5m`).

Recommended flags for Google Drive:

```bash
RCLONE_FLAGS=(--checksum --links --fast-list)
```

- `--links` stores symlinks as `.rclonelink` files instead of skipping them.
- `--fast-list` lists large trees with far fewer API calls.

Google Drive creates only about 2–3 files per second per account, whatever their size. The first upload of a tree with tens of thousands of small files can take hours; later runs upload only the changes and finish quickly. Excluding things you don't need (`node_modules`, `.git`, caches) reduces the file count.

Google Drive does not keep file permissions or owners; local snapshots and archives do. Backups often contain private keys (`/etc/ssh`, VPN configs). Consider an rclone `crypt` remote on top of Drive, then set `RCLONE_DEST` to it. Keep the crypt password somewhere other than the server: without it the upload cannot be restored.

## BackUpTrace

With `BACKUPTRACE_ENABLED=true` every run sends one event for the local backup (`BACKUPTRACE_LOCAL_JOB`) and, when rclone is enabled, one for the upload (`BACKUPTRACE_SYNC_JOB`). Each event carries the status (`success`, `warning` or `failed`), the size, the duration and details. A failing or unreachable BackUpTrace is logged but never fails the backup.

Keep job names stable once in use: the dashboard treats a new name as a new job. The old variable `BACKUPTRACE_ARCHIVE_JOB` is still accepted as a fallback for `BACKUPTRACE_LOCAL_JOB`.

## Settings reference

Full descriptions are in [.env.example](.env.example).

| Variable | Default | Meaning |
|---|---|---|
| `BACKUP_MODE` | `archive` | `archive` or `rsync` |
| `BACKUP_NAME` | `services-backup` | Archive / snapshot name prefix |
| `BACKUP_DIR` | **required** | Where local backups are stored |
| `BACKUP_ITEMS` | **required** | Bash array of absolute paths to back up |
| `EXCLUDED_ITEMS` | `()` | Absolute paths that never get backed up (no wildcards) |
| `RETENTION_COUNT` | `3` | Backups to keep locally (`0` = keep all) |
| `MIN_EXPECTED_SIZE` | `0` | Mark the run as warning below this many bytes (`0` = off) |
| `RSYNC_EXTRA_FLAGS` | `()` | Extra rsync flags, e.g. `(-H -A -X --numeric-ids)` for a whole system or container |
| `RCLONE_ENABLED` | `false` | Upload after the local backup |
| `RCLONE_BIN` | `rclone` in `PATH` | Path to rclone |
| `RCLONE_DEST` | — | rclone remote and path, e.g. `GoogleDrive:/Backups/my-server/` |
| `RCLONE_MODE` | `sync` | `sync` (mirror, deletes on the remote) or `copy` (never deletes) |
| `RCLONE_FLAGS` | `(--checksum)` | Extra rclone flags |
| `RCLONE_STATS_INTERVAL` | `5m` | How often upload progress is logged |
| `BACKUPTRACE_ENABLED` | `false` | Report runs to BackUpTrace |
| `BACKUPTRACE_URL` | — | Events API endpoint |
| `BACKUPTRACE_API_KEY` | — | API key |
| `BACKUPTRACE_SOURCE_NAME` | hostname | Server name on the dashboard |
| `BACKUPTRACE_LOCAL_JOB` | `local-archive` | Job name for the local backup |
| `BACKUPTRACE_SYNC_JOB` | `offsite-sync` | Job name for the upload |
| `STALE_AFTER_DAYS` | `2` | Days without a backup before the job is stale |

The env file is sourced by bash: no spaces around `=`, quote values that contain spaces, and write lists as arrays `( ... )`.
