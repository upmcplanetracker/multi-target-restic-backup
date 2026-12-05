# Changelog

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
