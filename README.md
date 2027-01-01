Multi-Target Restic Backup
==========================

A single-file, config-driven [restic](https://restic.net/) backup script for Linux servers. It backs up to a **local** repository, then copies the snapshots to any number of **targets** — a NAS or another machine over NFS/CIFS, a USB disk, Backblaze B2 / S3, or any other restic backend — and tells you exactly what happened.

> **AI warning:** I used Claude heavily to make this. It runs as root, so read it before you run it.

```
  /home, /etc, ...  ──backup──▶  local repo  ──copy──▶  NAS (NFS)
                                     │        ──copy──▶  Backblaze B2 / S3
                                     │        ──copy──▶  other server, sftp, rest-server, ...
                                     └── retention + check
```

Why this exists
---------------

Simple restic wrappers tend to have one destination, abort the whole run on the first error, or fail in ways that quietly do damage. This one follows a few rules ([details](docs/CONFIGURATION.md#rules-it-follows)):

* **Targets are independent.** NAS offline tonight? The local backup and the cloud copy still run.
* **It never "fixes" a problem by creating a new repository.** A wrong password, an unreachable bucket or a network error is reported as an error.
* **An unmounted share is never mistaken for a backup destination**, and dead automounts can be recovered.
* **Nothing that looks like an outage prunes real snapshots:** an empty source, missing files or a wrong clock put retention on hold.
* **Every run reports exactly once** (success, warning or failure) by email, healthchecks.io-style ping or any command you like.
* **Adding a target is config, not code.**

It is **not** a general backup manager: one local repo per config, Linux + bash, run as root. For multiple profiles, Windows/macOS or a GUI, look at [resticprofile](https://github.com/creativeprojects/resticprofile), [autorestic](https://github.com/cupcakearmy/autorestic) or [Backrest](https://github.com/garethgeorge/backrest).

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

Then add targets one at a time, running `--validate` after each. Re-running `install.sh` upgrades the script and never overwrites your config.

Documentation
-------------

* **[docs/CONFIGURATION.md](docs/CONFIGURATION.md)**: [every setting](docs/CONFIGURATION.md#configuration), [adding targets](docs/CONFIGURATION.md#targets), [changing `BACKUP_SOURCE`](docs/CONFIGURATION.md#changing-backup_source), [systemd or cron](docs/CONFIGURATION.md#scheduling), [troubleshooting](docs/CONFIGURATION.md#troubleshooting), [upgrading](docs/CONFIGURATION.md#upgrading-from-v1)
* **[RESTORE.md](RESTORE.md)**: restoring files, and rebuilding a machine from nothing but the offsite copy
* **[examples/configs/](examples/configs/)**: a complete four-target setup with NFS automounts
* **[CHANGELOG.md](CHANGELOG.md)** and **[SECURITY.md](SECURITY.md)** (reporting a vulnerability)

**Keep your repository passwords and cloud credentials somewhere other than the machine being backed up.** Without them, every copy is unreadable.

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

License
-------

[MIT](LICENSE)

## Hobby project

I'm a hobbyist. This isn't meant for sale, and I never intend to make money from this repository. No thanks needed: I'm not doing this for attention.
