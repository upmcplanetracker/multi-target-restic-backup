Multi-Target Restic Backup
==========================

A single-file, config-driven [restic](https://restic.net/) backup script for Linux servers. It backs up to a **local** repository, then copies the snapshots to any number of **targets** — a NAS or another machine over NFS/CIFS, a USB disk, Backblaze B2 / S3, or any other restic backend — and tells you exactly what happened.

```
  /home, /etc, ...  ──backup──▶  local repo  ──copy──▶  NAS (NFS)
                                     │        ──copy──▶  Backblaze B2 / S3
                                     │        ──copy──▶  other server, sftp, rest-server, ...
                                     └── retention + check
```

Why this exists
---------------

Simple restic wrappers tend to have one destination, abort the whole run on the first error, or fail in ways that quietly do damage. This one is built around a few rules:

* **Targets are independent.** NAS offline tonight? The local backup and the cloud copy still run. Each step runs in its own subshell, so one target's credentials or errors never leak into another.
* **It never "fixes" a problem by creating a new repository.** A repo is only initialized when restic itself reports that none exists. A wrong password, an unreachable bucket or a network error is reported as an error.
* **An unmounted share is never mistaken for a backup destination.** A `path` target with a mount point is refused unless something is really mounted there (optionally of the right filesystem type) — an empty mount-point directory on the local disk, or an idle systemd automount, doesn't count. Dead automounts can be recovered automatically.
* **Nothing that looks like an outage is allowed to prune real snapshots.** An empty source directory (an unmounted source) fails the backup instead of producing empty snapshots; retention is skipped when the clock is behind the newest snapshot; and the local repo is only pruned after every target has copied what it needs.
* **Every run reports exactly once:** success, warning or failure — by email, a healthchecks.io-style ping, and/or any command you like (ntfy, Gotify, ...). Being stopped by a timeout or shutdown is reported too.
* **Adding a target is config, not code.**

### What it is not

It deliberately stays small enough to read before you trust it with your data. It is **not** a general backup manager: one local repo per config, Linux + bash, run as root. If you want multiple profiles, Windows/macOS, or a GUI, look at [resticprofile](https://github.com/creativeprojects/resticprofile), [autorestic](https://github.com/cupcakearmy/autorestic) or [Backrest](https://github.com/garethgeorge/backrest).

Requirements
------------

* Linux, bash ≥ 4.4, and `flock`, `findmnt`, `timeout` (util-linux / coreutils — present on any normal distro)
* **restic ≥ 0.17** (the script relies on restic's exit codes to tell "no repository" from other errors). See [Installing restic](#installing-restic).
* root (to read every file in the source with ownership/ACLs intact, and to read the secret files)
* Optional: `mail` + a working MTA for email (e.g. `mailutils` + postfix as a relay); `curl` for `HEALTHCHECK_URL`
* Optional: systemd (timer, automount recovery); cron works too

Quick start
-----------

```bash
git clone https://github.com/upmcplanetracker/multi-target-restic-backup.git
cd multi-target-restic-backup
sudo ./install.sh --time 03:00          # script, config template, systemd units, logrotate

# Local repo password -- and keep a copy OFF this machine (password manager):
openssl rand -base64 32 | sudo tee /etc/restic/local.pass >/dev/null
sudo chmod 600 /etc/restic/local.pass

sudo nano /etc/restic-backup.env        # set BACKUP_SOURCE, LOCAL_REPO, ...; start with ENABLED_TARGETS=""
sudo restic-backup.sh --validate        # checks config, secrets, mounts, repo access; backs up/creates nothing
sudo systemctl start restic-backup.service && sudo tail -n 40 /var/log/restic-backup.log
sudo systemctl enable --now restic-backup.timer
```

Then add targets one at a time, running `--validate` after each.

`install.sh` options: `--time HH:MM` (default: keep the installed schedule, 03:00 on first install), `--enable` (enable the timer immediately), `--no-systemd`, `--config PATH`. It never overwrites an existing config, so re-running it is how you upgrade the script. Files it replaces that you changed (units, logrotate, the previous script) are first saved to `/var/backups/restic-backup-install/<timestamp>/`; prefer drop-ins in `restic-backup.service.d/` for local unit changes.

Configuration
-------------

Everything lives in one file, `/etc/restic-backup.env` by default (or pass a path as the argument, or set `RESTIC_BACKUP_CONFIG`). [`.env.example`](.env.example) documents every setting; [`examples/configs/`](examples/configs/) has a complete four-target example with NFS automounts.

The file is sourced by bash as root, so it is real shell: arrays and `$(hostname)` work. The script refuses to load it — or any password/credentials file — unless it is owned by root, not group/other-writable, and not a symlink. The config and `ENV_FILE`s must have Unix line endings (a file saved on Windows is refused). Numbers are plain decimals (`8`, not `08`); `BACKUP_SOURCE` and mount points must be absolute paths.

### Core settings

| Variable | Default | Description |
|---|---|---|
| `BACKUP_SOURCE` | *required* | Path, or bash array of paths: `BACKUP_SOURCE=(/home /etc)` |
| `LOCAL_REPO` | *required* | Local restic repository |
| `LOCAL_PASSWORD_FILE` | *required* | Its password |
| `LOCAL_MOUNTPOINT` | — | If set, refuse to run unless it's really mounted (use when the repo is on its own disk) |
| `LOCAL_TMP` | `/tmp` | restic temp space |
| `EXCLUDE_FILE` | — | restic exclude patterns |
| `ONE_FILE_SYSTEM` | `yes` | `--one-file-system` |
| `BACKUP_EXTRA_ARGS` | — | Array of extra `restic backup` flags (`--dry-run` and `--host` are refused) |
| `REQUIRED_MOUNTS` | — | Array of mount points the source data lives on; the backup is refused unless all are really mounted |
| `export RESTIC_COMPRESSION=max` etc. | — | Variables for restic itself (also `RESTIC_PACK_SIZE`, `GOMAXPROCS`, ...) need `export`, or restic never sees them |
| `RESTIC_TAG` / `RESTIC_HOST` | `daily` / `uname -n` | Snapshot tag and host; retention and copies are scoped to these. Set `RESTIC_HOST` explicitly if the hostname can change (containers, reinstalls) |
| `KEEP_DAILY` `KEEP_WEEKLY` `KEEP_MONTHLY` `KEEP_YEARLY` | `7` `0` `0` `0` | Retention; `0` = off for that tier, all `0` = never forget/prune |
| `AUTO_INIT` | `yes` | Create a repo when restic reports none exists. `no` = report instead |
| `SHRINK_GUARD_PERCENT` | `50` | If the new snapshot has this % fewer files than the last normal one (a nested mount went away, a share half-mounted), retention is skipped on every repo, with a warning each run, until the files are back or you run `restic-backup.sh --accept-shrink`. `0` = off |
| `RESTORE_TEST_FILE` | — | A small, rarely-changing file inside `BACKUP_SOURCE`. After each copy it is read back (`restic dump`) from every target's latest snapshot and compared with the local repo's — proves the target and its password actually restore. Per target: `TARGET_<NAME>_RESTORE_TEST=no` to skip |
| `LOCAL_RETENTION_WAITS_FOR_TARGETS` | `yes` | Skip local `forget --prune` in a run where any target failed, so a target that is down longer than the local retention window still gets every snapshot when it comes back. `no` = always prune |
| `RETRY_LOCK` | `10m` | How long to wait for another process's repository lock |
| `CHECK_READ_DATA_SUBSET` | — | e.g. `5%`: also verify that share of the local repo's data each run |
| `VERIFY_EVERY_DAYS` | `0` (off) | e.g. `7`: read part of the data back from every repository, each one this often and one per run. See [Verifying the data](#verifying-the-data) |
| `VERIFY_PARTS` / `VERIFY_TIMEOUT` | `52` / `14400` | Each verification reads 1/52 of the data, the next part every time, and stops after 4 hours (a warning) |
| `STATE_DIR` | `/var/lib/restic-backup` | A few small files that let a run notice that the previous one was killed, that a known repository vanished, that files are missing, or that `BACKUP_SOURCE` changed. Must survive reboots / container restarts (use a volume) |
| `LOG_FILE` / `LOCK_FILE` | `/var/log/restic-backup.log` / `/run/restic-backup.lock` | |

### Targets

`ENABLED_TARGETS="nas offsite"` (or a bash array) lists targets in run order; each needs a `TARGET_<NAME>_*` block (name uppercased).

| Variable | Types | Description |
|---|---|---|
| `TARGET_<NAME>_TYPE` | all | `path`, `s3` or `url` |
| `TARGET_<NAME>_REPO` | all | Repository (path, `s3:...` URL, `sftp:...`, `rest:...`, ...) |
| `TARGET_<NAME>_PASSWORD_FILE` | all | Its password (can differ per target) |
| `TARGET_<NAME>_KEEP_*` | all | Per-target retention override, e.g. keep 12 monthlies offsite only |
| `TARGET_<NAME>_CHECK` | all | `yes` = `restic check` this target after copying |
| `TARGET_<NAME>_TIMEOUT` | all | Seconds before a restic command for this target is stopped (default `0` = never), so a server that dies in mid-copy can't keep the targets after it from running. Allow for the largest copy; a stopped one is continued next run |
| `TARGET_<NAME>_RESTORE_TEST` | all | `no` = skip the `RESTORE_TEST_FILE` read-back for this target (default `yes`) |
| `TARGET_<NAME>_VERIFY` | all | `no` = leave this target out of `VERIFY_EVERY_DAYS` (default `yes`) |
| `TARGET_<NAME>_MOUNTPOINT` | path | Refuse unless really mounted; `REPO` must be inside it |
| `TARGET_<NAME>_MOUNT_FSTYPE` | path | Also require this type, e.g. `nfs,nfs4` or `cifs` |
| `TARGET_<NAME>_AUTOMOUNT_RECOVER` | path | `yes` = bring a dead systemd automount back (see below) |
| `TARGET_<NAME>_ENV_FILE` | s3 (required), url | Credentials file (`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` for s3; whatever the backend needs for url). `export` optional. Loaded only for that target. |

New target repositories are created with the local repo's chunker parameters (`--copy-chunker-params`), which keeps `restic copy` deduplication optimal.

### Verifying the data

`restic check` looks at the structure of a repository, not at the data in it, so a disk that slowly corrupts files goes unnoticed until you restore. With `VERIFY_EVERY_DAYS=7` every repository is due once a week: the local one and each target, one per run, after everything else is done. It gets a `restic check` that also reads 1/52 of its data, so all of it has been read after a year. Bad data is a failure and is reported like any other.

This downloads from cloud targets. 1/52 of 1 TB is about 20 GB a week, so check what your provider charges for that. `TARGET_<NAME>_VERIFY=no` leaves a target out.

### Changing `BACKUP_SOURCE`

restic keeps the snapshots of every *set of source paths* as a separate history, and retention applies to each on its own. After you add or remove a path, the new set starts a new history, and the newest `KEEP_*` snapshots of the old set are never removed: a directory you dropped to save space still takes that space on every repository, paid storage included. The run after the change warns about it, once. (Excluding something with `EXCLUDE_FILE` doesn't have this effect.)

When you no longer need the old set, delete its snapshots by ID, **in the local repo first** (one that is still there is copied to the targets again), then in each target:

```bash
sudo restic -r <REPO> --password-file <FILE> snapshots --group-by paths   # find the old set's IDs
sudo restic -r <REPO> --password-file <FILE> forget --prune <ID> <ID> ...
```

Don't select them with `--path`: it also matches every newer set that contains that path.

### Notifications

| Variable | Default | Description |
|---|---|---|
| `MAIL_TO` | — | Email recipient (needs `mail`); empty = no email |
| `MAIL_SUBJECT_TAG` | `[restic-backup <host>]` | Subject prefix |
| `MAIL_ON_WARNING` / `MAIL_ON_SUCCESS` | `yes` / `no` | Failures are always emailed |
| `HEALTHCHECK_URL` | — | Pinged at `/start`, on success, and at `/fail` — also catches runs that never happen. A query string is kept after the suffix (`.../uuid/fail?rid=1`) |
| `NOTIFY_CMD` | — | Run after every run with `RB_STATUS`, `RB_SUBJECT`, `RB_HOST` set and the report on stdin |
| `NOTIFY_TIMEOUT` | `120` | Seconds before `mail` or `NOTIFY_CMD` is killed, so a hung MTA/webhook can't hang the run |

How a run works
---------------

1. **Preflight** — config, permissions, restic version, mounts, lock. Anything wrong here means nothing can run: you're notified and it stops. That includes a config that fails to load (a typo, a failing command, a syntax error): the settings above the error still apply, so the failure is emailed/pinged.
2. **Snapshot sanity** (read-only) — if the newest existing snapshot is newer than the system clock (booted before NTP sync, dead RTC battery), retention is skipped on every repository this run, because `forget` would delete the snapshot being taken. If the tag only has snapshots under another hostname, you get a warning (see `RESTIC_HOST`).
3. **Local backup.** Refused if a source is an empty directory (almost always an unmounted disk or share). If the new snapshot has far fewer files than the last normal one (`SHRINK_GUARD_PERCENT`), retention is skipped on every repo until they are back. If the backup fails because the disk is full, local retention still runs, to free space for the next run.
4. **Each target, in order:** check that its mount is there and responds (and recover it if configured) or load its credentials → open the repo (initialize only if restic says none exists) → `restic copy` (only the snapshots this target's retention would keep) → retention → optional restore test (`RESTORE_TEST_FILE`) → optional check. A failure skips the rest of *that* target only.
5. **Local retention** (`forget --prune`) — after the targets, and skipped if the local backup or (with `LOCAL_RETENTION_WAITS_FOR_TARGETS=yes`) any target failed.
6. **`restic check`** of the local repo, then the [verification](#verifying-the-data) of one repository, if one is due.
7. **One report.** Failure if any step failed; warning if a step warned (e.g. the backup finished but some files couldn't be read — restic exit 3; retention still runs); otherwise success. Skipped steps are listed but don't count as failures. All warnings and errors of the run are at the top, the last log lines at the end.

Exit status: `0` success or warnings only, `1` failure, `128+N` if stopped by signal N (`143` for SIGTERM from systemd). `--validate` exits `1` if it found problems, `--status` if the last run failed or a repository can't be read; bad command-line options exit `2`.

### Interrupted runs, retries and repository creation

* restic's backup, copy and prune are crash-safe: after a power loss, `SIGKILL` or container restart, the next run simply redoes the work (deduplicated, so it's cheap). Stale restic locks left by a killed run are removed automatically (`restic unlock`, which only removes locks whose process is gone or that are older than 30 minutes).
* A run that is killed outright can't report anything; the next one does (as a warning). When stopped with SIGTERM — also if only the script gets it, as with `docker stop` — restic is stopped too and the interruption is reported right away. Allow the container a stop timeout of about 5 minutes if your mail server can be slow.
* A repository is only created when restic reports none exists — and even then not if one was there on an earlier run (wrong disk, emptied bucket), not if the directory already has content (an interrupted `init`, a deleted `config`, a wrong path), not if the target's mount vanished since it was checked, and not if a remote backend's "not found" doesn't repeat a few seconds later. A new `path` target repo created on the root filesystem without a `MOUNTPOINT` (an unplugged USB disk) is reported as a warning.
* Retention day/week boundaries use the machine's local time zone. Keep `TZ` stable (set it explicitly in containers); log lines carry the UTC offset.

### Mount recovery (`AUTOMOUNT_RECOVER=yes`)

Systemd automounts nested under another mount (e.g. NFS shares mounted under `/mnt/data`) are stopped when the parent is unmounted and are **not** restarted when it's mounted again — the share directories then sit there empty, and a naive script would happily create a fresh repository in them. With recovery enabled, the script starts the path's `.automount` unit, triggers it (time-limited, retried), falls back to starting the `.mount` unit, and only proceeds if a real mount of the expected type appears. Works for fstab `x-systemd.automount` entries and hand-written units alike. `install.sh` also adds a drop-in so the service pulls those automounts in before it starts.

Scheduling
----------

**systemd** (installed by `install.sh`): [`examples/systemd/`](examples/systemd/) has the service, timer, the automount drop-in, and an optional [`hardening.conf`](examples/systemd/restic-backup.service.d/hardening.conf). The service is ordered after `time-sync.target`; to make a catch-up run right after boot actually wait for NTP, enable `systemd-time-wait-sync.service`. If you enable sandboxing, read the comments in that file: under `ProtectSystem=strict`, postfix can't queue mail and restic can't write its cache unless the right paths are allowed — and both fail quietly.

Don't use `ConditionPathIsMountPoint=` for the backup disk: if the condition fails, systemd skips the run silently and you're never told. Set `LOCAL_MOUNTPOINT` instead; the script checks it and notifies you.

**cron**: `0 3 * * * /usr/local/sbin/restic-backup.sh >/dev/null 2>&1`

Logs go to `LOG_FILE`; rotate them with logrotate ([`examples/logrotate.conf`](examples/logrotate.conf), installed by `install.sh`).

Is it working?
--------------

`sudo restic-backup.sh --status` shows how the last run went and asks every repository for its snapshots. It changes nothing.

```
Last run: 2026-12-30 03:00 (9 hours ago, took 24 minutes): FAILED (1 of 7 steps)
  target offsite: FAILED
  local retention: SKIPPED (a target failed)

Repository       Newest snapshot   Age          Snapshots  Data verified
local            2026-12-30 03:00  9 hours      14         2 days ago
nas              2026-12-30 03:00  9 hours      14         5 days ago
offsite          2026-12-28 03:00  2 days       21         6 days ago
```

Restoring & disaster recovery
-----------------------------

See **[RESTORE.md](RESTORE.md)** — restoring files, and rebuilding a machine from nothing but the offsite copy.

The one thing this script can't do for you: **keep your repository passwords and cloud credentials somewhere other than the machine being backed up.** Without them, every copy is unreadable.

Installing restic
-----------------

Distribution packages are often older than 0.17 (Ubuntu 24.04 ships 0.16, Debian 12 ships 0.14). Check with `restic version`. To get a current release:

```bash
# Official static binary (any distro):
V=0.20.0
curl -fsSLO "https://github.com/restic/restic/releases/download/v$V/{restic_${V}_linux_amd64.bz2,SHA256SUMS}"
sha256sum -c --ignore-missing SHA256SUMS \
  && bunzip2 "restic_${V}_linux_amd64.bz2" \
  && sudo install -m 755 "restic_${V}_linux_amd64" /usr/local/bin/restic
# Afterwards, upgrade in place with:
sudo restic self-update
```

(Pick the latest release from <https://github.com/restic/restic/releases>.)

Security
--------

* The config and every target `ENV_FILE` are executed by bash as root; password files hold the keys to your data. All of them must be regular files (not symlinks), owned by root, and not group/other-writable, or the script refuses to use them. World-readable secrets get a warning.
* Credentials are loaded only inside the subshell for the target that needs them.
* `LOCK_FILE` is refused if it's a symlink (it's opened for writing as root).

See [SECURITY.md](SECURITY.md) to report a vulnerability.

Troubleshooting
---------------

* **Start with `sudo restic-backup.sh --validate`.** It reports every config, permission, mount and repository problem without backing up or creating anything.
* **"is group- or other-writable" / "not owned by root" / "is a symlink"** — run the `chown`/`chmod` in the message.
* **"wrong password for ..."** — the password file doesn't match that repository. Nothing was changed.
* **"refusing to touch ... its mount is not available"** — the share isn't mounted (or isn't the expected `MOUNT_FSTYPE`). Check `findmnt <mountpoint>`; consider `AUTOMOUNT_RECOVER=yes`.
* **"restic X is too old"** — see [Installing restic](#installing-restic).
* **No email** — test `echo test | mail -s test you@example.com` on its own first. Under systemd sandboxing, see `hardening.conf`.
* **"did not load cleanly"** — the listed config line failed. Nothing was backed up. Run `bash -n /etc/restic-backup.env` for syntax errors.
* **"snapshot X has N files, the last normal one had M"** — check that every source (and anything mounted inside one) is really there. Retention resumes when the files are back. If they were deleted on purpose, run `sudo restic-backup.sh --accept-shrink` once.
* **"... does not respond"** — it is mounted, but its server doesn't answer. Raise `MOUNT_TRIGGER_TIMEOUT` (30 s) if it is only slow, e.g. disks spinning up.
* **"restore test FAILED"** — the target can't give back `RESTORE_TEST_FILE` as the local repo has it: wrong password file, damaged repo, or someone else's snapshots under your tag/host. Run `restic -r <REPO> check` and a manual restore.
* **"... set in the environment or main config -- every target sees them"** — move cloud credentials into the target's `ENV_FILE` (check `systemctl cat restic-backup` for `Environment=` lines).
* **"another backup run is already in progress"** — a run is still going (check `systemctl status restic-backup`), or one is hung on an unreachable NFS server; the systemd unit's `TimeoutStartSec` ends those.
* **"backup source ... is an empty directory (unmounted?)"** — mount it, or remove it from `BACKUP_SOURCE`. Nothing was backed up and no retention ran.
* **"the newest snapshot (...) is newer than the system clock"** — fix the clock (`timedatectl`). If the clock was right and that snapshot's time is wrong, `restic forget <id>` it. Retention resumes on the next run.
* **"snapshots only for host(s) X, none for RESTIC_HOST=Y"** — the hostname changed. Set `RESTIC_HOST=X` in the config to continue the old history. Expected once if several machines deliberately share one local repo.
* **"exists and is not empty, but restic finds no repository config in it"** — look inside: a half-finished `init` (delete the directory), or the wrong `REPO` path.
* **"there was a repository at ... on an earlier run and now there is none"** — check that the right disk or bucket is there. If you removed the repository on purpose, delete its line from `/var/lib/restic-backup/known-repos`.
* **"BACKUP_SOURCE changed"** — see [Changing `BACKUP_SOURCE`](#changing-backup_source). Said once; nothing is wrong with the backup.
* **"sets RESTIC_... without 'export'"** — write `export RESTIC_...=...`, or fix the name if you meant `RESTIC_TAG`, `RESTIC_HOST` or `RESTIC_BIN`.
* **"... is not a setting (misspelled?)"** — fix the name. If it is a helper variable of your own, give it a name without a reserved prefix (`KEEP_`, `LOCAL_`, `TARGET_`, ...).
* **"the previous run (started ...) was killed before it could report"** — look for an out-of-memory kill, power loss or container restart at that time (`journalctl -k`). If that was the systemd timeout, raise `TimeoutStartSec`.
* **"local retention: SKIPPED (a target failed)"** — by design (`LOCAL_RETENTION_WAITS_FOR_TARGETS`); the local repo grows until the target is fixed.

Upgrading from v1
-----------------

v1 configs keep working, with these changes (details in [CHANGELOG.md](CHANGELOG.md)):

* A `path` target whose `TARGET_<NAME>_MOUNTPOINT` isn't mounted now **fails** instead of logging a warning and carrying on — carrying on could create a new repository on the local disk.
* restic ≥ 0.17 is required.
* `EXCLUDE_FILE` and `LOCAL_TMP` are now optional; the default lock file is `/run/restic-backup.lock` (same place as `/var/run` on modern systems).
* Copies and retention are scoped to `RESTIC_HOST` as well as `RESTIC_TAG`.
* Email subjects include the hostname by default (`MAIL_SUBJECT_TAG`).

### Upgrading to 2.3

No config changes are required. After a shrink warning, retention now stays on hold (with a warning every run) until the files are back; if you deleted them on purpose, run `sudo restic-backup.sh --accept-shrink` once.

### Upgrading to 2.2

Re-run `sudo ./install.sh`: the service unit gains `StateDirectory=` and `TimeoutStopSec=`. (If you only copy the script and use `ProtectSystem=strict`, every run warns that `STATE_DIR` isn't writable.) Runs may now be refused or warn where they used to look fine:

* **Refused:** a source that is a symlink, a relative `LOCAL_REPO`, two uses of the same repository, `--dry-run` / `--host` in `BACKUP_EXTRA_ARGS`, `exit` or a failing `source` in the config, and a repository that existed earlier but is gone.
* **Warning:** unknown setting names (retention waits if it is a `KEEP_*`), an unwritable `LOG_FILE`, `MAIL_TO` without a `mail` command, `--quiet` / `--json` in `BACKUP_EXTRA_ARGS` (they blind the shrink guard).
* Repositories and `LOCAL_TMP` inside a source are now excluded automatically. If they were being backed up, the first run may trip `SHRINK_GUARD_PERCENT`; `--accept-shrink` clears it.

### Upgrading to 2.1

No config changes are required. `SHRINK_GUARD_PERCENT` (on by default) and `RESTORE_TEST_FILE` (off until set) are new. Behaviour changes worth knowing (details in [CHANGELOG.md](CHANGELOG.md)):

* Local retention now runs after the targets and is skipped in runs where a target failed (`LOCAL_RETENTION_WAITS_FOR_TARGETS=no` restores the old behaviour). Reports list it as its own step, so step counts in email subjects go up by one.
* An empty source directory fails the local backup; relative `BACKUP_SOURCE` paths, numbers with leading zeros (`08`) and CRLF config files are refused at startup.
* `RESTIC_HOST` defaults to `uname -n` (the same value `hostname` printed).

Tests
-----

`sudo tests/run-tests.sh` runs the real script against real restic in temporary directories and tmpfs mounts (about 80 scenarios: unmounted and wrong-type mounts, wrong passwords, missing repos, credential isolation between targets, exit-3 warnings, retention overrides, signals, locks, `--validate`, empty sources, clock skew, hostname changes, stale locks, CRLF configs, hung notifiers, broken configs, shrinking snapshots, restore read-back, ...). CI runs shellcheck, the tests on the oldest supported and a current restic, on Ubuntu 24.04 and on 26.04 (Rust coreutils), and `install.sh` under systemd.

License
-------

[MIT](LICENSE)

## Hobby project

I'm a hobbyist. This isn't meant for sale, and I never intend to make money from this repository. No thanks needed: I'm not doing this for attention.
