#!/usr/bin/env bash
#
# tests/run-tests.sh -- integration tests for restic-backup.sh.
#
# Runs the real script against real restic, using throwaway directories
# and tmpfs mounts. Nothing outside a temporary directory is touched.
#
# Requirements: root (tmpfs mounts, root-owned secret files), restic >= 0.17,
# findmnt, flock, timeout; bindfs for the dead-mount tests (skipped without).
#
# Usage:
#   sudo tests/run-tests.sh                      # uses `restic` from PATH
#   sudo RESTIC=/path/to/restic tests/run-tests.sh
#   sudo tests/run-tests.sh test_name ...        # run selected tests only
#   sudo SCRIPT=/other/restic-backup.sh tests/run-tests.sh   # e.g. an old version

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly SCRIPT="${SCRIPT:-${REPO_ROOT}/restic-backup.sh}"
readonly REAL_RESTIC="${RESTIC:-$(command -v restic || true)}"

if [[ "${EUID}" -ne 0 ]]; then
    echo "tests must run as root" >&2
    exit 2
fi
if [[ ! -x "${REAL_RESTIC}" ]]; then
    echo "restic not found; set RESTIC=/path/to/restic" >&2
    exit 2
fi

WORK="$(mktemp -d /tmp/restic-backup-tests.XXXXXX)"
readonly WORK
declare -a MOUNTS=()
PASS=0
FAIL=0
declare -a FAILED_TESTS=()

cleanup() {
    local m
    pkill -CONT -f -- "^bindfs .*${WORK}" 2>/dev/null
    for m in "${MOUNTS[@]}"; do
        umount "${m}" 2>/dev/null || true
    done
    rm -rf "${WORK}"
}
trap cleanup EXIT

# ---- Fixture helpers ------------------------------------------------------------

