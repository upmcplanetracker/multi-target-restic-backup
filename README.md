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

`install.sh` options: `--time HH:MM`, `--enable` (enable the timer immediately), `--no-systemd`, `--config PATH`. It never overwrites an existing config, so re-running it is how you upgrade the script.

Configuration
-------------

Everything lives in one file, `/etc/restic-backup.env` by default (or pass a path as the argument, or set `RESTIC_BACKUP_CONFIG`). [`.env.example`](.env.example) documents every setting; [`examples/configs/`](examples/configs/) has a complete four-target example with NFS automounts.

The file is sourced by bash as root, so it is real shell: arrays and `$(hostname)` work. The script refuses to load it — or any password/credentials file — unless it is owned by root, not group/other-writable, and not a symlink.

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
| `BACKUP_EXTRA_ARGS` | — | Array of extra `restic backup` flags |
| `RESTIC_TAG` / `RESTIC_HOST` | `daily` / hostname | Snapshot tag and host; retention and copies are scoped to these |
| `KEEP_DAILY` `KEEP_WEEKLY` `KEEP_MONTHLY` `KEEP_YEARLY` | `7` `0` `0` `0` | Retention; `0` = off for that tier, all `0` = never forget/prune |
| `AUTO_INIT` | `yes` | Create a repo when restic reports none exists. `no` = report instead |
| `RETRY_LOCK` | `10m` | How long to wait for another process's repository lock |
| `CHECK_READ_DATA_SUBSET` | — | e.g. `5%`: also verify that share of the local repo's data each run |
| `LOG_FILE` / `LOCK_FILE` | `/var/log/restic-backup.log` / `/run/restic-backup.lock` | |

### Targets

`ENABLED_TARGETS="nas offsite"` lists targets in run order; each needs a `TARGET_<NAME>_*` block (name uppercased).

| Variable | Types | Description |
|---|---|---|
| `TARGET_<NAME>_TYPE` | all | `path`, `s3` or `url` |
| `TARGET_<NAME>_REPO` | all | Repository (path, `s3:...` URL, `sftp:...`, `rest:...`, ...) |
| `TARGET_<NAME>_PASSWORD_FILE` | all | Its password (can differ per target) |
| `TARGET_<NAME>_KEEP_*` | all | Per-target retention override, e.g. keep 12 monthlies offsite only |
| `TARGET_<NAME>_CHECK` | all | `yes` = `restic check` this target after copying |
| `TARGET_<NAME>_MOUNTPOINT` | path | Refuse unless really mounted; `REPO` must be inside it |
| `TARGET_<NAME>_MOUNT_FSTYPE` | path | Also require this type, e.g. `nfs,nfs4` or `cifs` |
| `TARGET_<NAME>_AUTOMOUNT_RECOVER` | path | `yes` = bring a dead systemd automount back (see below) |
| `TARGET_<NAME>_ENV_FILE` | s3 (required), url | Credentials file (`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` for s3; whatever the backend needs for url). `export` optional. Loaded only for that target. |

New target repositories are created with the local repo's chunker parameters (`--copy-chunker-params`), which keeps `restic copy` deduplication optimal.

### Notifications

| Variable | Default | Description |
|---|---|---|
| `MAIL_TO` | — | Email recipient (needs `mail`); empty = no email |
| `MAIL_SUBJECT_TAG` | `[restic-backup <host>]` | Subject prefix |
| `MAIL_ON_WARNING` / `MAIL_ON_SUCCESS` | `yes` / `no` | Failures are always emailed |
| `HEALTHCHECK_URL` | — | Pinged at `/start`, on success, and at `/fail` — also catches runs that never happen |
| `NOTIFY_CMD` | — | Run after every run with `RB_STATUS`, `RB_SUBJECT`, `RB_HOST` set and the report on stdin |

How a run works
---------------

