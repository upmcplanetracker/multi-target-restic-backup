# Changelog

## 2.4.0

No breaking changes. Without new settings, a run does what it did before.

### Added
- **Verification of the data in every repository** (`VERIFY_EVERY_DAYS`, off by default). `restic check` only looks at the structure; this also reads part of the data back, from the targets too. One repository per run, each at most every `VERIFY_EVERY_DAYS` days, another part of the data each time. `VERIFY_PARTS`, `VERIFY_TIMEOUT` and `TARGET_<NAME>_VERIFY` control how much, how long and where.
- **`--status`** shows the result of the last run and, for each repository, its newest snapshot, its age and when its data was last verified.

### Changed
- "Stopped by the time limit" is logged as a warning. The step it stopped still fails.

## 2.3.6

No breaking changes, and the script works as before. Trivy now scans the repository on every change and once a week.

## 2.3.5

No breaking changes. Reports have a new section at the top; adjust `NOTIFY_CMD` if it picks lines by position.

### Fixed
- **A report could say "preflight: WARNING" without saying why.** It ends with the last 60 log lines (40 for an interrupted run), and preflight warnings are logged first, so restic's output pushed them out. Reports now start with all warnings and errors of the run.

## 2.3.4

No breaking changes. Two new warnings may show up; both mean something was silently not as configured.

### Fixed
- **Data of a removed source stayed on every repository for good, and nothing said so.** restic applies retention to each set of source paths separately, so after `BACKUP_SOURCE` changes, the newest `KEEP_*` snapshots of the old set are never removed. The first run after a change now warns, once, and the README says how to delete them. Nothing is deleted for you.
- **`RESTIC_COMPRESSION=max` (or any other variable for restic) in the config had no effect without `export`.** Now a warning. It also catches misspellings such as `RESTIC_HOSTNAME`.

### Documentation
- `RESTIC_BIN` was not in `.env.example`.
- The restic install example verifies the download's checksum and uses a current version.

## 2.3.3

No breaking changes.

### Security
- `HEALTHCHECK_URL` is no longer an argument of `curl`, where any local user could read it with `ps` during a ping. Whoever knows it can report this machine as healthy.

### Fixed
- Removed 12 Python packages (`.whl`, 3.4 MB) that 2.3.2 added to the repository by mistake. Nothing used them.

## 2.3.2

No breaking changes. Both leaks were reproduced on 2.3.1 and share a regression test.

### Security
- **A password in a repository URL was written to the log and every report** (`TARGET_X_REPO=rest:https://user:password@host/...`): mail, `NOTIFY_CMD` and the healthcheck server got it. It is now shown as `***`. If you use such a URL, change that password, clean `LOG_FILE` and its rotated copies, and set `RESTIC_REST_USERNAME` / `RESTIC_REST_PASSWORD` in the target's `ENV_FILE` instead: a URL is also visible in the process list.
- **A failed ping logged the full `HEALTHCHECK_URL`**, and whoever knows it can report this machine as healthy. Only the server is shown now.

### Fixed
- The warning for "targets defined but `ENABLED_TARGETS` never set" could be lost to a race (`grep -q` in a pipe).

## 2.3.1

Both faults are in 2.3.0; each has a regression test that fails there.

### Fixed -- silent data loss
- **During a shrink-guard hold, a run whose backup failed still pruned the targets.** With no new file count to compare, the hold was not applied, so the snapshots it protects could be deleted. The saved hold now applies until a run finds the files back.

### Fixed -- failing work
- **A full local disk still stayed full if `LOCAL_TMP` is on it** (as in the four-target example): the copies failed for lack of temp space, and local retention waits for the targets. With less than 1 GiB free there, restic's temp files now go to `/var/tmp` or `/tmp`, and after an out-of-space backup prune repacks no more than there is free space.
- **The data of a backup that ran out of space was never removed** unless retention also had a snapshot to forget, which it usually has not without a new one. It is now pruned right away; no snapshot is touched.

## 2.3.0

Boundary hardening, fourth pass. Every item was reproduced on 2.2.0 and has a
regression test.

**Changed behaviour:** after a shrink warning, retention stays on hold until
the files are back. If you deleted them on purpose, run
`restic-backup.sh --accept-shrink` once. (Before, the second run pruned.)

### Fixed -- silent data loss
- **An outage longer than one night got past the shrink guard.** From the second run on, the parent was as small as the new snapshot: the run said OK, and retention replaced the good snapshots, locally and on every target. The guard now compares with the last normal file count, kept in `STATE_DIR`.
- **Targets defined but `ENABLED_TARGETS` never set** (e.g. misspelled `TARGETS=`): nothing was copied and the run said OK. Now a warning.
- **A report that no notifier took was lost**, e.g. when the network outage that failed the run also stopped the mail. The next run mentions it.