# new_env NAME -- fresh test directory $T with source data, secrets, a mail
# stub, a restic shim and a base local-only config ($T/etc/backup.env).
new_env() {
    T="${WORK}/$1"
    mkdir -p "${T}"/{src/docs,etc,bin,log,run,targets}
    echo "hello" > "${T}/src/docs/a.txt"
    echo "world" > "${T}/src/b.txt"
    echo "local-pw" > "${T}/etc/local.pass"
    echo "target-pw" > "${T}/etc/target.pass"
    chmod 600 "${T}"/etc/*.pass

    # mail stub: append subject + body to $T/mail.out
    cat > "${T}/bin/mail" <<EOF
#!/usr/bin/env bash
{ echo "SUBJECT: \$2"; cat; echo "=====END"; } >> "${T}/mail.out"
EOF
    # restic shim: logs each subcommand + whether S3 creds are visible;
    # behaviour switches via marker files in \$T.
    cat > "${T}/bin/restic" <<EOF
#!/usr/bin/env bash
sub=""
for a in "\$@"; do case "\$a" in backup|copy|forget|check|init|cat) sub="\$a"; break;; esac; done
echo "\${sub} AWS=\${AWS_ACCESS_KEY_ID:-<unset>}" >> "${T}/restic-calls.log"
if [[ "\${sub}" == backup && -e "${T}/force_exit3" ]]; then "${REAL_RESTIC}" "\$@"; exit 3; fi
if [[ "\${sub}" == backup && -e "${T}/no_space" ]]; then echo "Fatal: no space left on device" >&2; exit 1; fi
if [[ "\${sub}" == copy && -e "${T}/slow_copy" ]]; then exec sleep 60; fi
if [[ "\${sub}" == check && -e "${T}/noisy_check" ]]; then seq 100; fi
if [[ "\${sub}" == check && -e "${T}/slow_check" ]]; then sleep 30 & echo \$! > "${T}/sleep.pid"; wait; fi
exec "${REAL_RESTIC}" "\$@"
EOF
    chmod 755 "${T}/bin/mail" "${T}/bin/restic"

    cat > "${T}/etc/backup.env" <<EOF
BACKUP_SOURCE=${T}/src
LOCAL_REPO=${T}/local-repo
LOCAL_PASSWORD_FILE=${T}/etc/local.pass
LOCAL_TMP=${T}/tmp
LOCK_FILE=${T}/run/lock
LOG_FILE=${T}/log/backup.log
STATE_DIR=${T}/state
RESTIC_BIN=${T}/bin/restic
RESTIC_HOST=testhost
MAIL_TO=test@example.com
NOTIFY_CMD='cat > "${T}/notify.body"; echo "\${RB_STATUS}|\${RB_SUBJECT}" >> "${T}/notify.log"'
MOUNT_RECOVER_ATTEMPTS=1
MOUNT_TRIGGER_TIMEOUT=2
MOUNT_RETRY_DELAY=0
MOUNT_FALLBACK_TIMEOUT=2
EOF
    chmod 600 "${T}/etc/backup.env"
}

# cfg LINE... -- append lines to the test config.
cfg() {
    printf '%s\n' "$@" >> "${T}/etc/backup.env"
}

# mount_tmpfs DIR -- mount a tmpfs at DIR (registered for cleanup).
mount_tmpfs() {
    mkdir -p "$1"
    mount -t tmpfs tmpfs "$1"
    MOUNTS+=("$1")
}

# mount_dead DIR -- mount at DIR whose server has stopped answering: it is
# mounted, but everything that touches it blocks (like a dead NFS server).
# Returns 1 if bindfs is not available.
mount_dead() {
    command -v bindfs >/dev/null || { echo "    SKIPPED: no bindfs"; return 1; }
    mkdir -p "$1" "${T}/backing"
    bindfs -f "${T}/backing" "$1" &
    local pid=$! _
    disown "${pid}"    # not one of the jobs a later bare `wait` waits for
    MOUNTS+=("$1")
    for _ in {1..50}; do findmnt --mountpoint "$1" >/dev/null && break; sleep 0.1; done
    kill -STOP "${pid}"
}

# run_backup [ARGS...] -- run the script with the test config; sets RC.
# AWS_* are cleared so credentials from the calling environment can't mask
# a leak between targets. RUN_LIMIT=N kills it after N seconds.
run_backup() {
    ${RUN_LIMIT:+timeout -k 1 "${RUN_LIMIT}"} env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
        PATH="${T}/bin:${PATH}" RESTIC_CACHE_DIR="${T}/cache" \
        "${SCRIPT}" "$@" "${T}/etc/backup.env" > "${T}/stdout" 2>&1
    RC=$?
}

# add_target NAME [LINE...] -- enable path target NAME ($T/targets/NAME).
add_target() {
    local n="${1^^}"
    cfg "ENABLED_TARGETS=\"$1\"" "TARGET_${n}_TYPE=path" "TARGET_${n}_REPO=${T}/targets/$1" \
        "TARGET_${n}_PASSWORD_FILE=${T}/etc/target.pass" "${@:2}"
}

# local_restic ARGS... / target_restic NAME ARGS... -- plain restic.
local_restic() {
    RESTIC_CACHE_DIR="${T}/cache" "${REAL_RESTIC}" -r "${T}/local-repo" --password-file "${T}/etc/local.pass" "$@"
}
target_restic() {
    RESTIC_CACHE_DIR="${T}/cache" "${REAL_RESTIC}" -r "${T}/targets/$1" --password-file "${T}/etc/target.pass" "${@:2}"
}

# start_until_check -- start a run in the background that hangs in the local
# check; returns once it is there. Sets BG_PID.
start_until_check() {
    local _
    touch "${T}/slow_check"
    PATH="${T}/bin:${PATH}" RESTIC_CACHE_DIR="${T}/cache" \
        "${SCRIPT}" "${T}/etc/backup.env" > "${T}/stdout" 2>&1 < /dev/null &
    BG_PID=$!
    for _ in {1..240}; do
        grep -q '^check' "${T}/restic-calls.log" 2>/dev/null && break
        sleep 0.25
    done
    sleep 0.5
}

# kill_run -- SIGKILL everything belonging to this test's run (power loss).
kill_run() {
    pkill -KILL -f -- "${T}/etc/backup.env"
    pkill -KILL -f -- "${T}/bin/restic"
    kill -KILL "$(cat "${T}/sleep.pid")" 2>/dev/null
    wait 2>/dev/null
    rm -f "${T}/slow_check"
}

# snapshot_count REPO [PASSWORD_FILE]
snapshot_count() {
    RESTIC_CACHE_DIR="${T}/cache" "${REAL_RESTIC}" -r "$1" --password-file "${2:-${T}/etc/local.pass}" \
        snapshots --json 2>/dev/null | grep -o '"short_id"' | wc -l
}

# ---- Assertions -------------------------------------------------------------------
CURRENT_OK=1
fail_check() {
    echo "    FAIL: $*"
    CURRENT_OK=0
}
assert_rc()        { [[ "${RC}" -eq "$1" ]] || fail_check "exit code ${RC}, expected $1"; }
assert_log()       { grep -qF -- "$1" "${T}/log/backup.log" 2>/dev/null || grep -qF -- "$1" "${T}/stdout" || fail_check "log lacks: $1"; }
assert_stdout()    { grep -q -- "$1" "${T}/stdout" || fail_check "output lacks: $1"; }
assert_no_log()    { ! grep -qF -- "$1" "${T}/log/backup.log" 2>/dev/null || fail_check "log unexpectedly has: $1"; }
assert_mail()      { grep -qF -- "$1" < <(grep '^SUBJECT: ' "${T}/mail.out" 2>/dev/null) || fail_check "no mail with subject containing: $1"; }
assert_no_mail()   { [[ ! -s "${T}/mail.out" ]] || fail_check "unexpected mail: $(grep SUBJECT "${T}/mail.out" | head -1)"; }
assert_notify()    { grep -q "^$1|" "${T}/notify.log" 2>/dev/null || fail_check "NOTIFY_CMD not called with status $1"; }
assert_empty_dir() { [[ -z "$(ls -A "$1" 2>/dev/null)" ]] || fail_check "$1 is not empty"; }
assert_eq()        { [[ "$1" == "$2" ]] || fail_check "${3:-value}: got '$1', expected '$2'"; }

# ---- Tests --------------------------------------------------------------------------

test_local_only_success() {
    new_env "${FUNCNAME[0]}"
    run_backup
    assert_rc 0
    assert_eq "$(snapshot_count "${T}/local-repo")" 1 "local snapshots"
    assert_log "completed successfully"
    assert_no_mail
    assert_notify success
}

test_multiple_sources_array() {
    new_env "${FUNCNAME[0]}"
    mkdir -p "${T}/src2"; echo x > "${T}/src2/x"
    cfg "BACKUP_SOURCE=(${T}/src ${T}/src2)"
    run_backup
    assert_rc 0
    grep -q "/src2/x" < <(local_restic ls latest 2>/dev/null) || fail_check "second source not in snapshot"
}

test_path_target_mounted_copies_with_chunker() {
    new_env "${FUNCNAME[0]}"
    mount_tmpfs "${T}/targets/nas"
    cfg 'ENABLED_TARGETS="nas"' \
        "TARGET_NAS_TYPE=path" \
        "TARGET_NAS_REPO=${T}/targets/nas/repo" \
        "TARGET_NAS_PASSWORD_FILE=${T}/etc/target.pass" \
        "TARGET_NAS_MOUNTPOINT=${T}/targets/nas" \
        "TARGET_NAS_MOUNT_FSTYPE=tmpfs"
    run_backup
    assert_rc 0
    assert_eq "$(snapshot_count "${T}/targets/nas/repo" "${T}/etc/target.pass")" 1 "target snapshots"
    local poly_local poly_target
    poly_local="$("${REAL_RESTIC}" -r "${T}/local-repo" --password-file "${T}/etc/local.pass" cat config | grep -o '"chunker_polynomial": *"[0-9a-f]*"')"
    poly_target="$("${REAL_RESTIC}" -r "${T}/targets/nas/repo" --password-file "${T}/etc/target.pass" cat config | grep -o '"chunker_polynomial": *"[0-9a-f]*"')"
    assert_eq "${poly_target}" "${poly_local}" "chunker params"
}

test_unmounted_target_refused_others_continue() {
    new_env "${FUNCNAME[0]}"
    mkdir -p "${T}/targets/nas" "${T}/targets/disk2"
    cfg 'ENABLED_TARGETS="nas disk2"' \
        "TARGET_NAS_TYPE=path" \
        "TARGET_NAS_REPO=${T}/targets/nas/repo" \
        "TARGET_NAS_PASSWORD_FILE=${T}/etc/target.pass" \
        "TARGET_NAS_MOUNTPOINT=${T}/targets/nas" \
        "TARGET_DISK2_TYPE=path" \
        "TARGET_DISK2_REPO=${T}/targets/disk2/repo" \
        "TARGET_DISK2_PASSWORD_FILE=${T}/etc/target.pass"
    run_backup
    assert_rc 1
    assert_empty_dir "${T}/targets/nas"
    assert_log "refusing to touch"
    assert_eq "$(snapshot_count "${T}/targets/disk2/repo" "${T}/etc/target.pass")" 1 "disk2 snapshots"
    assert_mail "FAILED (1 of 5 steps)"
    assert_log "local retention: SKIPPED (a target failed)"
    assert_notify failure
}

test_wrong_fstype_refused() {
    new_env "${FUNCNAME[0]}"
    mount_tmpfs "${T}/targets/nas"
    cfg 'ENABLED_TARGETS="nas"' \
        "TARGET_NAS_TYPE=path" \
        "TARGET_NAS_REPO=${T}/targets/nas/repo" \
        "TARGET_NAS_PASSWORD_FILE=${T}/etc/target.pass" \
        "TARGET_NAS_MOUNTPOINT=${T}/targets/nas" \
        "TARGET_NAS_MOUNT_FSTYPE=nfs,nfs4"
    run_backup
    assert_rc 1
    assert_empty_dir "${T}/targets/nas"
    assert_log "is not mounted as nfs,nfs4"
}

test_wrong_password_no_init() {
    new_env "${FUNCNAME[0]}"
    "${REAL_RESTIC}" -r "${T}/targets/repo" --password-file "${T}/etc/target.pass" init -q >/dev/null
    local before; before="$(sha256sum "${T}/targets/repo/config")"
    echo "nope" > "${T}/etc/wrong.pass"; chmod 600 "${T}/etc/wrong.pass"
    cfg 'ENABLED_TARGETS="t"' "TARGET_T_TYPE=path" "TARGET_T_REPO=${T}/targets/repo" \
        "TARGET_T_PASSWORD_FILE=${T}/etc/wrong.pass"
    run_backup
    assert_rc 1
    assert_log "wrong password"
    assert_eq "$(sha256sum "${T}/targets/repo/config")" "${before}" "target config unchanged"
    # exactly one init: the local repo's. None for the target.
    assert_eq "$(grep -c '^init' "${T}/restic-calls.log")" 1 "restic init calls"
}

test_auto_init_no() {
    new_env "${FUNCNAME[0]}"
    cfg 'AUTO_INIT=no'
    run_backup
    assert_rc 1
    assert_log "AUTO_INIT=no"
    [[ ! -e "${T}/local-repo" ]] || fail_check "local repo was created"
}

test_s3_env_set_a_and_no_credential_leak() {
    # The s3 target points at a local path (restic ignores the AWS vars
    # there); what is tested is the env-file handling around it.
    new_env "${FUNCNAME[0]}"
    printf 'AWS_ACCESS_KEY_ID=key123\nAWS_SECRET_ACCESS_KEY=secret456\n' > "${T}/etc/s3.env"
    chmod 600 "${T}/etc/s3.env"
    cfg 'ENABLED_TARGETS="cloud after"' \
        "TARGET_CLOUD_TYPE=s3" "TARGET_CLOUD_REPO=${T}/targets/cloud" \
        "TARGET_CLOUD_PASSWORD_FILE=${T}/etc/target.pass" "TARGET_CLOUD_ENV_FILE=${T}/etc/s3.env" \
        "TARGET_AFTER_TYPE=url" "TARGET_AFTER_REPO=${T}/targets/after" \
        "TARGET_AFTER_PASSWORD_FILE=${T}/etc/target.pass"
    run_backup
    assert_rc 0
    local copies; copies="$(grep '^copy' "${T}/restic-calls.log")"
    assert_eq "$(sed -n 1p <<< "${copies}")" "copy AWS=key123" "s3 copy sees un-exported key"
    assert_eq "$(sed -n 2p <<< "${copies}")" "copy AWS=<unset>" "next target does not inherit key"
}

test_symlinked_env_file_refused() {
    new_env "${FUNCNAME[0]}"
    printf 'AWS_ACCESS_KEY_ID=k\nAWS_SECRET_ACCESS_KEY=s\n' > "${T}/etc/real.env"; chmod 600 "${T}/etc/real.env"
    ln -s "${T}/etc/real.env" "${T}/etc/s3.env"
    cfg 'ENABLED_TARGETS="cloud"' "TARGET_CLOUD_TYPE=s3" "TARGET_CLOUD_REPO=${T}/targets/cloud" \
        "TARGET_CLOUD_PASSWORD_FILE=${T}/etc/target.pass" "TARGET_CLOUD_ENV_FILE=${T}/etc/s3.env"
    run_backup
    assert_rc 1
    assert_log "is a symlink"
    [[ ! -e "${T}/targets/cloud" ]] || fail_check "target repo was created"
}

test_insecure_config_refused() {
    new_env "${FUNCNAME[0]}"
    chmod 620 "${T}/etc/backup.env"
    run_backup
    assert_rc 1
    grep -q "group- or other-writable" "${T}/stdout" || fail_check "no permission error"
    [[ ! -e "${T}/local-repo" ]] || fail_check "backup ran anyway"
}

test_group_writable_password_refused() {
    new_env "${FUNCNAME[0]}"
    chmod 660 "${T}/etc/local.pass"
    run_backup
    assert_rc 1
    assert_mail "FAILED -- backup did not start"
}

test_exit3_is_warning_and_retention_runs() {
    new_env "${FUNCNAME[0]}"
    touch "${T}/force_exit3"
    run_backup
    assert_rc 0
    assert_log "WARNING: snapshot created"
    assert_log "[local] Retention/prune complete."
    assert_mail "WARNING (1 of 3 steps)"
    assert_notify warning
}

test_mail_on_warning_no() {
    new_env "${FUNCNAME[0]}"
    touch "${T}/force_exit3"
    cfg 'MAIL_ON_WARNING=no'
    run_backup
    assert_rc 0
    assert_no_mail
    assert_notify warning
}

test_retention_and_per_target_override() {
    new_env "${FUNCNAME[0]}"
    cfg 'KEEP_DAILY=1' 'ENABLED_TARGETS="t"' "TARGET_T_TYPE=path" \
        "TARGET_T_REPO=${T}/targets/repo" "TARGET_T_PASSWORD_FILE=${T}/etc/target.pass" \
        "TARGET_T_KEEP_DAILY=0"
    run_backup; run_backup
    assert_rc 0
    assert_eq "$(snapshot_count "${T}/local-repo")" 1 "local snapshots after keep-daily 1"
    assert_eq "$(snapshot_count "${T}/targets/repo" "${T}/etc/target.pass")" 2 "target snapshots (retention off)"
    assert_log "[t] Retention disabled"
}

test_target_check() {
    new_env "${FUNCNAME[0]}"
    cfg 'ENABLED_TARGETS="t"' "TARGET_T_TYPE=path" "TARGET_T_REPO=${T}/targets/repo" \
        "TARGET_T_PASSWORD_FILE=${T}/etc/target.pass" "TARGET_T_CHECK=yes"
    run_backup
    assert_rc 0
    assert_log "[t] Running repository structure check"
}

test_validate_ok_creates_nothing() {
    new_env "${FUNCNAME[0]}"
    cfg 'ENABLED_TARGETS="t"' "TARGET_T_TYPE=path" "TARGET_T_REPO=${T}/targets/repo" \
        "TARGET_T_PASSWORD_FILE=${T}/etc/target.pass"
    run_backup --validate
    assert_rc 0
    grep -q "Validation OK" "${T}/stdout" || fail_check "no 'Validation OK'"
    grep -q "will be initialized on the first run" "${T}/stdout" || fail_check "missing-repo note absent"
    [[ ! -e "${T}/local-repo" && ! -e "${T}/targets/repo" ]] || fail_check "validate created a repo"
    [[ ! -e "${T}/log/backup.log" ]] || fail_check "validate wrote the log file"
    assert_no_mail
}

test_validate_bad_config() {
    new_env "${FUNCNAME[0]}"
    cfg 'ENABLED_TARGETS="t"' "TARGET_T_TYPE=ftp" "TARGET_T_REPO=x" "TARGET_T_PASSWORD_FILE=${T}/etc/target.pass"
    run_backup --validate
    assert_rc 1
    grep -q "unknown TYPE 'ftp'" "${T}/stdout" || fail_check "bad type not reported"
}

test_repo_outside_mountpoint_rejected() {
    new_env "${FUNCNAME[0]}"
    cfg 'ENABLED_TARGETS="t"' "TARGET_T_TYPE=path" "TARGET_T_REPO=${T}/elsewhere/repo" \
        "TARGET_T_PASSWORD_FILE=${T}/etc/target.pass" "TARGET_T_MOUNTPOINT=${T}/targets/nas"
    run_backup
    assert_rc 1
    assert_mail "FAILED -- backup did not start"
    assert_log "is not inside MOUNTPOINT"
}

test_local_mountpoint_unmounted() {
    new_env "${FUNCNAME[0]}"
    mkdir -p "${T}/disk"
    cfg "LOCAL_MOUNTPOINT=${T}/disk" "LOCAL_REPO=${T}/disk/repo"
    run_backup
    assert_rc 1
    assert_log "LOCAL_MOUNTPOINT ${T}/disk is not mounted"
    assert_empty_dir "${T}/disk"
}

test_lock_held() {
    new_env "${FUNCNAME[0]}"
    exec 9>"${T}/run/lock"
    flock -n 9
    run_backup
    exec 9>&-
    assert_rc 1
    assert_mail "FAILED -- backup did not start"
    assert_log "already in progress"
}

test_sigterm_reports_interrupted() {
    new_env "${FUNCNAME[0]}"
    touch "${T}/slow_check"
    PATH="${T}/bin:${PATH}" RESTIC_CACHE_DIR="${T}/cache" \
        setsid "${SCRIPT}" "${T}/etc/backup.env" > "${T}/stdout" 2>&1 < /dev/null &
    local _ pid pgid
    for _ in $(seq 1 120); do
        grep -q '\[check\] Checking' "${T}/log/backup.log" 2>/dev/null && break
        sleep 0.25
    done
    sleep 1
    pid="$(pgrep -of "${SCRIPT} ${T}/etc/backup.env")"
    pgid="$(ps -o pgid= -p "${pid}" | tr -d ' ')"
    kill -TERM -- "-${pgid}"
    wait 2>/dev/null
    sleep 1
    assert_log "received SIGTERM"
    assert_mail "FAILED -- interrupted (SIGTERM)"
}

test_invalid_target_name() {
    new_env "${FUNCNAME[0]}"
    cfg 'ENABLED_TARGETS="bad-name"'
    run_backup
    assert_rc 1
    assert_log "invalid target name 'bad-name'"
}

test_empty_source_refused() {
    # An unmounted source looks like an empty directory; backing it up would
    # let retention replace every real snapshot.
    new_env "${FUNCNAME[0]}"
    mkdir -p "${T}/empty"
    cfg "BACKUP_SOURCE=(${T}/src ${T}/empty)"
    run_backup
    assert_rc 1
    assert_log "is an empty directory (unmounted?)"
    assert_eq "$(grep -c '^backup' "${T}/restic-calls.log" 2>/dev/null)" 0 "restic backup calls"
    assert_log "local retention: SKIPPED (local backup failed)"
}

test_relative_source_rejected() {
    new_env "${FUNCNAME[0]}"
    cfg "BACKUP_SOURCE=src"
    run_backup
    assert_rc 1
    assert_log "must be an absolute path"
}

test_leading_zero_rejected() {
    new_env "${FUNCNAME[0]}"
    cfg 'KEEP_WEEKLY=08'
    run_backup
    assert_rc 1
    assert_log "without leading zeros"
    [[ ! -e "${T}/local-repo" ]] || fail_check "backup ran anyway"
}

test_crlf_config_refused() {
    new_env "${FUNCNAME[0]}"
    sed -i 's/$/\r/' "${T}/etc/backup.env"
    run_backup
    assert_rc 1
    grep -q "CRLF" "${T}/stdout" || fail_check "no CRLF error"
    ! compgen -G "${T}/local-repo*" >/dev/null || fail_check "a repo was created"
}

test_clock_behind_skips_retention() {
    # Existing snapshot dated one day ahead of "now": the new snapshot would be
    # the oldest, and keep-daily 1 would delete it immediately.
    new_env "${FUNCNAME[0]}"
    cfg 'KEEP_DAILY=1'
    "${REAL_RESTIC}" -r "${T}/local-repo" --password-file "${T}/etc/local.pass" init -q >/dev/null
    RESTIC_CACHE_DIR="${T}/cache" "${REAL_RESTIC}" -r "${T}/local-repo" --password-file "${T}/etc/local.pass" \
        backup -q --tag daily --host testhost --time "$(date -d tomorrow '+%Y-%m-%d %H:%M:%S')" "${T}/src" >/dev/null
    run_backup
    assert_rc 0
    assert_log "Retention is SKIPPED"
    assert_log "snapshot sanity (clock): WARNING"
    assert_eq "$(snapshot_count "${T}/local-repo")" 2 "local snapshots (none pruned)"
    assert_notify warning
}

test_host_drift_warns() {
    new_env "${FUNCNAME[0]}"
    "${REAL_RESTIC}" -r "${T}/local-repo" --password-file "${T}/etc/local.pass" init -q >/dev/null
    RESTIC_CACHE_DIR="${T}/cache" "${REAL_RESTIC}" -r "${T}/local-repo" --password-file "${T}/etc/local.pass" \
        backup -q --tag daily --host oldname "${T}/src" >/dev/null
    run_backup
    assert_rc 0
    assert_log "none for RESTIC_HOST=testhost"
    assert_notify warning
}

test_stale_lock_removed() {
    # A restic killed with SIGKILL leaves its lock; forget --prune would then
    # fail on every later run.
    new_env "${FUNCNAME[0]}"
    cfg 'RETRY_LOCK=1s'
    "${REAL_RESTIC}" -r "${T}/local-repo" --password-file "${T}/etc/local.pass" init -q >/dev/null
    ( sleep 30 | RESTIC_CACHE_DIR="${T}/cache" exec "${REAL_RESTIC}" -r "${T}/local-repo" \
        --password-file "${T}/etc/local.pass" backup -q --stdin >/dev/null 2>&1 ) &
    local _
    for _ in $(seq 1 40); do
        [[ -n "$(ls -A "${T}/local-repo/locks" 2>/dev/null)" ]] && break
        sleep 0.25
    done
    pkill -KILL -f -- "-r ${T}/local-repo --password-file ${T}/etc/local.pass backup -q --stdin"
    wait 2>/dev/null
    [[ -n "$(ls -A "${T}/local-repo/locks")" ]] || fail_check "fixture: no stale lock was left"
    run_backup
    assert_rc 0
    assert_log "successfully removed"
    assert_log "[local] Retention/prune complete."
}

test_local_retention_waits_for_failed_target() {
    new_env "${FUNCNAME[0]}"
    mkdir -p "${T}/targets/nas"
    cfg 'KEEP_DAILY=1' 'ENABLED_TARGETS="nas"' "TARGET_NAS_TYPE=path" \
        "TARGET_NAS_REPO=${T}/targets/nas/repo" "TARGET_NAS_PASSWORD_FILE=${T}/etc/target.pass" \
        "TARGET_NAS_MOUNTPOINT=${T}/targets/nas"
    run_backup; run_backup
    assert_rc 1
    assert_eq "$(snapshot_count "${T}/local-repo")" 2 "local snapshots kept while target is down"
    cfg 'LOCAL_RETENTION_WAITS_FOR_TARGETS=no'
    run_backup
    assert_eq "$(snapshot_count "${T}/local-repo")" 1 "local snapshots with LOCAL_RETENTION_WAITS_FOR_TARGETS=no"
}

test_nonempty_dir_without_config_not_initialized() {
    new_env "${FUNCNAME[0]}"
    mkdir -p "${T}/targets/repo/data"
    echo junk > "${T}/targets/repo/stray"
    cfg 'ENABLED_TARGETS="t"' "TARGET_T_TYPE=path" "TARGET_T_REPO=${T}/targets/repo" \
        "TARGET_T_PASSWORD_FILE=${T}/etc/target.pass"
    run_backup
    assert_rc 1
    assert_log "refusing to initialize over it"
    [[ ! -e "${T}/targets/repo/config" ]] || fail_check "repo was initialized over existing content"
    assert_eq "$(grep -c '^init' "${T}/restic-calls.log")" 1 "restic init calls (local only)"
}

test_notifier_timeout_and_lock_released() {
    # A hung notifier must not hang the run, and anything it leaves running
    # must not hold the run lock.
    new_env "${FUNCNAME[0]}"
    cfg 'NOTIFY_TIMEOUT=2' "NOTIFY_CMD='(sleep 61 &); sleep 30'"
    local start end
    start="$(date +%s)"
    run_backup
    end="$(date +%s)"
    assert_rc 0
    (( end - start < 25 )) || fail_check "run took $((end - start))s -- notifier not bounded"
    assert_log "timed out after 2s"
    flock -n "${T}/run/lock" true || fail_check "run lock still held after exit"
    pkill -f '^sleep 61$' 2>/dev/null || true
}

test_config_error_notifies() {
    # Settings above the error still load, so the failure is emailed.
    new_env "${FUNCNAME[0]}"
    cfg 'false' 'if then'
    run_backup
    assert_rc 1
    assert_log "line $(grep -n '^false$' "${T}/etc/backup.env" | cut -d: -f1): false"
    assert_log "syntax error"
    assert_mail "FAILED -- backup did not start"
    [[ ! -e "${T}/local-repo" ]] || fail_check "backup ran anyway"
}

test_missing_required_notifies() {
    new_env "${FUNCNAME[0]}"
    cfg 'LOCAL_REPO='
    run_backup
    assert_rc 1
    assert_log "LOCAL_REPO must be set"
    assert_mail "FAILED -- backup did not start"
}

test_restore_test_ok() {
    new_env "${FUNCNAME[0]}"
    cfg 'ENABLED_TARGETS="t"' "TARGET_T_TYPE=path" "TARGET_T_REPO=${T}/targets/repo" \
        "TARGET_T_PASSWORD_FILE=${T}/etc/target.pass" "RESTORE_TEST_FILE=${T}/src/b.txt"
    run_backup
    assert_log "[t] Restore test OK"
}

test_restore_test_detects_wrong_target_data() {
    # The target's newest snapshot holds different content for the test file
    # (here: a snapshot dated tomorrow) -- what a restore would really give.
    new_env "${FUNCNAME[0]}"
    "${REAL_RESTIC}" -r "${T}/targets/repo" --password-file "${T}/etc/target.pass" init -q >/dev/null
    echo "world" > "${T}/b.real"; echo "tampered" > "${T}/src/b.txt"
    RESTIC_CACHE_DIR="${T}/cache" "${REAL_RESTIC}" -r "${T}/targets/repo" --password-file "${T}/etc/target.pass" \
        backup -q --tag daily --host testhost --time "$(date -d tomorrow '+%Y-%m-%d %H:%M:%S')" "${T}/src" >/dev/null
    mv "${T}/b.real" "${T}/src/b.txt"
    cfg 'ENABLED_TARGETS="t"' "TARGET_T_TYPE=path" "TARGET_T_REPO=${T}/targets/repo" \
        "TARGET_T_PASSWORD_FILE=${T}/etc/target.pass" "RESTORE_TEST_FILE=${T}/src/b.txt"
    run_backup
    assert_rc 1
    assert_log "restore test FAILED"
}

test_shrink_guard_blocks_retention() {
    new_env "${FUNCNAME[0]}"
    local i
    for i in $(seq 1 10); do echo "$i" > "${T}/src/docs/f${i}"; done
    cfg 'KEEP_DAILY=1'
    run_backup
    rm -f "${T}"/src/docs/f*
    run_backup
    assert_rc 0
    assert_log "Retention is SKIPPED on every repository this run"
    assert_log "skipping retention this run -- the new snapshot is much smaller"
    assert_eq "$(snapshot_count "${T}/local-repo")" 2 "local snapshots (none pruned)"
    assert_notify warning
}

test_unwritable_log_report_complete() {
    new_env "${FUNCNAME[0]}"
    cfg 'LOG_FILE=/proc/restic-backup-test/backup.log'
    run_backup
    assert_rc 0
    grep -qF "[local] Backup complete." "${T}/notify.body" || fail_check "report lacks this run's log lines"
    grep -qF "is not writable" "${T}/stdout" || fail_check "no unwritable-log warning"
}

# report_top FILE -- the "Warnings and errors" section of the last report in FILE.
report_top() {
    awk '/^SUBJECT: /{top = ""} /^Warnings and errors:$/{on = 1; top = ""; next} /^$/{on = 0} on{top = top $0 "\n"}
        END{printf "%s", top}' "$1"
}

test_report_lists_warnings_at_the_top() {
    # The warning comes first, then more output than the log tail holds.
    new_env "${FUNCNAME[0]}"
    touch "${T}/noisy_check"
    cp "${T}/etc/backup.env" "${T}/good.env"
    cfg 'KEEP_WEEKLEY=5'
    run_backup
    assert_rc 0
    assert_mail "WARNING"
    local f
    for f in mail.out notify.body; do
        grep -qF "WARNING: ${T}/etc/backup.env sets KEEP_WEEKLEY" < <(report_top "${T}/${f}") \
            || fail_check "${f} does not list the warning at the top"
    done
    # The next run is fine: the old warning is still in LOG_FILE, but not reported.
    cat "${T}/good.env" > "${T}/etc/backup.env"
    run_backup
    assert_notify success
    assert_eq "$(report_top "${T}/notify.body")" "  (none)" "warnings listed after a good run"
    assert_log "sets KEEP_WEEKLEY"
}

test_interrupted_report_lists_warnings_at_the_top() {
    new_env "${FUNCNAME[0]}"
    touch "${T}/noisy_check"
    cfg 'KEEP_WEEKLEY=5'
    start_until_check
    kill -TERM "${BG_PID}"
    wait "${BG_PID}" 2>/dev/null
    assert_mail "FAILED -- interrupted (SIGTERM)"
    local top
    top="$(report_top "${T}/mail.out")"
    [[ "${top}" == *"sets KEEP_WEEKLEY"*"ERROR: received SIGTERM"* ]] || fail_check "listed at the top: '${top}'"
}

test_healthcheck_query_string() {
    new_env "${FUNCNAME[0]}"
    cat > "${T}/bin/curl" <<EOF
#!/usr/bin/env bash
cat >/dev/null; echo "\$*" >> "${T}/curl.args"
sed -n 's/^url = "\(.*\)"\$/\1/p' "\${@: -1}" >> "${T}/curl.log"
EOF
    chmod 755 "${T}/bin/curl"
    cfg "HEALTHCHECK_URL='https://hc.example/abc/?rid=1'"
    run_backup
    assert_rc 0
    assert_eq "$(sed -n 1p "${T}/curl.log")" "https://hc.example/abc/start?rid=1" "start ping URL"
    assert_eq "$(sed -n 2p "${T}/curl.log")" "https://hc.example/abc?rid=1" "success ping URL"
    ! grep -q 'hc.example' "${T}/curl.args" || fail_check "the ping URL is in the process list"
}

test_no_url_password_or_ping_key_in_reports() {
    new_env "${FUNCNAME[0]}"
    printf '#!/usr/bin/env bash\ncat >/dev/null; exit 7\n' > "${T}/bin/curl"
    chmod 755 "${T}/bin/curl"
    # Nothing listens on port 1: the target fails and every channel reports it.
    cfg 'ENABLED_TARGETS="web"' 'TARGET_WEB_TYPE=url' "TARGET_WEB_PASSWORD_FILE=${T}/etc/target.pass" \
        "TARGET_WEB_REPO='rest:http://bob:s3cr:et@pw@127.0.0.1:1/host'" 'TARGET_WEB_TIMEOUT=5' \
        "HEALTHCHECK_URL='https://me:hcpass@hc.example/ping-key?rid=q-key'"
    run_backup
    assert_notify failure
    assert_log "rest:http://bob:***@127.0.0.1:1/host"
    assert_log "server https://hc.example)"
    run_backup --validate
    assert_log "rest:http://bob:***@127.0.0.1:1/host"
    local f secret
    for f in log/backup.log stdout mail.out notify.body; do
        [[ -s "${T}/${f}" ]] || fail_check "${f} is empty"
        for secret in s3cr et@pw ping-key q-key hcpass; do
            ! grep -qF -- "${secret}" "${T}/${f}" || fail_check "${f} contains '${secret}'"
        done
    done
}

test_inherited_credentials_warn() {
    new_env "${FUNCNAME[0]}"
    env -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN AWS_ACCESS_KEY_ID=leak \
        PATH="${T}/bin:${PATH}" RESTIC_CACHE_DIR="${T}/cache" \
        "${SCRIPT}" "${T}/etc/backup.env" > "${T}/stdout" 2>&1
    RC=$?
    assert_rc 0
    assert_log "AWS_ACCESS_KEY_ID set in the environment or main config"
}

test_stale_exclusive_lock_removed() {
    # A killed `check` or prune leaves an EXCLUSIVE lock, on which the probe
    # (`cat config`) failed before `unlock` was ever reached.
    new_env "${FUNCNAME[0]}"
    cfg 'RETRY_LOCK=1s'
    run_backup
    local _ pid
    for _ in {1..40}; do
        local_restic check --read-data >/dev/null 2>&1 &
        pid=$!
        for _ in {1..400}; do [[ -n "$(ls -A "${T}/local-repo/locks")" ]] && break; sleep 0.005; done
        pkill -KILL -f -- "-r ${T}/local-repo --password-file ${T}/etc/local.pass check --read-data"
        wait "${pid}" 2>/dev/null
        [[ -n "$(ls -A "${T}/local-repo/locks")" ]] && break
    done
    [[ -n "$(ls -A "${T}/local-repo/locks")" ]] || fail_check "fixture: no stale lock was left"
    run_backup
    assert_rc 0
    assert_log "successfully removed"
    assert_eq "$(snapshot_count "${T}/local-repo")" 2 "local snapshots"
}

test_enabled_targets_array_and_multiline() {
    local form
    for form in 'ENABLED_TARGETS=(one two)' $'ENABLED_TARGETS="one\n  two"'; do
        new_env "${FUNCNAME[0]}"
        rm -rf "${T}/targets" "${T}/state" "${T}/local-repo"
        add_target one; add_target two
        cfg "${form}"
        run_backup
        assert_rc 0
        assert_eq "$(snapshot_count "${T}/targets/one" "${T}/etc/target.pass")" 1 "target one: ${form}"
        assert_eq "$(snapshot_count "${T}/targets/two" "${T}/etc/target.pass")" 1 "target two: ${form}"
    done
}

test_copy_skips_snapshots_target_would_prune() {
    # Local keeps 30 dailies, the target 2 (+ 3 monthlies): the others must
    # not be uploaded and pruned again on every run.
    new_env "${FUNCNAME[0]}"
    add_target t 'KEEP_DAILY=30' 'TARGET_T_KEEP_DAILY=2' 'TARGET_T_KEEP_MONTHLY=3'
    local_restic init -q >/dev/null
    local d before after
    for d in 9 8 7 6 5 4 3 2 1; do
        echo "${d}" > "${T}/src/changing"
        local_restic backup -q --tag daily --host testhost --time "$(date -d "${d} days ago" '+%Y-%m-%d %H:%M:%S')" "${T}/src" >/dev/null
    done
    run_backup
    assert_rc 0
    before="$(target_restic t snapshots --json | grep -o '"time":"[^"]*"' | sort)"
    (( $(wc -l <<< "${before}") >= 2 )) || fail_check "target has too few snapshots"
    : > "${T}/log/backup.log"
    run_backup
    assert_rc 0
    assert_eq "$(grep -cE '^snapshot [0-9a-f]+ saved' <(sed -n '/Copying snapshots/,/Copy complete/p' "${T}/log/backup.log"))" 1 "snapshots copied by 2nd run"
    after="$(target_restic t snapshots --json | grep -o '"time":"[^"]*"' | sort)"
    assert_eq "$(wc -l <<< "${after}")" "$(wc -l <<< "${before}")" "target snapshots"
    # The target ends up with what `forget` on the full history would keep.
    assert_eq "$(snapshot_count "${T}/local-repo")" 10 "local snapshots"
}

test_failing_source_line_in_config_reported() {
    # `source common.env` failing meant its KEEP_* silently became defaults.
    new_env "${FUNCNAME[0]}"
    cfg "source ${T}/etc/common.env"
    run_backup
    assert_rc 1
    assert_log "source ${T}/etc/common.env"
    assert_mail "FAILED -- backup did not start"
}

test_exit_in_config_is_an_error() {
    new_env "${FUNCNAME[0]}"
    cfg 'exit 0'
    run_backup
    assert_rc 1
    assert_log "calls 'exit 0'"
    assert_mail "FAILED -- backup did not start"
}

test_exit_in_env_file_is_an_error() {
    # Used to end the target's subshell with status 0: "target t: OK".
    new_env "${FUNCNAME[0]}"
    echo 'exit 0' > "${T}/etc/t.env"; chmod 600 "${T}/etc/t.env"
    add_target t 'TARGET_T_TYPE=url' "TARGET_T_ENV_FILE=${T}/etc/t.env"
    run_backup
    assert_rc 1
    assert_log "target t: FAILED"
}

test_misspelled_setting_warns_and_holds_retention() {
    new_env "${FUNCNAME[0]}"
    cfg 'KEEP_DAILY=1' 'KEEP_WEEKLEY=5' 'MY_OWN_VAR=x' 'export RESTIC_COMPRESSION=auto'
    run_backup; run_backup
    assert_rc 0
    assert_log "sets KEEP_WEEKLEY, which is not a setting"
    assert_no_log "MY_OWN_VAR"
    assert_no_log "RESTIC_COMPRESSION"
    assert_notify warning
    assert_eq "$(snapshot_count "${T}/local-repo")" 2 "local snapshots (none pruned)"
}

test_target_setting_names() {
    # Unknown key of an enabled target: warned. Keys of a disabled target
    # whose name merely starts the same: fine.
    new_env "${FUNCNAME[0]}"
    add_target nas "TARGET_NAS_MOUNTPONT=/mnt" "TARGET_NAS_OLD_TYPE=path" "TARGET_NAS_OLD_REPO=/x"
    run_backup
    assert_rc 0
    assert_log "sets TARGET_NAS_MOUNTPONT, which"
    assert_no_log "sets TARGET_NAS_OLD"
}

test_extra_args_that_break_backups_refused() {
    new_env "${FUNCNAME[0]}"
    cfg 'BACKUP_EXTRA_ARGS=(--dry-run)'
    run_backup
    assert_rc 1
    assert_log "without saving anything"
    cfg 'BACKUP_EXTRA_ARGS=(--host other)'
    run_backup
    assert_rc 1
    assert_log "set that instead"
}

test_relative_paths_refused() {
    new_env "${FUNCNAME[0]}"
    cfg 'LOCAL_REPO=rel-repo'
    ( cd "${T}/run" && run_backup; exit "${RC}" ); RC=$?
    assert_rc 1
    [[ ! -e "${T}/run/rel-repo" ]] || fail_check "a repository was created in the working directory"
}

test_same_repo_twice_refused() {
    new_env "${FUNCNAME[0]}"
    add_target t "TARGET_T_REPO=${T}/targets/../local-repo" "TARGET_T_PASSWORD_FILE=${T}/etc/local.pass"
    run_backup
    assert_rc 1
    assert_log "is already used by LOCAL_REPO"
}

test_symlink_source_refused() {
    # With a trailing slash restic "succeeded" and stored only the link.
    new_env "${FUNCNAME[0]}"
    mv "${T}/src" "${T}/real"; ln -s "${T}/real" "${T}/src"
    cfg "BACKUP_SOURCE=${T}/src/"
    run_backup
    assert_rc 1
    assert_log "is a symlink"
    assert_log "Use ${T}/real"
}

test_local_tmp_mode_untouched() {
    new_env "${FUNCNAME[0]}"
    mkdir -m 1777 "${T}/tmp"
    run_backup
    assert_rc 0
    assert_eq "$(stat -c %a "${T}/tmp")" 1777 "mode of an existing LOCAL_TMP"
    assert_empty_dir "${T}/tmp"
}

test_own_repos_excluded_from_backup() {
    new_env "${FUNCNAME[0]}"
    add_target t "LOCAL_REPO=${T}/src/re[po]" "TARGET_T_REPO=${T}/src/docs/target-repo"
    run_backup; run_backup
    assert_rc 0
    local listing
    listing="$(RESTIC_CACHE_DIR="${T}/cache" "${REAL_RESTIC}" -r "${T}/src/re[po]" --password-file "${T}/etc/local.pass" ls latest)"
    grep -qF "/src/docs/a.txt" <<< "${listing}" || fail_check "source files missing"
    ! grep -qE 'src/re\[po\]|target-repo' <<< "${listing}" || fail_check "a repository was backed up into itself"
}

test_required_mount_missing_refused() {
    new_env "${FUNCNAME[0]}"
    mkdir -p "${T}/src/share"
    cfg "REQUIRED_MOUNTS=(${T}/src/share)"
    run_backup
    assert_rc 1
    assert_log "(REQUIRED_MOUNTS) is not mounted"
    mount_tmpfs "${T}/src/share"
    run_backup
    assert_rc 0
}

test_killed_run_reported_by_next() {
    new_env "${FUNCNAME[0]}"
    start_until_check
    kill_run
    run_backup
    assert_rc 0
    assert_log "was killed before it could report"
    assert_mail "WARNING"
    : > "${T}/notify.log"
    run_backup
    assert_notify success
}

test_shrink_warning_survives_killed_run() {
    # Run 2 saves a shrunken snapshot and is killed before reporting. That
    # snapshot is run 3's parent, and run 3 must still not prune.
    new_env "${FUNCNAME[0]}"
    local i
    for i in {1..10}; do echo "${i}" > "${T}/src/docs/f${i}"; done
    cfg 'KEEP_DAILY=1'
    run_backup
    rm -f "${T}"/src/docs/f* "${T}/restic-calls.log"
    start_until_check
    kill_run
    run_backup
    assert_rc 0
    assert_eq "$(snapshot_count "${T}/local-repo")" 3 "local snapshots (none pruned)"
}

test_shrink_hold_lasts_until_files_are_back() {
    # An outage of several nights: from the second one on, the parent is as
    # small as the new snapshot. Used to be "OK", and pruned the good ones.
    new_env "${FUNCNAME[0]}"
    local i
    for i in {1..10}; do echo "${i}" > "${T}/src/docs/f${i}"; done
    cfg 'KEEP_DAILY=1'
    run_backup
    mv "${T}/src/docs" "${T}/away"
    run_backup; run_backup
    : > "${T}/notify.log"
    run_backup
    assert_notify warning
    assert_log "the last normal one had 12"
    assert_log ", since 20"
    assert_eq "$(snapshot_count "${T}/local-repo")" 4 "local snapshots (none pruned)"
    mv "${T}/away" "${T}/src/docs"
    run_backup
    assert_notify success
    assert_eq "$(snapshot_count "${T}/local-repo")" 1 "retention resumes"
}

test_shrink_hold_survives_failed_backup() {
    # Night 3 of an outage: the backup itself fails, so there is no new
    # snapshot to compare. The targets must still not prune.
    new_env "${FUNCNAME[0]}"
    add_target t 'KEEP_DAILY=1'
    local i
    for i in {1..10}; do echo "${i}" > "${T}/src/docs/f${i}"; done
    run_backup
    rm -rf "${T}/src/docs"
    run_backup
    rm -f "${T}/src/b.txt"
    run_backup
    assert_rc 1
    assert_log "is an empty directory"
    assert_eq "$(snapshot_count "${T}/targets/t" "${T}/etc/target.pass")" 2 "target snapshots (none pruned)"
    # Guard switched off: no hold either.
    cfg 'SHRINK_GUARD_PERCENT=0'
    run_backup
    assert_eq "$(snapshot_count "${T}/targets/t" "${T}/etc/target.pass")" 1 "target snapshots with the guard off"
}

test_accept_shrink() {
    new_env "${FUNCNAME[0]}"
    local i
    for i in {1..10}; do echo "${i}" > "${T}/src/docs/f${i}"; done
    cfg 'KEEP_DAILY=1'
    run_backup --accept-shrink
    assert_rc 0
    grep -q "Nothing to accept" "${T}/stdout" || fail_check "accepted without a hold"
    run_backup
    rm -rf "${T}/src/docs"
    run_backup
    assert_log "--accept-shrink ${T}/etc/backup.env"
    : > "${T}/notify.log"
    run_backup --accept-shrink
    assert_rc 0
    [[ ! -s "${T}/notify.log" ]] || fail_check "--accept-shrink sent a report"
    run_backup
    assert_notify success
    assert_eq "$(snapshot_count "${T}/local-repo")" 1 "retention resumes"
}

test_shrink_hold_copies_only_what_target_keeps() {
    new_env "${FUNCNAME[0]}"
    add_target t 'KEEP_DAILY=30' 'TARGET_T_KEEP_DAILY=2'
    local_restic init -q >/dev/null
    local d
    for d in {1..10}; do echo "${d}" > "${T}/src/docs/f${d}"; done
    for d in 5 4 3 2 1; do
        echo "${d}" > "${T}/src/changing"
        local_restic backup -q --tag daily --host testhost --time "$(date -d "${d} days ago" '+%Y-%m-%d %H:%M:%S')" "${T}/src" >/dev/null
    done
    run_backup
    assert_eq "$(snapshot_count "${T}/targets/t" "${T}/etc/target.pass")" 2 "target snapshots"
    rm -rf "${T}/src/docs"
    run_backup
    assert_log "Retention is SKIPPED on every repository this run"
    assert_eq "$(snapshot_count "${T}/targets/t" "${T}/etc/target.pass")" 3 "target snapshots (only the new one added)"
}

test_dead_mount_does_not_block_other_targets() {
    new_env "${FUNCNAME[0]}"
    mount_dead "${T}/targets/nas" || return
    cfg 'ENABLED_TARGETS="nas ok"' \
        "TARGET_NAS_TYPE=path" "TARGET_NAS_REPO=${T}/targets/nas/repo" \
        "TARGET_NAS_PASSWORD_FILE=${T}/etc/target.pass" "TARGET_NAS_MOUNTPOINT=${T}/targets/nas" \
        "TARGET_OK_TYPE=path" "TARGET_OK_REPO=${T}/targets/ok" "TARGET_OK_PASSWORD_FILE=${T}/etc/target.pass"
    RUN_LIMIT=90 run_backup
    assert_log "${T}/targets/nas does not respond"
    assert_eq "$(snapshot_count "${T}/targets/ok" "${T}/etc/target.pass")" 1 "snapshots on the target after it"
    assert_mail "FAILED (1 of 5 steps)"
}

test_dead_source_reported() {
    new_env "${FUNCNAME[0]}"
    mount_dead "${T}/share" || return
    cfg "BACKUP_SOURCE=(${T}/src ${T}/share)"
    RUN_LIMIT=60 run_backup
    assert_rc 1
    assert_log "${T}/share does not respond"
    assert_mail "FAILED -- backup did not start"
}

test_target_timeout() {
    # A server that dies in mid-copy.
    new_env "${FUNCNAME[0]}"
    cfg 'ENABLED_TARGETS="t"' "TARGET_T_TYPE=path" "TARGET_T_REPO=${T}/targets/t" \
        "TARGET_T_PASSWORD_FILE=${T}/etc/target.pass"
    run_backup
    # Not tighter: opening a repository takes seconds on a busy machine.
    cfg "TARGET_T_TIMEOUT=20"
    touch "${T}/slow_copy"
    run_backup
    assert_rc 1
    assert_log "stopped by the time limit of 20s"
    assert_log "[t] ERROR: copy failed"
    assert_log "local repository check: OK"
    rm "${T}/slow_copy"
    run_backup
    assert_rc 0
    # The first and the newest: forget keeps the oldest while a tier isn't full.
    assert_eq "$(snapshot_count "${T}/targets/t" "${T}/etc/target.pass")" 2 "target snapshots"
}

test_full_disk_recovers() {
    # Local retention waited for a target until the disk was full. It was
    # skipped after a failed backup, so nothing ever freed any space. restic's
    # temp files are on that disk too, so without other space no copy works.
    new_env "${FUNCNAME[0]}"
    mkdir -p "${T}/disk" "${T}/targets/nas"
    mount -t tmpfs -o size=70m tmpfs "${T}/disk"
    MOUNTS+=("${T}/disk")
    add_target nas "TARGET_NAS_REPO=${T}/targets/nas/repo" "TARGET_NAS_MOUNTPOINT=${T}/targets/nas" \
        "LOCAL_REPO=${T}/disk/repo" "LOCAL_TMP=${T}/disk/tmp" 'KEEP_DAILY=1'
    local _
    for _ in 1 2 3 4 5; do
        head -c 18M /dev/urandom > "${T}/src/big"
        run_backup
    done
    assert_log "no space left on device"
    mount_tmpfs "${T}/targets/nas"
    run_backup    # may still fail, but frees space
    assert_log "[local] Retention/prune complete."
    run_backup
    assert_rc 0
}

test_leftovers_of_full_disk_removed() {
    # A backup that ran out of space leaves packs no snapshot uses. `forget
    # --prune` ignored them when there was no snapshot to forget. Target down.
    new_env "${FUNCNAME[0]}"
    add_target nas "TARGET_NAS_REPO=${T}/targets/nas/repo" "TARGET_NAS_MOUNTPOINT=${T}/targets/nas"
    run_backup
    local id pack
    id="$(head -c 1M /dev/urandom | tee "${T}/pack" | sha256sum | cut -c 1-64)"
    pack="${T}/local-repo/data/${id:0:2}/${id}"
    mkdir -p "${pack%/*}"; mv "${T}/pack" "${pack}"
    touch "${T}/no_space"
    run_backup
    assert_rc 1
    [[ ! -e "${pack}" ]] || fail_check "leftover pack is still there"
    assert_eq "$(snapshot_count "${T}/local-repo")" 1 "local snapshots (untouched)"
}

test_undelivered_report_mentioned_by_next_run() {
    # The outage that fails the run also stops its report.
    new_env "${FUNCNAME[0]}"
    cfg 'AUTO_INIT=no' 'NOTIFY_CMD=false' 'MAIL_ON_WARNING=no'
    mv "${T}/bin/mail" "${T}/mail.ok"
    printf '#!/bin/sh\ncat >/dev/null; exit 1\n' > "${T}/bin/mail"; chmod 755 "${T}/bin/mail"
    run_backup
    assert_rc 1
    mv "${T}/mail.ok" "${T}/bin/mail"
    cfg 'AUTO_INIT=yes'
    run_backup
    assert_rc 0
    assert_log "1 earlier report(s) could not be delivered, the last: 20"
    assert_mail "WARNING"
    rm "${T}/mail.out"
    run_backup
    assert_no_mail
}

test_sigterm_during_final_report() {
    # Used to send a second report saying the finished run was interrupted.
    new_env "${FUNCNAME[0]}"
    cfg "NOTIFY_CMD='echo \"\${RB_STATUS}\" >> \"${T}/n.log\"; sleep 3; echo done >> \"${T}/n.log\"'"
    PATH="${T}/bin:${PATH}" RESTIC_CACHE_DIR="${T}/cache" \
        "${SCRIPT}" "${T}/etc/backup.env" > "${T}/stdout" 2>&1 < /dev/null &
    local pid=$! _
    for _ in {1..400}; do [[ -s "${T}/n.log" ]] && break; sleep 0.1; done
    kill -TERM "${pid}"
    wait "${pid}"; RC=$?
    assert_rc 0
    assert_eq "$(tr '\n' ' ' < "${T}/n.log")" "success done " "reports"
    assert_no_mail
}

test_enabled_targets_never_set_warns() {
    new_env "${FUNCNAME[0]}"
    add_target t
    sed -i 's/^ENABLED_TARGETS=/TARGETS=/' "${T}/etc/backup.env"
    run_backup
    assert_log "never sets ENABLED_TARGETS"
    assert_notify warning
    : > "${T}/notify.log"
    cfg 'ENABLED_TARGETS=()'
    run_backup
    assert_notify success
}

test_vanished_repo_not_recreated() {
    # E.g. the wrong disk mounted at the right place.
    new_env "${FUNCNAME[0]}"
    add_target t
    run_backup
    rm -rf "${T}/targets/t"
    run_backup
    assert_rc 1
    assert_log "refusing to create a new one"
    [[ ! -e "${T}/targets/t" ]] || fail_check "a new repository was created"
    run_backup --validate
    assert_rc 1
    sed -i '\#/targets/t$#d' "${T}/state/known-repos"
    run_backup
    assert_rc 0
}

test_unwritable_state_dir_only_warns() {
    new_env "${FUNCNAME[0]}"
    cfg 'STATE_DIR=/proc/restic-backup-test'
    run_backup
    assert_rc 0
    assert_log "STATE_DIR /proc/restic-backup-test is not writable"
    assert_notify warning
}

test_sigterm_to_script_only() {
    # `docker stop` / `kill PID`: only the script gets the signal.
    new_env "${FUNCNAME[0]}"
    start_until_check
    local start; start="$(date +%s)"
    kill -TERM "${BG_PID}"
    wait "${BG_PID}"; RC=$?
    assert_rc 143
    (( $(date +%s) - start < 15 )) || fail_check "took $(( $(date +%s) - start ))s to react"
    assert_mail "FAILED -- interrupted (SIGTERM)"
    assert_eq "$(grep -c '^SUBJECT' "${T}/mail.out")" 1 "reports sent"
    ! pgrep -f -- "${T}/bin/restic" >/dev/null || fail_check "restic still running"
    flock -n "${T}/run/lock" true || fail_check "run lock still held"
    rm -f "${T}/slow_check"
    run_backup
    assert_no_log "was killed before it could report"
}

test_closed_stdout_does_not_kill_backup() {
    new_env "${FUNCNAME[0]}"
    ( run_backup_to_closed_pipe; echo "${RC}" > "${T}/rc" ) | true
    RC="$(cat "${T}/rc")"
    assert_rc 0
    assert_eq "$(snapshot_count "${T}/local-repo")" 1 "local snapshots"
}
run_backup_to_closed_pipe() {
    sleep 0.5
    env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY PATH="${T}/bin:${PATH}" RESTIC_CACHE_DIR="${T}/cache" \
        "${SCRIPT}" "${T}/etc/backup.env" 2>/dev/null
    RC=$?
}

test_quiet_restic_disables_guard_loudly() {
    new_env "${FUNCNAME[0]}"
    cfg 'BACKUP_EXTRA_ARGS=(--quiet)'
    run_backup
    assert_rc 0
    assert_log "the shrink guard could not run"
    assert_notify warning
}

test_future_snapshot_on_target_only() {
    # The local repo is clean, the target is not: keep-daily 1 would keep the
    # future snapshot and delete the one just copied.
    new_env "${FUNCNAME[0]}"
    add_target t 'KEEP_DAILY=1'
    target_restic t init -q >/dev/null
    target_restic t backup -q --tag daily --host testhost --time "$(date -d '2 days' '+%Y-%m-%d %H:%M:%S')" "${T}/src" >/dev/null
    run_backup
    assert_rc 0
    assert_log "holds a snapshot from the future"
    assert_eq "$(snapshot_count "${T}/targets/t" "${T}/etc/target.pass")" 2 "target snapshots (new one kept)"
    assert_notify warning
}

test_unparseable_snapshot_times_warn() {
    # A `date` that can't parse restic's timestamps must not turn the clock
    # checks into silent no-ops.
    new_env "${FUNCNAME[0]}"
    run_backup
    cat > "${T}/bin/date" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == -d && "$2" != @* ]] && { echo "date: invalid date" >&2; exit 1; }
exec /usr/bin/date "$@"
EOF
    chmod 755 "${T}/bin/date"
    run_backup
    assert_rc 0
    assert_log "snapshot timestamps could not be read"
    assert_notify warning
}

test_conflicting_restic_env_ignored() {
    new_env "${FUNCNAME[0]}"
    export RESTIC_PASSWORD_COMMAND='echo x' RESTIC_REPOSITORY_FILE=/nope
    run_backup
    unset RESTIC_PASSWORD_COMMAND RESTIC_REPOSITORY_FILE
    assert_rc 0
}

test_changed_sources_warn_once() {
    new_env "${FUNCNAME[0]}"
    mkdir -p "${T}/src2"; echo x > "${T}/src2/x"
    cfg "BACKUP_SOURCE=(${T}/src ${T}/src2)" "SHRINK_GUARD_PERCENT=0"
    run_backup
    assert_rc 0
    # The same paths, written differently: still the same history for restic.
    cfg "BACKUP_SOURCE=(${T}/src2/ ${T}/src)"
    run_backup
    assert_no_log "BACKUP_SOURCE changed"
    cfg "BACKUP_SOURCE=${T}/src"
    run_backup
    assert_rc 0
    assert_log "BACKUP_SOURCE changed (it was: ${T}/src, ${T}/src2)"
    assert_eq "$(tail -n 1 "${T}/notify.log" | cut -d'|' -f1)" warning "status of the run after the change"
    run_backup
    assert_eq "$(tail -n 1 "${T}/notify.log" | cut -d'|' -f1)" success "status of the run after that"
    assert_eq "$(grep -c "BACKUP_SOURCE changed" "${T}/log/backup.log")" 1 "times it was mentioned"
    # What the warning is about, and the way out of it in docs/CONFIGURATION.md.
    local id
    id="$(local_restic snapshots --json --path "${T}/src2" 2>/dev/null | grep -o '"short_id":"[0-9a-f]*"' | tail -n 1 | cut -d'"' -f4)"
    [[ -n "${id}" ]] || fail_check "the old set's snapshot should still be there"
}

test_restic_variable_without_export_warns() {
    new_env "${FUNCNAME[0]}"
    cfg "RESTIC_COMPRESSION=max" "RESTIC_HOSTNAME=other" "export RESTIC_PACK_SIZE=32" "RESTIC_PASSWORD=ignored"
    run_backup
    assert_rc 0
    assert_log "sets RESTIC_COMPRESSION without 'export'"
    assert_log "sets RESTIC_HOSTNAME without 'export'"
    assert_notify warning
    local v
    for v in RESTIC_PACK_SIZE RESTIC_HOST RESTIC_BIN RESTIC_PASSWORD; do assert_no_log "sets ${v} "; done
}

# verify_age LABEL DAYS [PART] -- pretend LABEL was last verified DAYS ago.
verify_age() {
    local file t
    file="$(echo "${T}"/state/*.verify)"
    t=$(( $(date +%s) - $2 * 86400 ))
    awk -v l="$1" -v t="${t}" -v part="${3:-}" '$1 == l {$2 = t; $3 = t; if (part) $4 = part} {print}' "${file}" > "${file}.t"
    mv "${file}.t" "${file}"
}

test_verify_takes_turns() {
    new_env "${FUNCNAME[0]}"
    add_target nas
    add_target skipped "TARGET_SKIPPED_VERIFY=no" "ENABLED_TARGETS='nas skipped'"
    run_backup
    assert_no_log "[verify]"
    cfg "VERIFY_EVERY_DAYS=7"
    run_backup
    assert_log "reading part 1 of 52"
    assert_log "verify local: OK"
    assert_no_log "verify nas"
    run_backup
    assert_log "verify nas: OK"
    run_backup
    assert_eq "$(grep -c "reading part" "${T}/log/backup.log")" 2 "verifications while none is due"
    verify_age local 8
    verify_age target:nas 9 52
    run_backup
    assert_log "Checking ${T}/targets/nas and reading part 1 of 52"
    run_backup
    assert_log "Checking ${T}/local-repo and reading part 2 of 52"
    assert_no_log "targets/skipped and reading"
    assert_notify success
}

test_verify_finds_rot_and_moves_on() {
    new_env "${FUNCNAME[0]}"
    head -c 3000000 /dev/urandom > "${T}/src/big"
    add_target nas
    cfg "VERIFY_EVERY_DAYS=7" "VERIFY_PARTS=1"
    run_backup
    local pack
    pack="$(find "${T}/targets/nas/data" -type f -size +1M | head -n 1)"
    chmod u+w "${pack}"
    printf 'rotten' | dd of="${pack}" bs=1 seek=500000 conv=notrunc status=none
    run_backup
    assert_rc 1
    assert_log "[verify] ERROR: ${T}/targets/nas FAILED the check"
    assert_log "target nas: OK"
    assert_log "verify nas: FAILED"
    # The broken one stays due, but the other one gets its turn first.
    verify_age local 8
    run_backup
    assert_rc 0
    assert_eq "$(grep "reading part" "${T}/log/backup.log" | tail -n 1 | grep -c local-repo)" 1 "local verified next"
}

test_verify_time_limit_is_a_warning() {
    new_env "${FUNCNAME[0]}"
    cat > "${T}/bin/restic" <<EOF
#!/usr/bin/env bash
case "\$*" in *read-data-subset*) exec sleep 30 ;; esac
exec "${REAL_RESTIC}" "\$@"
EOF
    cfg "VERIFY_EVERY_DAYS=7" "VERIFY_TIMEOUT=1"
    run_backup
    assert_rc 0
    assert_log "was not verified within 1s"
    assert_notify warning
}

test_verify_settings_checked() {
    new_env "${FUNCNAME[0]}"
    cfg "VERIFY_EVERY_DAYS=7" "VERIFY_PARTS=300"
    run_backup
    assert_rc 1
    assert_log "VERIFY_PARTS must be 1-256, got 300"
}

test_status() {
    new_env "${FUNCNAME[0]}"
    add_target nas
    add_target nfs "TARGET_NFS_MOUNTPOINT=${T}/targets" "ENABLED_TARGETS='nas nfs'"
    cfg "VERIFY_EVERY_DAYS=7"
    run_backup --status
    assert_rc 1
    assert_stdout "Last run: none recorded"
    [[ ! -e "${T}/state" && ! -e "${T}/local-repo" ]] || fail_check "--status created something"
    run_backup
    assert_rc 1
    local log_before
    log_before="$(md5sum "${T}/log/backup.log" "${T}"/state/* "${T}/notify.log" "${T}/mail.out")"
    run_backup --status
    assert_rc 1
    assert_stdout "Last run: .* ago, took .*: FAILED (1 of"
    assert_stdout "  target nfs: FAILED"
    assert_stdout "^local  *$(date +%Y-%m-)[0-9: ]*  *[0-9]* seconds\?  *1  *[0-9]* seconds\? ago"
    assert_stdout "^nas  .* 1  *never"
    assert_stdout "^nfs  *NOT REACHABLE"
    assert_stdout "ERROR: refusing to touch"
    if grep -q "is mounted\|target nas: OK" "${T}/stdout"; then fail_check "--status shows more than it should"; fi
    assert_eq "$(md5sum "${T}/log/backup.log" "${T}"/state/* "${T}/notify.log" "${T}/mail.out")" "${log_before}" "files after --status"
}

test_status_all_good() {
    new_env "${FUNCNAME[0]}"
    add_target nas
    run_backup
    run_backup
    run_backup --status
    assert_rc 0
    assert_stdout "Last run: .*: OK ("
    assert_stdout "^nas  .* 2  *never"
    # A source that went away doesn't hide the state of the backups.
    rm -r "${T}/src"
    run_backup --status
    assert_rc 0
    # Wrong password: said so, and the other rows still come.
    echo wrong > "${T}/etc/target.pass"
    run_backup --status
    assert_rc 1
    assert_stdout "^nas  *NOT READABLE"
    assert_stdout "ERROR: could not list the snapshots: .*wrong password"
}

test_status_while_running_and_after_kill() {
    new_env "${FUNCNAME[0]}"
    run_backup
    date > "$(echo "${T}"/state/*.last | sed 's/last$/running/')"
    ( exec 200> "${T}/run/lock"; flock 200; sleep 15 ) &
    sleep 0.5
    run_backup --status
    assert_rc 0
    assert_stdout "A backup is running now, since"
    wait
    run_backup --status
    assert_rc 1
    assert_stdout "was killed before it could report"
}

# ---- Runner ---------------------------------------------------------------------------
echo "restic-backup.sh tests -- $("${REAL_RESTIC}" version)"
declare -a TESTS=()
if (( $# > 0 )); then
    TESTS=("$@")
else
    mapfile -t TESTS < <(declare -F | awk '{print $3}' | grep '^test_')
fi

for t in "${TESTS[@]}"; do
    CURRENT_OK=1
    printf '  %-52s ' "${t}"
    "${t}" > "${WORK}/${t}.trace" 2>&1
    if (( CURRENT_OK )); then
        echo "ok"
        PASS=$((PASS + 1))
    else
        echo "FAILED"
        sed 's/^/    /' "${WORK}/${t}.trace"
        echo "    --- script output (last 15 lines) ---"
        tail -n 15 "${T}/stdout" 2>/dev/null | sed 's/^/    /'
        FAIL=$((FAIL + 1))
        FAILED_TESTS+=("${t}")
    fi
done

echo
echo "${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