1. **Preflight** — config, permissions, restic version, mounts, lock. Anything wrong here means nothing can run: you're notified and it stops.
2. **Local backup**, then retention (`forget --prune`) on the local repo.
3. **Each target, in order:** check its mount (and recover it if configured) or load its credentials → open the repo (initialize only if restic says none exists) → `restic copy` → retention → optional check. A failure skips the rest of *that* target only.
4. **`restic check`** of the local repo.
5. **One report.** Failure if any step failed; warning if a step warned (e.g. the backup finished but some files couldn't be read — restic exit 3; retention still runs); otherwise success.

Exit status: `0` success or warnings only, `1` failure. `--validate` exits `1` if it found problems.

### Mount recovery (`AUTOMOUNT_RECOVER=yes`)

Systemd automounts nested under another mount (e.g. NFS shares mounted under `/mnt/data`) are stopped when the parent is unmounted and are **not** restarted when it's mounted again — the share directories then sit there empty, and a naive script would happily create a fresh repository in them. With recovery enabled, the script starts the path's `.automount` unit, triggers it (time-limited, retried), falls back to starting the `.mount` unit, and only proceeds if a real mount of the expected type appears. Works for fstab `x-systemd.automount` entries and hand-written units alike. `install.sh` also adds a drop-in so the service pulls those automounts in before it starts.

Scheduling
----------

**systemd** (installed by `install.sh`): [`examples/systemd/`](examples/systemd/) has the service, timer, the automount drop-in, and an optional [`hardening.conf`](examples/systemd/restic-backup.service.d/hardening.conf). If you enable sandboxing, read the comments in that file: under `ProtectSystem=strict`, postfix can't queue mail and restic can't write its cache unless the right paths are allowed — and both fail quietly.

Don't use `ConditionPathIsMountPoint=` for the backup disk: if the condition fails, systemd skips the run silently and you're never told. Set `LOCAL_MOUNTPOINT` instead; the script checks it and notifies you.

**cron**: `0 3 * * * /usr/local/sbin/restic-backup.sh >/dev/null 2>&1`

Logs go to `LOG_FILE`; rotate them with logrotate ([`examples/logrotate.conf`](examples/logrotate.conf), installed by `install.sh`).

Restoring & disaster recovery
-----------------------------

See **[RESTORE.md](RESTORE.md)** — restoring files, and rebuilding a machine from nothing but the offsite copy.

The one thing this script can't do for you: **keep your repository passwords and cloud credentials somewhere other than the machine being backed up.** Without them, every copy is unreadable.

Installing restic
-----------------

Distribution packages are often older than 0.17 (Ubuntu 24.04 ships 0.16, Debian 12 ships 0.14). Check with `restic version`. To get a current release:

```bash
# Official static binary (any distro):
curl -fsSLO https://github.com/restic/restic/releases/download/v0.17.3/restic_0.17.3_linux_amd64.bz2
bunzip2 restic_0.17.3_linux_amd64.bz2
sudo install -m 755 restic_0.17.3_linux_amd64 /usr/local/bin/restic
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
* **"another backup run is already in progress"** — a run is still going (check `systemctl status restic-backup`), or one is hung on an unreachable NFS server; the systemd unit's `TimeoutStartSec` ends those.

Upgrading from v1
-----------------

v1 configs keep working, with these changes (details in [CHANGELOG.md](CHANGELOG.md)):

* A `path` target whose `TARGET_<NAME>_MOUNTPOINT` isn't mounted now **fails** instead of logging a warning and carrying on — carrying on could create a new repository on the local disk.
* restic ≥ 0.17 is required.
* `EXCLUDE_FILE` and `LOCAL_TMP` are now optional; the default lock file is `/run/restic-backup.lock` (same place as `/var/run` on modern systems).
* Copies and retention are scoped to `RESTIC_HOST` as well as `RESTIC_TAG`.
* Email subjects include the hostname by default (`MAIL_SUBJECT_TAG`).

Tests
-----

`sudo tests/run-tests.sh` runs the real script against real restic in temporary directories and tmpfs mounts (22 scenarios: unmounted and wrong-type mounts, wrong passwords, missing repos, credential isolation between targets, exit-3 warnings, retention overrides, signals, locks, `--validate`, ...). CI runs shellcheck and the tests on the oldest supported restic.

License
-------

[MIT](LICENSE)