### Fixed -- failing or duplicated work
- **A mounted share whose server is down hung the whole run**, so the targets after it got no copies. Targets, sources and `LOCAL_REPO` must now answer within `MOUNT_TRIGGER_TIMEOUT`.
- **A full local disk stayed full**: retention was skipped after a failed backup, so every later backup failed too. It now runs if the backup failed for lack of space.
- **During a shrink warning, snapshots a target had already pruned were uploaded again.**
- **SIGTERM while the final report was being sent** added a second report saying the finished run was interrupted.
- `install.sh`: `exit` in the config gave a logrotate file without a path, or ended the install half-way.

### Added
- `--accept-shrink`, `TARGET_<NAME>_TIMEOUT`.

## 2.2.0

Boundary hardening, third pass. Every item was reproduced on 2.1.1 and has a
regression test unless marked (review). See "Upgrading to 2.2" in docs/CONFIGURATION.md.

### Fixed -- silent data loss
- **`ENABLED_TARGETS` as a bash array or over several lines used only its first element / line**; the other targets got no copies and the run said OK. Same in `install.sh` (automount drop-in).
- **A source that is a symlink, written with a trailing slash, was "backed up" as the bare link.** Symlink sources are refused.
- **`exit` in the config ended the run with that status** (`exit 0`: nothing backed up, no report); in an `ENV_FILE` the target was reported OK without a copy. Both are errors now.
- **A `source other-file` that failed inside the config was ignored**, so its settings (e.g. `KEEP_*`) fell back to defaults and history was pruned.
- **Misspelled settings were ignored** (`KEEP_WEEKLEY`, `TARGET_NAS_MOUNTPONT`). Now a warning; retention waits if it is a `KEEP_*`.
- **`--dry-run` / `--host` in `BACKUP_EXTRA_ARGS`** gave "successful" runs that saved nothing, or snapshots that copy and retention never see. Refused.
- **A relative `LOCAL_REPO`** was a different, freshly created repository for each working directory. Refused, as are relative `LOCAL_TMP`, `LOG_FILE`, `LOCK_FILE`.
- **A repository that vanished** (wrong disk at the mount point, emptied bucket) was replaced by a new empty one. Repositories are now remembered in `STATE_DIR/known-repos`, and a missing one is an error.
- **The shrink guard could be bypassed**: a run killed after saving a shrunken snapshot left the next run nothing to notice, and `--quiet` / `--json` disabled it silently.
- **Clock check on every repository** right before `forget`, not only on the local one: a future-dated snapshot left on a target could get the newest real one deleted. Timestamps that `date` can't parse are now a warning instead of "clock OK".
- **The same repository as two targets, or as target and `LOCAL_REPO`**, was pruned under two policies. Refused.

### Fixed -- failing or duplicated work
- **A killed `prune` or `check` blocked every later run.** Its exclusive lock made the "does it open?" probe fail (exit 11) before `restic unlock` was reached. The probe takes no lock now.
- **Snapshots a target had already pruned were uploaded and pruned again on every run** when its retention is shorter than the local one. Only what the target's retention would keep is copied.
- **SIGTERM to the script alone** (`docker stop`, `kill`) waited for restic to finish, usually until SIGKILL, with no report. It now stops restic and reports at once.
- **A run killed outright (SIGKILL, OOM, power loss) was never mentioned.** The next run warns about it.
- **A closed stdout** (`restic-backup.sh | head`, dropped SSH session) killed restic in mid-backup.
- **Repositories and `LOCAL_TMP` inside a source were backed up into themselves.** Excluded automatically.
- Any exit the script had not reported yet (e.g. an unbound variable) is reported. (review)
- `RESTIC_REPOSITORY_FILE`, `RESTIC_PASSWORD_COMMAND` etc. left in the environment made every restic call fail. Ignored.

### Fixed -- other
- `chmod 700` was applied to an existing `LOCAL_TMP`; with `/tmp` or `/var/tmp` that breaks the whole system. Only a directory the script creates gets that mode.
- Unwritable `LOG_FILE` and `MAIL_TO` without `mail` were only logged; they now make the result a warning.
- Service unit: `TimeoutStopSec=6min` (the default 90 s could cut off the "interrupted" report) and `StateDirectory=`. (review)
- `install.sh`: an interrupted first install could leave a truncated config that was then kept forever (review); only the first of several `OnCalendar=` lines was kept; a `LOG_FILE` with spaces gave a wrong logrotate config.

### Added
- `REQUIRED_MOUNTS`, `STATE_DIR`.
- CI (shellcheck; tests on restic 0.17.0 and 0.20.0, Ubuntu 24.04 and 26.04; `install.sh` under systemd) and Dependabot for the CI actions.

## 2.1.0

Boundary hardening: inputs, clocks, interrupted runs and installs that could
silently lose snapshots, crash a run, or make every later run fail.

### Fixed -- silent data loss
- **An empty source directory (unmounted disk/share) produced "successful" empty snapshots**; after `KEEP_DAILY` runs, retention had replaced every real snapshot locally and on every target. An empty source directory now fails the local backup (no snapshot, no retention); `--validate` reports it.
- **A clock behind the newest snapshot deleted the new backup immediately** (catch-up run at boot before NTP sync, dead RTC battery): `forget` treated the new snapshot as the oldest. A read-only sanity step now compares the newest snapshot with the clock and skips retention on every repository for that run, with a warning.
- **Retention values with a leading zero (`08`, `09`) were silently dropped** (invalid octal in bash arithmetic, error swallowed), pruning that whole tier. Numbers must now be plain decimals.
- **Local retention ran before the targets**, so a target that was down for longer than the local retention window never received the snapshots pruned meanwhile (permanent gaps, e.g. missing offsite monthlies). Local retention now runs after the targets and, by default, is skipped in runs where a target failed (`LOCAL_RETENTION_WAITS_FOR_TARGETS`).
- **A CRLF (Windows) config gave every value a trailing `\r`**: `LOCAL_REPO` named a non-existent directory and a fresh repository was created next to the real one. CRLF configs and `ENV_FILE`s are refused.
- **`restic init` could run over a directory that has content but no `config`** (interrupted init, deleted config, wrong path), after a mount vanished between the mount check and the init, or after a single transient "not found" from a remote backend. All three now refuse to initialize; a new `path` target repo created on the root filesystem without `MOUNTPOINT` (an unplugged USB disk) is a warning.
- **A missing `hostname` binary left `RESTIC_HOST` empty**, and `copy --host ""` / `forget --host ""` silently matched nothing. The default is now `uname -n`, and an empty host is refused.

### Fixed -- failing or duplicated work after an interrupted run
- **Stale restic locks** left by `SIGKILL`, power loss or a container restart made `forget --prune` fail on every later run until a manual `restic unlock`. Each repository is now unlocked (stale locks only) after it is opened.
- **A hostname change** (rename, reinstall, container restart) silently split the history: host-scoped copy and retention never touched the old snapshots again. The run now warns when the tag has snapshots only under other hostnames.
- **Relative `BACKUP_SOURCE` paths** were recorded relative to the working directory, so cron, systemd and manual runs formed unrelated snapshot groups. Sources must be absolute.
- **A hung `mail` or `NOTIFY_CMD` hung the whole run** until systemd killed it (and the report was lost), and anything a notifier left running in the background held the run lock, blocking the next run. Notifiers are bounded by `NOTIFY_TIMEOUT` and never inherit the lock; neither does the automount trigger (an `ls` stuck on a hard NFS mount).
- **Temporary `restic check` caches** left behind by killed runs accumulated in the restic cache directory; day-old ones are removed at the start of a run.
- `restic check` (local and `TARGET_<NAME>_CHECK`) now honours `RETRY_LOCK`.

### Added
- `RESTORE_TEST_FILE`: after each copy, the file is read back (`restic dump`) from every target's latest snapshot and compared with the local repo's copy (`TARGET_<NAME>_RESTORE_TEST=no` to skip a target). Catches a wrong password file, a damaged target, or foreign snapshots under your tag/host before you need a restore.
- `SHRINK_GUARD_PERCENT` (default 50): if the new snapshot has that many percent fewer files than its parent (a nested mount went away, a half-mounted share), retention is skipped on every repository for that run, with a warning. The empty-directory check only caught a fully empty source.

### Fixed -- reporting
- **A config that failed to load** (failing command, unbound variable, syntax error) or lacked a required setting killed the script before notifications existed: nothing was emailed or pinged. Errors are now collected while sourcing (settings above the error still apply) and reported as "backup did not start".
- **An unwritable `LOG_FILE`** (full disk, bad path) left the report with "(log unavailable)". The report is now built from a per-run log in `TMPDIR`, and the problem is warned about.
- `HEALTHCHECK_URL` with a query string got the suffix appended after it (`...?rid=1/fail`). The suffix now goes before the query string.
- Credentials (`AWS_*`, `B2_*`, `AZURE_*`, `GOOGLE_APPLICATION_CREDENTIALS`) set in the script's environment or main config reach every target; this is now warned about.

### Fixed -- install.sh
- Sourced the config as root without the safety checks the script applies, and under `set -u` (an unbound variable produced a broken logrotate file). It now reads the config only if it is safe, tolerating unbound variables.
- `LOG_FILE` / `--config` values containing `&`, `#` or `|` corrupted the generated logrotate file / service unit; spaces in `--config` broke `Environment=`. Values are now substituted literally (and quoted for systemd).
- Re-running it silently overwrote locally edited units and logrotate config, and reset the timer to 03:00 unless `--time` was given. Changed files are now saved to `/var/backups/restic-backup-install/<timestamp>/` first, and the installed schedule is kept unless `--time` is passed.
- Files are replaced atomically (an interrupted install no longer leaves a truncated script for the timer to run). A generated `automounts.conf` that no longer matches any target is removed.

### Changed
- Log and report timestamps include the UTC offset.
- Reports list local retention as its own step (step counts in subjects go up by one) and show skipped steps as `SKIPPED (reason)`.
- Example service is ordered `After=time-sync.target`.
- Exit status on a signal (`128+N`) is now documented.

## 2.0.0

### Fixed
- **A `path` target whose `MOUNTPOINT` was not mounted logged a warning and carried on**, so `restic init` could create a new, empty repository inside the bare mount-point directory on the local disk. It now refuses to touch the repository. An idle systemd automount (`autofs`) no longer counts as mounted.
- **Any failure to open a repository triggered `restic init`** — a wrong password, a network error or a lock all led to an init attempt and a misleading "init failed" message. The script now initializes only when restic reports that no repository exists (exit code 10), and reports a wrong password (exit 12) or other errors with restic's own message.
- **Target modules were not isolated.** The copy-target function ran in the main shell: its `set +e` disabled error checking for the rest of the script, S3 credentials stayed in the environment for later targets, and an unsafe password file aborted the entire run (skipping the remaining targets) with a "backup did not start" email. Every target now runs in its own subshell.
- **S3 credential files without `export`** passed the "keys are set" check, but restic never saw the keys. Credential files are now loaded with `set -a`.
- `restic backup` exit code 3 (snapshot saved, some files unreadable) was treated as a failure and skipped retention. It is now a warning; retention runs.
- `ENABLED_TARGETS` was subject to glob expansion; duplicate target names were not detected; the source/repo overlap check was a bare string-prefix match (`/home/a` matched `/home/ab`).
- `.env.example` said `$(hostname)` is not evaluated in the config — it is (the file is sourced by bash).

### Added
- `--validate`: check config, secret-file permissions, restic version, mounts and repository access without backing up, initializing, or notifying.
- `install.sh`: installs the script, config template, systemd units (with `--time`), logrotate, and an automount drop-in generated from the config.
- Target types: `url` for any restic backend (sftp, rest-server, rclone, b2, azure, gs, ...), with an optional credentials file.
- Mount checks: `TARGET_<NAME>_MOUNT_FSTYPE`, `TARGET_<NAME>_AUTOMOUNT_RECOVER` (recover dead systemd automounts), `LOCAL_MOUNTPOINT`.
- Retention: `KEEP_WEEKLY`, `KEEP_MONTHLY`, `KEEP_YEARLY`, and per-target `TARGET_<NAME>_KEEP_*` overrides.
- Multiple backup sources (`BACKUP_SOURCE` as a bash array), `ONE_FILE_SYSTEM`, `BACKUP_EXTRA_ARGS`.
- Optional `TARGET_<NAME>_CHECK` and `CHECK_READ_DATA_SUBSET`.
- Notifications: warning status, `MAIL_ON_WARNING`, `MAIL_ON_SUCCESS`, `HEALTHCHECK_URL`, `NOTIFY_CMD`; SIGTERM/SIGINT/SIGHUP (systemd timeout, shutdown) are reported as an interrupted run.
- `AUTO_INIT`, `RETRY_LOCK` (`--retry-lock`), new target repos created with `--copy-chunker-params`.
- Secret files are checked for symlinks/ownership/permissions; world-readable secrets are warned about.
- `RESTORE.md` (restores and full-machine rebuild), integration test suite (`tests/run-tests.sh`), CI (shellcheck + tests on restic 0.17).
- systemd examples: no `ConditionPathIsMountPoint` (it silently skips runs), `TimeoutStartSec`, `CacheDirectory`, optional `hardening.conf` that documents the postfix-spool and restic-cache pitfalls of `ProtectSystem=strict`.

### Changed
- Requires restic ≥ 0.17.
- `EXCLUDE_FILE` and `LOCAL_TMP` are optional.
- Default `LOCK_FILE` is `/run/restic-backup.lock`.
- `restic copy` and `forget` are scoped to `RESTIC_HOST` as well as `RESTIC_TAG`.
- Default `MAIL_SUBJECT_TAG` includes the hostname.

## 1.x

Initial public release.
