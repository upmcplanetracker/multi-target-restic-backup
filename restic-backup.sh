#!/usr/bin/env bash
#
# restic-backup.sh -- config-driven, multi-target restic backup orchestrator.
#
# Backs up one or more directories to a LOCAL restic repository, copies the
# snapshots to any number of additional targets (another mounted path,
# S3-compatible storage, or any other restic backend) and applies retention
# there, then applies retention to the local repository (after the targets,
# so nothing is pruned before a reachable target has it). Finally checks
# the local repository and, if VERIFY_EVERY_DAYS is set, reads back part of
# the data of one repository.
#
# Design rules:
#   - Every step (local backup, each target, local retention, the check) is an independent
#     module run in a subshell. One step failing never stops the others, and
#     nothing a module does (sourced credentials, `set +e`) leaks out of it.
#   - A repository is only ever `restic init`ed when restic itself reports
#     that it does not exist (exit code 10). A wrong password, a network
#     error or an unmounted NAS is reported as an error, never "fixed" by
#     creating a new empty repository.
#   - A `path` target with a MOUNTPOINT is refused unless something is really
#     mounted there (optionally of a given filesystem type), so a repository
#     is never created inside an empty local mount-point directory. Dead
#     systemd automounts can optionally be recovered.
#   - Nothing that looks like an outage may prune real snapshots: an empty
#     source directory fails the backup, and retention is skipped when the
#     clock is behind the newest snapshot. A repository that existed on an
#     earlier run and is suddenly gone is an error, not a reason to init.
#   - Every run ends in exactly one status: success, warning or failure, and
#     is reported once (email / NOTIFY_CMD / healthcheck ping, as configured).
#     A run that could not report (SIGKILL, power loss, container restart)
#     is reported by the next one.
#
# Usage:
#   restic-backup.sh [CONFIG]              run a backup
#   restic-backup.sh --validate [CONFIG]   check config, secrets, mounts and
#                                          repo access without backing up
#   restic-backup.sh --status [CONFIG]     last run, age of the newest snapshot
#                                          in each repository
#   restic-backup.sh --accept-shrink [CONFIG]   end a shrink-guard hold
#   restic-backup.sh --help | --version
#
# CONFIG defaults to $RESTIC_BACKUP_CONFIG, then /etc/restic-backup.env.
# See .env.example for every setting. Requires bash 4.4+, restic 0.17+.

# Many functions are only called through traps or run_module:
# shellcheck disable=SC2317,SC2329

set -euo pipefail

readonly SCRIPT_VERSION="2.4.0"
readonly RESTIC_MIN_VERSION="0.17.0"

# Module return codes. Modules run in subshells, so the exit status is the
# only way they can report back.
readonly RC_OK=0
readonly RC_FAIL=1
readonly RC_WARN=2
readonly RC_SKIP=3   # step deliberately not run; neither failure nor warning
readonly RC_CLOCK=4  # snapshot sanity: clock behind newest snapshot
readonly RC_SHRUNK=5 # local backup: snapshot much smaller than normal
readonly RC_NOSPACE=6 # local backup: failed because the disk is full

# A snapshot this many seconds newer than "now" means the clock went back.
readonly CLOCK_SKEW_TOLERANCE=300

# Hostname without depending on the `hostname` binary (absent on some
# minimal systems/containers; an empty RESTIC_HOST makes `restic copy` and
# `forget` silently match nothing).
HOST_NAME="$(uname -n 2>/dev/null || true)"
readonly HOST_NAME

# ---- Command line -------------------------------------------------------------
usage() {
    cat <<'EOF'
Usage: restic-backup.sh [--validate | --status | --accept-shrink] [CONFIG]

  CONFIG        Config file (default: $RESTIC_BACKUP_CONFIG, then
                /etc/restic-backup.env)
  --validate    Check config, secret files, mounts and repository access,
                then exit. Backs nothing up, initializes nothing, sends no
                notifications (with AUTOMOUNT_RECOVER=yes it may start a
                target's automount). Exit 0 = all good, 1 = problems found.
  --status      Show how the last run went and, for each repository, its newest
                snapshot and when its data was last verified. Changes nothing
                (with AUTOMOUNT_RECOVER=yes it may start a target's
                automount). Exit 1 = the last run failed, or a repository
                can't be read or has no snapshot.
  --accept-shrink
                The files the shrink guard reported missing were removed on
                purpose: the next run takes the current state as normal and
                retention resumes. Then exit.
  --help        Show this help
  --version     Show the script version
EOF
}

MODE="backup"
CONFIG_ARG=""
while (( $# > 0 )); do
    case "$1" in
        --validate) MODE="validate" ;;
        --status) MODE="status" ;;
        --accept-shrink) MODE="accept-shrink" ;;
        --help|-h) usage; exit 0 ;;
        --version) echo "restic-backup.sh ${SCRIPT_VERSION}"; exit 0 ;;
        -*) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
        *)
            if [[ -n "${CONFIG_ARG}" ]]; then
                echo "ERROR: more than one config file given" >&2
                exit 2
            fi
            CONFIG_ARG="$1"
            ;;
    esac
    shift
done
readonly MODE

if [[ "${EUID}" -ne 0 ]]; then
    echo "ERROR: must run as root (needed to read secret files and preserve ownership/ACLs)" >&2
    exit 1
fi

# ---- File safety ---------------------------------------------------------------

# assert_safe_to_source PATH
# Prints a reason and returns 1 unless PATH is a regular, non-symlink file
# owned by root and not writable by group/other. Applied to every file this
# script sources (executes as root) or reads a secret from.
assert_safe_to_source() {
    local path="$1"
    local owner_uid perms

    if [[ -L "${path}" ]]; then
        printf 'is a symlink -- refusing to use it (possible tampering)'
        return 1
    fi
    if [[ ! -f "${path}" ]]; then
        printf 'is missing or not a regular file'
        return 1
    fi
    if ! owner_uid="$(stat -c '%u' "${path}" 2>/dev/null)"; then
        printf 'could not be stat()ed'
        return 1
    fi
    if [[ "${owner_uid}" -ne 0 ]]; then
        printf 'is not owned by root (uid %s) -- run: chown root:root %q && chmod 600 %q' \
            "${owner_uid}" "${path}" "${path}"
        return 1
    fi
    if ! perms="$(stat -c '%a' "${path}" 2>/dev/null)"; then
        printf 'permissions could not be read'
        return 1
    fi
    if (( (8#${perms} & 8#022) != 0 )); then
        printf 'is group- or other-writable (mode %s) -- run: chmod 600 %q' "${perms}" "${path}"
        return 1
    fi
    return 0
}

# has_cr PATH -- true if PATH contains a carriage return. A CRLF config or
# env file (edited on Windows) gives every value a trailing \r: LOCAL_REPO
# then names a different, non-existent directory and gets a fresh repo.
has_cr() {
    grep -q $'\r' "$1" 2>/dev/null
}

# is_world_readable PATH -- true if "other" has read permission.
is_world_readable() {
    local perms
    perms="$(stat -c '%a' "$1" 2>/dev/null)" || return 1
    (( (8#${perms} & 8#004) != 0 ))
}

# ---- Load config ---------------------------------------------------------------
CONFIG_FILE="${CONFIG_ARG:-${RESTIC_BACKUP_CONFIG:-/etc/restic-backup.env}}"
readonly CONFIG_FILE

if [[ ! -e "${CONFIG_FILE}" ]]; then
    echo "ERROR: config file not found: ${CONFIG_FILE}" >&2
    echo "Copy .env.example to ${CONFIG_FILE} (or pass a path, or set RESTIC_BACKUP_CONFIG) and edit it." >&2
    exit 1
fi
if ! reason="$(assert_safe_to_source "${CONFIG_FILE}")"; then
    echo "ERROR: ${CONFIG_FILE} ${reason}" >&2
    exit 1
fi
if has_cr "${CONFIG_FILE}"; then
    printf 'ERROR: %s has Windows (CRLF) line endings -- run: sed -i %q %q\n' "${CONFIG_FILE}" 's/\r$//' "${CONFIG_FILE}" >&2
    exit 1
fi

# Source the config without letting an error in it kill the script before
# notifications exist: failing commands are recorded (ERR trap) and
# reported by preflight through whatever MAIL_TO / HEALTHCHECK_URL /
# NOTIFY_CMD did load. A syntax error stops sourcing at that line; the
# settings above it are kept.
declare -a CONFIG_ERRORS=()

# exit_guard_on / exit_guard_off -- while a config or env file is being
# sourced, `exit` in it must not end this script: `exit 0` in the config
# would be a silent "successful" run that backed up nothing, and in an
# ENV_FILE a target reported OK that was never copied to.
exit_guard_on() {
    # shellcheck disable=SC2317,SC2329  # called by the sourced file
    exit() { CONFIG_ERRORS+=("line ${BASH_LINENO[0]}: calls 'exit ${1:-}'"); }
}
exit_guard_off() {
    unset -f exit
}

VARS_BEFORE_CONFIG="$(compgen -v)"
exit_guard_on
set +eu
# shellcheck disable=SC2154  # BASH_COMMAND/LINENO are set by bash
trap 'CONFIG_ERRORS+=("line ${LINENO}: ${BASH_COMMAND}")' ERR
# shellcheck disable=SC1090
source "${CONFIG_FILE}"
config_rc=$?
trap - ERR
set -eu
exit_guard_off
VARS_AFTER_CONFIG="$(compgen -v)"
# Drop only this script's own `source "${CONFIG_FILE}"` entry (its status is
# that of the config's last command) -- a `source other-file` that failed
# INSIDE the config must be reported, or its settings silently fall back to
# defaults.
# shellcheck disable=SC2016  # literal text of the command above
mapfile -t CONFIG_ERRORS < <(printf '%s\n' "${CONFIG_ERRORS[@]}" | grep -v -e '^$' -e ': source "${CONFIG_FILE}"$')
if (( config_rc != 0 )) && ! syntax_msg="$(bash -n "${CONFIG_FILE}" 2>&1)"; then
    CONFIG_ERRORS+=("syntax error: ${syntax_msg//$'\n'/ }")
fi
unset config_rc syntax_msg

# BACKUP_SOURCE / BACKUP_EXTRA_ARGS may be plain variables or bash arrays;
# "${X[@]}" yields the right thing for both. Required settings are checked
# in preflight, so a missing one is reported like any other problem.
declare -a SOURCES=()
if [[ -n "${BACKUP_SOURCE+set}" ]]; then
    SOURCES=("${BACKUP_SOURCE[@]}")
fi
declare -a EXTRA_BACKUP_ARGS=()
if [[ -n "${BACKUP_EXTRA_ARGS+set}" ]]; then
    EXTRA_BACKUP_ARGS=("${BACKUP_EXTRA_ARGS[@]}")
fi
declare -a REQUIRED_MOUNT_LIST=()
if [[ -n "${REQUIRED_MOUNTS+set}" ]]; then
    REQUIRED_MOUNT_LIST=("${REQUIRED_MOUNTS[@]}")
fi
# A bash array or a value spread over several lines is flattened to one
# space-separated list; otherwise only its first element / line would be
# used and the remaining targets would silently get no copies.
TARGET_LIST=""
if [[ -n "${ENABLED_TARGETS+set}" ]]; then
    TARGET_LIST="${ENABLED_TARGETS[*]}"
    TARGET_LIST="${TARGET_LIST//[$'\n\t']/ }"
fi
readonly SOURCES EXTRA_BACKUP_ARGS REQUIRED_MOUNT_LIST TARGET_LIST

# Every setting this script knows, to spot misspelled ones.
readonly KNOWN_SETTINGS=" BACKUP_SOURCE BACKUP_EXTRA_ARGS REQUIRED_MOUNTS LOCAL_REPO LOCAL_PASSWORD_FILE \
LOCAL_TMP LOCAL_MOUNTPOINT EXCLUDE_FILE ONE_FILE_SYSTEM LOCK_FILE LOG_FILE STATE_DIR KEEP_DAILY KEEP_WEEKLY \
KEEP_MONTHLY KEEP_YEARLY AUTO_INIT RETRY_LOCK CHECK_READ_DATA_SUBSET ENABLED_TARGETS \
LOCAL_RETENTION_WAITS_FOR_TARGETS SHRINK_GUARD_PERCENT RESTORE_TEST_FILE MOUNT_RECOVER_ATTEMPTS \
MOUNT_TRIGGER_TIMEOUT MOUNT_RETRY_DELAY MOUNT_FALLBACK_TIMEOUT MAIL_TO MAIL_SUBJECT_TAG MAIL_ON_WARNING \
MAIL_ON_SUCCESS NOTIFY_CMD NOTIFY_TIMEOUT HEALTHCHECK_URL VERIFY_EVERY_DAYS VERIFY_PARTS VERIFY_TIMEOUT "
readonly KNOWN_TARGET_KEYS=" TYPE REPO PASSWORD_FILE ENV_FILE MOUNTPOINT MOUNT_FSTYPE AUTOMOUNT_RECOVER CHECK \
TIMEOUT RESTORE_TEST VERIFY KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY KEEP_YEARLY "
# Names set by the config (or files it sources).
declare -a CONFIG_VARS=()
mapfile -t CONFIG_VARS < <(LC_ALL=C comm -13 <(LC_ALL=C sort <<< "${VARS_BEFORE_CONFIG}") \
    <(LC_ALL=C sort <<< "${VARS_AFTER_CONFIG}"))
readonly CONFIG_VARS

readonly LOCAL_REPO="${LOCAL_REPO:-}"
readonly LOCAL_PASSWORD_FILE="${LOCAL_PASSWORD_FILE:-}"
readonly LOCAL_TMP="${LOCAL_TMP:-}"
readonly LOCAL_MOUNTPOINT="${LOCAL_MOUNTPOINT:-}"
readonly EXCLUDE_FILE="${EXCLUDE_FILE:-}"
readonly ONE_FILE_SYSTEM="${ONE_FILE_SYSTEM:-yes}"
readonly LOCK_FILE="${LOCK_FILE:-/run/restic-backup.lock}"
readonly LOG_FILE="${LOG_FILE:-/var/log/restic-backup.log}"
readonly STATE_DIR="${STATE_DIR:-/var/lib/restic-backup}"
readonly RESTIC_TAG="${RESTIC_TAG:-daily}"
readonly RESTIC_HOST="${RESTIC_HOST:-${HOST_NAME}}"
readonly KEEP_DAILY="${KEEP_DAILY:-7}"
readonly KEEP_WEEKLY="${KEEP_WEEKLY:-0}"
readonly KEEP_MONTHLY="${KEEP_MONTHLY:-0}"
readonly KEEP_YEARLY="${KEEP_YEARLY:-0}"
readonly AUTO_INIT="${AUTO_INIT:-yes}"
readonly RETRY_LOCK="${RETRY_LOCK:-10m}"
readonly CHECK_READ_DATA_SUBSET="${CHECK_READ_DATA_SUBSET:-}"
readonly LOCAL_RETENTION_WAITS_FOR_TARGETS="${LOCAL_RETENTION_WAITS_FOR_TARGETS:-yes}"
readonly SHRINK_GUARD_PERCENT="${SHRINK_GUARD_PERCENT:-50}"
readonly RESTORE_TEST_FILE="${RESTORE_TEST_FILE:-}"
readonly VERIFY_EVERY_DAYS="${VERIFY_EVERY_DAYS:-0}"
readonly VERIFY_PARTS="${VERIFY_PARTS:-52}"
readonly VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-14400}"
# --status: seconds a repository may take to list its snapshots.
readonly STATUS_TIMEOUT=120

readonly MOUNT_RECOVER_ATTEMPTS="${MOUNT_RECOVER_ATTEMPTS:-3}"
readonly MOUNT_TRIGGER_TIMEOUT="${MOUNT_TRIGGER_TIMEOUT:-30}"
readonly MOUNT_RETRY_DELAY="${MOUNT_RETRY_DELAY:-5}"
readonly MOUNT_FALLBACK_TIMEOUT="${MOUNT_FALLBACK_TIMEOUT:-60}"
readonly TIMEOUT_KILL_AFTER=10

readonly MAIL_TO="${MAIL_TO:-}"
readonly MAIL_SUBJECT_TAG="${MAIL_SUBJECT_TAG:-[restic-backup ${HOST_NAME}]}"
readonly MAIL_ON_WARNING="${MAIL_ON_WARNING:-yes}"
readonly MAIL_ON_SUCCESS="${MAIL_ON_SUCCESS:-no}"
readonly NOTIFY_CMD="${NOTIFY_CMD:-}"
readonly HEALTHCHECK_URL="${HEALTHCHECK_URL:-}"
readonly NOTIFY_TIMEOUT="${NOTIFY_TIMEOUT:-120}"

RESTIC_BIN="${RESTIC_BIN:-$(command -v restic || echo /usr/bin/restic)}"
MAIL_BIN="$(command -v mail || echo /usr/bin/mail)"
readonly RESTIC_BIN MAIL_BIN
# How restic is called. module_target puts a time limit in front of it.
declare -a RESTIC_RUN=("${RESTIC_BIN}")

# Retry-lock flag shared by every repo-mutating restic command.
declare -a RETRY_LOCK_ARGS=()
if [[ -n "${RETRY_LOCK}" ]]; then
    RETRY_LOCK_ARGS=(--retry-lock "${RETRY_LOCK}")
fi
readonly RETRY_LOCK_ARGS

# Leftovers from an interactive shell or Environment= that contradict the
# -r / --password-file flags used below (restic refuses to start with both).
unset RESTIC_REPOSITORY_FILE RESTIC_PASSWORD RESTIC_PASSWORD_COMMAND \
      RESTIC_FROM_REPOSITORY RESTIC_FROM_REPOSITORY_FILE \
      RESTIC_FROM_PASSWORD RESTIC_FROM_PASSWORD_FILE RESTIC_FROM_PASSWORD_COMMAND
export RESTIC_REPOSITORY="${LOCAL_REPO}"
export RESTIC_PASSWORD_FILE="${LOCAL_PASSWORD_FILE}"

# ---- State -------------------------------------------------------------------
declare -a FAILURES=()
declare -a WARNINGS=()
declare -a MODULE_SUMMARY=()
declare -a TARGETS=()
# Set to "yes" (with a reason) when this run must not forget anything: the
# clock is behind the newest snapshot, or the new snapshot shrank sharply.
RETENTION_BLOCKED="no"
RETENTION_BLOCKED_REASON=""
# "yes" if a target's retention policy can't be trusted to pick what to copy
# (wrong clock, misspelled KEEP_*): then everything is copied.
COPY_ALL="no"
# "yes" once a preflight problem that doesn't stop the run should still make
# its result a warning (a log line alone is never seen when all is "OK").
PREFLIGHT_WARNED="no"
# "yes" once this run has been reported (see on_exit).
REPORTED="no"
# PID of the module subshell currently running (see run_module).
# Temp dir on another disk while the local one is full (see use_spare_tmp).
SPARE_TMP=""
# Extra options for `forget --prune`.
declare -a PRUNE_ARGS=()
MODULE_PID=""
# STATE_DIR files, set by state_init when STATE_DIR is usable.
STATE_RUNNING=""   # exists while a run is in progress
STATE_BASELINE=""  # file count of the last normal snapshot (see shrink_check)
STATE_UNREPORTED="" # reports of earlier runs that could not be delivered
RUN_STARTED="$(date +%s)"
readonly RUN_STARTED
# This run's log lines (backup mode). The report is built from it, so it is
# complete even when LOG_FILE can't be written (full disk, bad path).
RUN_LOG=""

# ---- Logging & notification ----------------------------------------------------

# now_ts -- local time WITH UTC offset, so log lines stay unambiguous across
# DST changes and can be matched against restic snapshot times.
now_ts() {
    date '+%Y-%m-%d %H:%M:%S %z'
}

# mask_secrets TEXT -- TEXT with the password in any scheme://user:password@host
# hidden. A repository may be given that way (rest:https://...), and the log
# ends up in reports, which leave this machine. restic masks its own output.
mask_secrets() {
    if [[ "$1" == *://*:*@* ]]; then
        sed -E 's#(://[^/@:[:space:]]*):[^/[:space:]]*@#\1:***@#g' <<<"$1" 2>/dev/null \
            || printf '(message left out: its password could not be masked)\n'
    else
        printf '%s\n' "$1"
    fi
}

# log MESSAGE -- timestamped, to stdout and (in backup mode) LOG_FILE. With
# --status only warnings and errors, on stderr: stdout is for the table.
# `|| true`: a logging failure (disk full, unwritable log) must never be
# what aborts the script before the real problem gets reported.
log() {
    local line
    line="[$(now_ts)] $(mask_secrets "$*")"
    if [[ "${MODE}" == "validate" ]]; then
        printf '%s\n' "${line}"
    elif [[ "${MODE}" == "status" ]]; then
        [[ ! "$*" =~ ^(\[[^]]+\]\ )?(WARNING|ERROR): ]] || printf '%s\n' "${line#*] }" >&2
    else
        printf '%s\n' "${line}" | tee -ap "${LOG_FILE}" ${RUN_LOG:+"${RUN_LOG}"} 2>/dev/null || true
    fi
}

# preflight_warn MESSAGE -- log a warning that also makes the run's result a
# warning, so it is reported and not only logged.
preflight_warn() {
    log "WARNING: $*"
    PREFLIGHT_WARNED="yes"
}

# block_retention REASON -- no forget/prune on any repository this run.
block_retention() {
    RETENTION_BLOCKED="yes"
    RETENTION_BLOCKED_REASON+="${RETENTION_BLOCKED_REASON:+; }$1"
}

# run_logged CMD... -- run CMD with stdout+stderr appended to the log (and
# to RUN_CAPTURE, if a module set one); returns CMD's own exit status.
# tee must outlive CMD: with -p it survives a closed stdout (`... | head`, a
# dropped SSH session), and it ignores the stop signals systemd sends to the
# whole cgroup. If tee died first, restic would be killed by SIGPIPE in the
# middle of a backup, or before it could remove its lock.
run_logged() {
    if [[ "${MODE}" == "validate" ]]; then
        "$@" 2>&1
        return
    elif [[ "${MODE}" == "status" ]]; then
        "$@" >&2
        return
    fi
    "$@" 2>&1 | (
        trap '' TERM INT HUP
        exec tee -ap "${LOG_FILE}" ${RUN_LOG:+"${RUN_LOG}"} ${RUN_CAPTURE:+"${RUN_CAPTURE}"} 2>/dev/null
    )
    local rc="${PIPESTATUS[0]}"
    # CMD is `timeout -k N LIMIT ...` for commands with a time limit.
    if [[ "$1" == "timeout" ]] && (( rc == 124 || rc == 137 )); then
        log "WARNING: stopped by the time limit of ${4}s"
    fi
    return "${rc}"
}

# log_tail N -- last N lines of this run for notification bodies.
log_tail() {
    if [[ -n "${RUN_LOG}" ]]; then
        tail -n "$1" "${RUN_LOG}" 2>/dev/null && return 0
    fi
    tail -n "$1" "${LOG_FILE}" 2>/dev/null || echo '(log unavailable)'
}

# log_problems -- the WARNING and ERROR lines of THIS run, for the top of a
# report. log_tail misses the early ones (preflight) as soon as restic prints a
# lot. No fallback to LOG_FILE: it holds older runs' warnings too.
# grep -a: without it, a message naming a file with odd characters is dropped.
log_problems() {
    if [[ ! -r "${RUN_LOG}" ]]; then
        printf '  (not available, see %s)\n' "${LOG_FILE}"
        return 0
    fi
    grep -aE '^\[[^]]+\] (\[[^]]+\] )?(WARNING|ERROR): ' "${RUN_LOG}" | sed 's/^/  /' || echo '  (none)'
}

# notifier_run CMD... -- run a notifier (mail, NOTIFY_CMD) bounded by
# NOTIFY_TIMEOUT and with the run lock (fd 200) closed. Without the
# timeout a hung MTA/webhook keeps the run alive until systemd kills it and
# the report is lost; without closing fd 200 anything the notifier leaves
# running in the background holds the lock and blocks the next run.
notifier_run() {
    if command -v timeout >/dev/null 2>&1; then
        timeout -k "${TIMEOUT_KILL_AFTER}" "${NOTIFY_TIMEOUT}" "$@" 200>&-
    else
        "$@" 200>&-
    fi
}

# send_email SUBJECT BODY -- returns 1 if it could not be handed over. printf
# '%s' (not echo -e) so nothing in the body is interpreted as an escape.
send_email() {
    local subject="$1"
    local body="$2"

    if [[ ! -x "${MAIL_BIN}" ]]; then
        log "WARNING: 'mail' binary not found -- skipping email (subject: ${subject})"
        return 1
    fi
    if ! printf '%s\n' "${body}" | notifier_run "${MAIL_BIN}" -s "${MAIL_SUBJECT_TAG} ${subject}" "${MAIL_TO}"; then
        log "WARNING: failed to send email (subject: ${subject})"
        # Also on stderr: systemd keeps that in the journal.
        echo "restic-backup.sh: failed to send email: ${subject}" >&2
        return 1
    fi
}

# url_server URL -- scheme and host of URL, without any login.
url_server() {
    local host="${1#*://}"
    host="${host%%[/?#]*}"
    printf '%s' "${1%%://*}://${host##*@}"
}

# healthcheck_ping SUFFIX [BODY] -- healthchecks.io-style ping. SUFFIX is
# "/start", "" (success) or "/fail". Returns 1 if it did not get through.
healthcheck_ping() {
    local suffix="$1"
    local body="${2:-}"

    if [[ -z "${HEALTHCHECK_URL}" || "${MODE}" == "validate" ]]; then
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1; then
        log "WARNING: HEALTHCHECK_URL set but curl is not installed -- skipping ping"
        return 1
    fi
    # The suffix goes before any query string: .../uuid/fail?rid=1, not
    # .../uuid?rid=1/fail.
    local base="${HEALTHCHECK_URL%%\?*}" query="" url
    [[ "${HEALTHCHECK_URL}" == *\?* ]] && query="?${HEALTHCHECK_URL#*\?}"
    url="${base%/}${suffix}${query}"
    # The URL goes in a config file (escaped for curl): as an argument, any
    # local user could read it with `ps` while the ping runs.
    local quoted="${url//\\/\\\\}"
    quoted="${quoted//\"/\\\"}"
    if ! printf '%s' "${body:0:100000}" | curl -fsS -m 10 --retry 3 -o /dev/null \
        --data-binary @- -K <(printf 'url = "%s"\n' "${quoted}") 2>/dev/null 200>&-; then
        # Not the path: whoever knows it can ping for this machine.
        log "WARNING: healthcheck ping failed (${suffix:-success}; server $(url_server "${url}"))"
        return 1
    fi
}

# remember_run STATUS SUBJECT -- keep this run's result for --status, atomically:
# start and end (epoch), STATUS and SUBJECT, then one line per finished step.
remember_run() {
    local file
    is_abs_path "${STATE_DIR}" || return 0
    file="$(state_path last)"
    (
        umask 077
        mkdir -p -- "${STATE_DIR}" || exit
        {
            printf '%s %s %s %s\n' "${RUN_STARTED}" "$(date +%s)" "$1" "$2"
            (( ${#MODULE_SUMMARY[@]} == 0 )) || printf '%s\n' "${MODULE_SUMMARY[@]}"
        } > "${file}.new" && mv -f -- "${file}.new" "${file}"
    ) 2>/dev/null || true
}

# notify STATUS SUBJECT BODY
# STATUS is success | warning | failure. Emails according to the MAIL_ON_*
# settings (failures always), pings HEALTHCHECK_URL, and runs NOTIFY_CMD
# with RB_STATUS / RB_SUBJECT / RB_HOST in its environment and BODY on stdin.
# If no channel took a warning or failure (the network outage that broke the
# run usually breaks these too), it is kept for the next run to mention.
notify() {
    local status="$1"
    local subject="$2"
    local body="$3"
    local tried="no" delivered="no" file

    REPORTED="yes"
    if [[ "${MODE}" != "backup" ]]; then
        return 0
    fi
    # The work is over, only this (time-limited) report is left: a stop signal
    # now must neither cut it off nor add a second, contradictory one.
    trap '' TERM INT HUP
    remember_run "${status}" "${subject}"

    # A warning that passes on an undelivered failure is always emailed.
    if [[ -n "${MAIL_TO}" ]] && { [[ "${status}" == "failure" || -n "${STATE_UNREPORTED}" ]] \
        || [[ "${status}" == "warning" && "${MAIL_ON_WARNING}" == "yes" ]] \
        || [[ "${status}" == "success" && "${MAIL_ON_SUCCESS}" == "yes" ]]; }; then
        tried="yes"
        send_email "${subject}" "${body}" && delivered="yes"
    fi

    if [[ -n "${HEALTHCHECK_URL}" ]]; then
        tried="yes"
        if [[ "${status}" == "failure" ]]; then
            healthcheck_ping "/fail" "${body}" && delivered="yes"
        else
            healthcheck_ping "" "${body}" && delivered="yes"
        fi
    fi

    if [[ -n "${NOTIFY_CMD}" ]]; then
        tried="yes"
        if printf '%s\n' "${body}" | RB_STATUS="${status}" RB_SUBJECT="${subject}" \
            RB_HOST="${HOST_NAME}" notifier_run bash -c "${NOTIFY_CMD}"; then
            delivered="yes"
        else
            log "WARNING: NOTIFY_CMD exited non-zero or timed out after ${NOTIFY_TIMEOUT}s"
            echo "restic-backup.sh: NOTIFY_CMD failed: ${subject}" >&2
        fi
    fi

    if [[ "${delivered}" == "yes" ]]; then
        # This report mentions the undelivered ones (see state_init).
        [[ -z "${STATE_UNREPORTED}" ]] || rm -f -- "${STATE_UNREPORTED}"
    elif [[ "${tried}" == "yes" && "${status}" != "success" ]] && is_abs_path "${STATE_DIR}"; then
        file="$(state_path unreported)"
        ( umask 077; mkdir -p -- "${STATE_DIR}" && printf '%s: %s\n' "$(now_ts)" "${subject}" >> "${file}" ) 2>/dev/null \
            || log "WARNING: this report was not delivered and could not be kept for the next run"
    fi
    return 0
}

# fail MESSAGE -- preflight only (no module has run yet): report and exit.
# Never call this from inside a module.
fail() {
    local msg
    msg="$(mask_secrets "$1")"
    log "ERROR: ${msg}"
    if [[ "${MODE}" != "backup" ]]; then
        exit 1
    fi
    local body
    body="$(cat <<EOF
restic-backup.sh on ${HOST_NAME} could not start.

Reason: ${msg}

Time: $(now_ts)

--- last 30 log lines ---
$(log_tail 30)
EOF
)"
    notify failure "FAILED -- backup did not start" "${body}"
    exit 1
}

# Backstop for unexpected errors in top-level (non-module) code. Modules
# are subshells invoked as `module || rc=$?`, so this never fires for them.
# shellcheck disable=SC2317,SC2329  # invoked via trap
on_unexpected_error() {
    local line="$1"
    local cmd="$2"
    log "ERROR: unexpected failure at line ${line}: '${cmd}'"
    local body
    body="$(cat <<EOF
restic-backup.sh on ${HOST_NAME} hit an unexpected error outside the per-target modules.

Warnings and errors:
$(log_problems)

Line: ${line}
Command: ${cmd}
Time: $(now_ts)

--- last 40 log lines ---
$(log_tail 40)
EOF
)"
    notify failure "FAILED -- unexpected error" "${body}"
}
trap 'on_unexpected_error "${LINENO}" "${BASH_COMMAND}"' ERR

# descendants PID -- PIDs of all processes below PID (from /proc; pgrep/ps
# may be missing in containers).
descendants() {
    local -A parent=()
    local f stat pid
    local -a queue=("$1")
    for f in /proc/[0-9]*/stat; do
        { stat="$(< "${f}")"; } 2>/dev/null || continue
        pid="${stat%% *}"
        stat="${stat##*) }"      # past "pid (comm) ": "S ppid ..."
        read -r _ stat _ <<< "${stat}"
        parent[${pid}]="${stat}"
    done
    while (( ${#queue[@]} > 0 )); do
        for pid in "${!parent[@]}"; do
            if [[ "${parent[${pid}]}" == "${queue[0]}" ]]; then
                printf '%s\n' "${pid}"
                queue+=("${pid}")
            fi
        done
        queue=("${queue[@]:1}")
    done
}

# stop_module -- terminate the running module and everything it started.
# Needed when only this script is signalled (`docker stop`, plain `kill`):
# restic must neither keep the stop waiting nor go on writing after we have
# reported "interrupted". Gets 10 s to clean up (remove its lock), then KILL.
stop_module() {
    [[ -n "${MODULE_PID}" ]] || return 0
    local -a pids=()
    local pid alive _
    mapfile -t pids < <(descendants "${MODULE_PID}")
    pids+=("${MODULE_PID}")
    kill -TERM "${pids[@]}" 2>/dev/null || true
    for _ in {1..50}; do
        alive="no"
        for pid in "${pids[@]}"; do
            kill -0 "${pid}" 2>/dev/null && alive="yes"
        done
        [[ "${alive}" == "no" ]] && return 0
        sleep 0.2
    done
    kill -KILL "${pids[@]}" 2>/dev/null || true
}

# on_exit STATUS -- last line of defence: clean up, and report any exit that
# was not reported yet (e.g. an unbound variable, which no ERR trap sees).
# shellcheck disable=SC2317,SC2329  # invoked via trap
on_exit() {
    local status="$1"
    trap - ERR
    set +e
    if [[ "${MODE}" == "backup" && "${REPORTED}" != "yes" ]]; then
        log "ERROR: exited unexpectedly with status ${status}"
        notify failure "FAILED -- exited unexpectedly" \
            "restic-backup.sh on ${HOST_NAME} exited unexpectedly (status ${status}). Time: $(now_ts)

Warnings and errors:
$(log_problems)

--- last 40 log lines ---
$(log_tail 40)"
        (( status == 0 )) && status=1
    fi
    # Reported, so the next run need not mention it.
    [[ -n "${STATE_RUNNING}" ]] && rm -f -- "${STATE_RUNNING}"
    [[ -n "${RUN_LOG}" ]] && rm -f -- "${RUN_LOG}" "${RUN_LOG}.backup"
    [[ -n "${SPARE_TMP}" ]] && rm -rf -- "${SPARE_TMP}"
    exit "${status}"
}

# on_signal SIGNAME EXITCODE -- systemd stop/TimeoutStartSec, container
# stop, shutdown, or Ctrl-C. Runs at once, because modules run in the
# background (see run_module).
# shellcheck disable=SC2317,SC2329  # invoked via trap
on_signal() {
    local sig="$1"
    local code="$2"
    trap '' TERM INT HUP
    log "ERROR: received SIG${sig} -- backup interrupted"
    stop_module
    local done_text body
    done_text="$(printf '  %s\n' "${MODULE_SUMMARY[@]:-(no step had finished yet)}")"
    body="$(cat <<EOF
restic-backup.sh on ${HOST_NAME} was interrupted by SIG${sig} before it finished.

Warnings and errors:
$(log_problems)

Steps finished before the interruption:
${done_text}

Time: $(now_ts)

--- last 40 log lines ---
$(log_tail 40)
EOF
)"
    notify failure "FAILED -- interrupted (SIG${sig})" "${body}"
    exit "${code}"
}
trap 'on_signal TERM 143' TERM
trap 'on_signal INT 130' INT
trap 'on_signal HUP 129' HUP

# ---- Generic helpers -----------------------------------------------------------

# version_ge HAVE MIN -- true if version HAVE >= MIN.
version_ge() {
    printf '%s\n%s\n' "$2" "$1" | sort -V -C
}

# is_uint VALUE -- non-negative decimal integer, no leading zeros. "08"
# would be read as (invalid) octal by bash arithmetic: the error is
# swallowed inside modules and that retention tier silently disappears.
is_uint() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,8})$ ]]
}

# is_abs_path VALUE
is_abs_path() {
    [[ "$1" == /* ]]
}

# dir_has_entries DIR [IGNORE] -- true if DIR contains anything other than
# an entry named IGNORE. Does not descend (cheap even on huge trees).
dir_has_entries() {
    local dir="$1"
    local ignore="${2:-}"
    local entry
    while IFS= read -r -d '' entry; do
        [[ -n "${ignore}" && "${entry##*/}" == "${ignore}" ]] && continue
        return 0
    done < <(find "${dir}" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
    return 1
}

# is_yes_no VALUE
is_yes_no() {
    [[ "$1" == "yes" || "$1" == "no" ]]
}

# is_repo_location VALUE -- absolute path or <backend>:... . A relative path
# names a different repository for every working directory (cron, systemd,
# a manual run), each created fresh.
is_repo_location() {
    is_abs_path "$1" || [[ "$1" =~ ^[a-z0-9]+: ]]
}

# path_responds PATH -- false if even listing PATH hangs: a mount whose server
# is gone still counts as mounted, and everything that touches it blocks. fd
# 200 (run lock) closed: a stuck `ls` must not keep the lock.
path_responds() {
    local rc=0
    timeout -k "${TIMEOUT_KILL_AFTER}" "${MOUNT_TRIGGER_TIMEOUT}" ls -A -- "$1" >/dev/null 2>&1 200>&- || rc=$?
    (( rc != 124 && rc != 137 ))
}

# norm_path PATH -- PATH with "..", "." and "//" resolved, textually only:
# symlinks aren't followed, so a dead NFS mount is never touched.
norm_path() {
    realpath -ms -- "$1"
}

# path_within CHILD PARENT -- true if CHILD is PARENT or inside it.
path_within() {
    local child parent
    child="$(norm_path "$1")" && parent="$(norm_path "$2")" || return 1
    [[ "${child%/}/" == "${parent%/}/"* ]]
}

# target_var NAME KEY [DEFAULT] -- value of TARGET_<NAME>_<KEY>.
target_var() {
    local var="TARGET_${1^^}_${2}"
    printf '%s' "${!var:-${3:-}}"
}

# check_secret_file LABEL PATH -- module-safe: log + return 1 if PATH is
# unsafe. World-readable secrets are warned about but still used.
check_secret_file() {
    local label="$1"
    local path="$2"
    local reason

    if ! reason="$(assert_safe_to_source "${path}")"; then
        log "[${label}] ERROR: ${path} ${reason}"
        return 1
    fi
    if is_world_readable "${path}"; then
        log "[${label}] WARNING: ${path} is world-readable -- run: chmod 600 ${path}"
    fi
    return 0
}

# source_env_file LABEL PATH -- safety-check then source PATH with
# `set -a`, so plain NAME=value lines are exported to restic as well as
# `export NAME=value` ones. Call only inside a module subshell.
source_env_file() {
    local label="$1"
    local path="$2"

    if ! check_secret_file "${label}" "${path}"; then
        return 1
    fi
    if has_cr "${path}"; then
        log "[${label}] ERROR: ${path} has Windows (CRLF) line endings -- run: sed -i 's/\\r\$//' ${path}"
        return 1
    fi
    local rc=0
    CONFIG_ERRORS=()
    exit_guard_on
    set -a
    # shellcheck disable=SC1090
    source "${path}" || rc=1
    set +a
    exit_guard_off
    if (( ${#CONFIG_ERRORS[@]} > 0 )); then
        log "[${label}] ERROR: ${path}: ${CONFIG_ERRORS[*]}"
        rc=1
    elif (( rc != 0 )); then
        log "[${label}] ERROR: failed to source ${path}"
    fi
    return "${rc}"
}

# state_path SUFFIX -- path of this config's state file <key>.SUFFIX.
state_path() {
    local key
    key="$(realpath -m -- "${CONFIG_FILE}" | sha256sum)"
    printf '%s/%s.%s' "${STATE_DIR}" "${key:0:16}" "$1"
}

# state_init -- set up STATE_DIR (backup mode, run lock held) and pick up
# what an earlier run could not finish:
#   <key>.running     left behind: that run was killed without reporting
#   <key>.unreported  reports that no notifier took, one per line
#   <key>.files       file count of the last normal snapshot (shrink_check)
#   <key>.sources     BACKUP_SOURCE of the last backup, one per line (sources_check)
#   <key>.verify      when each repository was verified (verify_state)
#   <key>.last        result of the last run (remember_run)
# <key> identifies the config file, so several configs can share STATE_DIR.
state_init() {
    local found
    if ! ( umask 077; mkdir -p -- "${STATE_DIR}" && : >> "${STATE_DIR}/known-repos" ) 2>/dev/null; then
        preflight_warn "STATE_DIR ${STATE_DIR} is not writable -- a killed run or a vanished repository" \
            "can't be detected (systemd: add StateDirectory=restic-backup, or re-run install.sh)"
        return 0
    fi
    STATE_RUNNING="$(state_path running)"
    STATE_BASELINE="$(state_path files)"
    if [[ -e "${STATE_RUNNING}" ]]; then
        found="$(head -n 1 "${STATE_RUNNING}" 2>/dev/null)" || found=""
        preflight_warn "the previous run (started ${found:-at an unknown time}) was killed before it could report" \
            "(SIGKILL, out of memory, power loss, container restart?). This run redoes its work."
    fi
    if [[ -s "$(state_path unreported)" ]]; then
        STATE_UNREPORTED="$(state_path unreported)"
        preflight_warn "$(wc -l < "${STATE_UNREPORTED}") earlier report(s) could not be delivered, the last:" \
            "$(tail -n 1 "${STATE_UNREPORTED}") -- details in ${LOG_FILE}"
    fi
    ( umask 077; now_ts > "${STATE_RUNNING}" ) 2>/dev/null \
        || preflight_warn "could not write ${STATE_RUNNING} -- if this run is killed, nobody will be told"
}

# repo_is_known REPO / remember_repo REPO -- repositories that opened or were
# initialized on an earlier run (one per line in STATE_DIR/known-repos).
repo_is_known() {
    grep -qxF -- "$1" "${STATE_DIR}/known-repos" 2>/dev/null
}
remember_repo() {
    repo_is_known "$1" && return 0
    ( umask 077; printf '%s\n' "$1" >> "${STATE_DIR}/known-repos" ) 2>/dev/null || true
}

# newest_time JSON -- epoch of the newest snapshot in `restic snapshots
# --json` output; empty if there are no snapshots. Returns 1 if there are
# snapshots but no timestamp could be parsed.
newest_time() {
    local t ts newest="" seen="no"
    while IFS= read -r t; do
        seen="yes"
        # Fractional seconds dropped: not every `date` parses nanoseconds.
        ts="$(date -d "${t}" +%s 2>/dev/null)" || continue
        if [[ -z "${newest}" ]] || (( ts > newest )); then
            newest="${ts}"
        fi
    done < <(grep -o '"time":"[^"]*"' <<< "$1" | cut -d'"' -f4 | sed -E 's/\.[0-9]+//')
    [[ "${seen}" == "yes" && -z "${newest}" ]] && return 1
    printf '%s' "${newest}"
}

# latest_snapshots REPO PASSWORD_FILE -- JSON of the newest RESTIC_TAG
# snapshot of each host/path group (read-only, no lock).
latest_snapshots() {
    "${RESTIC_RUN[@]}" -r "$1" --password-file "$2" --no-lock \
        snapshots --tag "${RESTIC_TAG}" "${@:3}" --latest 1 --json 2>/dev/null
}

# copy_selection KEEP_ARGS... -- ids (one per line) of the local snapshots
# that a repository with this retention policy would keep. Copying the others
# as well means uploading and pruning them again on EVERY run (e.g. local
# KEEP_DAILY=30, target KEEP_DAILY=7), as `copy` can't know the target
# already had them. A snapshot kept only for being the "oldest" (a tier that
# isn't full yet) is marked with a trailing " oldest". Returns 1 if the
# policy can't be evaluated. Parses `forget --dry-run --json`: after each
# "reasons" key come pairs of "id" and "matches".
copy_selection() {
    local json token id="" in_reasons="no" m real
    local -a matches=()
    json="$("${RESTIC_BIN}" -r "${LOCAL_REPO}" --password-file "${LOCAL_PASSWORD_FILE}" --no-lock \
        forget --dry-run --json --tag "${RESTIC_TAG}" --host "${RESTIC_HOST}" "$@" 2>/dev/null)" || return 1
    while IFS= read -r token; do
        case "${token}" in
            '"reasons":') in_reasons="yes" ;;
            '"keep":'|'"remove":') in_reasons="no" ;;
            '"id":'*) id="${token#*:\"}"; id="${id%\"}" ;;
            '"matches":'*)
                [[ "${in_reasons}" == "yes" && -n "${id}" ]] || continue
                IFS=, read -r -a matches <<< "${token#*[}"
                real="no"
                for m in "${matches[@]}"; do
                    [[ "${m}" == '"oldest '* ]] || real="yes"
                done
                if [[ "${real}" == "yes" ]]; then
                    printf '%s\n' "${id}"
                else
                    printf '%s oldest\n' "${id}"
                fi
                id=""
                ;;
        esac
    done < <(grep -oE '"(keep|remove|reasons)":|"id":"[0-9a-f]{64}"|"matches":\[[^]]*' <<< "${json}")
}

# verify_state LABEL -- prints "ATTEMPT OK PART": epoch of the last attempt and
# of the last success, and the last part of the data that was read. 0 = never.
# LABEL is "local" or "target:NAME"; the file has one line for each.
verify_state() {
    local label="" attempt="" ok="" part=""
    while read -r label attempt ok part; do
        [[ "${label}" == "$1" ]] && break
        attempt="" ok="" part=""
    done < <(cat -- "$(state_path verify)" 2>/dev/null)
    [[ "${attempt}" =~ ^[1-9][0-9]*$ ]] || attempt=0
    [[ "${ok}" =~ ^[1-9][0-9]*$ ]] || ok=0
    [[ "${part}" =~ ^[1-9][0-9]*$ ]] || part=0
    printf '%s %s %s\n' "${attempt}" "${ok}" "${part}"
}

# verify_state_write LABEL ATTEMPT OK PART -- atomically.
verify_state_write() {
    local file
    file="$(state_path verify)"
    (
        umask 077
        {
            awk -v label="$1" '$1 != label' "${file}" 2>/dev/null
            printf '%s %s %s %s\n' "$1" "$2" "$3" "$4"
        } > "${file}.new" && mv -f -- "${file}.new" "${file}"
    ) 2>/dev/null
}

# verify_pick LABEL... -- prints the repository to verify in this run: of those
# that are due, the one whose last attempt (not success: a broken one must not
# keep the others from their turn) is longest ago. Nothing if none is due.
verify_pick() {
    local label attempt ok now best="" best_attempt=0
    (( VERIFY_EVERY_DAYS > 0 )) || return 0
    now="$(date +%s)"
    for label in "$@"; do
        read -r attempt ok _ < <(verify_state "${label}")
        # Half a day early: the timer does not start at the same second.
        # A time in the future (the clock was wrong) counts as due.
        (( ok > now || now - ok >= VERIFY_EVERY_DAYS * 86400 - 43200 )) || continue
        if [[ -z "${best}" ]] || (( attempt < best_attempt )); then
            best="${label}"
            best_attempt="${attempt}"
        fi
    done
    printf '%s' "${best}"
}

# verify_repo LABEL REPO PASSWORD_FILE -- `restic check` REPO including the next
# 1/VERIFY_PARTS of its data. Returns RC_OK, RC_WARN (not finished) or RC_FAIL.
verify_repo() {
    local label="$1"
    local repo="$2"
    local password_file="$3"
    local ok part now rc=0

    read -r _ ok part < <(verify_state "${label}")
    part=$(( part % VERIFY_PARTS + 1 ))
    now="$(date +%s)"
    # Before it starts: if this run is killed, the next one takes another
    # repository instead of being killed in the same place.
    if ! verify_state_write "${label}" "${now}" "${ok}" "$(( part - 1 ))"; then
        log "[verify] WARNING: STATE_DIR ${STATE_DIR} is not writable -- can't keep track, so nothing is verified"
        return "${RC_WARN}"
    fi
    log "[verify] Checking ${repo} and reading part ${part} of ${VERIFY_PARTS} of its data ..."
    run_logged timeout -k "${TIMEOUT_KILL_AFTER}" "${VERIFY_TIMEOUT}" "${RESTIC_BIN}" -r "${repo}" \
        --password-file "${password_file}" "${RETRY_LOCK_ARGS[@]}" \
        check --read-data-subset "${part}/${VERIFY_PARTS}" || rc=$?
    case "${rc}" in
        0)
            verify_state_write "${label}" "${now}" "$(date +%s)" "${part}" || true
            log "[verify] ${repo} is OK"
            return "${RC_OK}"
            ;;
        124|137)
            log "[verify] WARNING: ${repo} was not verified within ${VERIFY_TIMEOUT}s -- raise VERIFY_TIMEOUT or VERIFY_PARTS"
            return "${RC_WARN}"
            ;;
        11)
            log "[verify] WARNING: ${repo} is locked by another process -- not verified this time"
            return "${RC_WARN}"
            ;;
        *)
            log "[verify] ERROR: ${repo} FAILED the check (restic exit ${rc}). Don't rely on it until this is" \
                "resolved: https://restic.readthedocs.io/en/stable/077_troubleshooting.html"
            return "${RC_FAIL}"
            ;;
    esac
}

# retention_args DAILY WEEKLY MONTHLY YEARLY -- prints the --keep-* flags
# (NUL-separated) for every non-zero value; prints nothing if all are 0.
retention_args() {
    local -a names=(daily weekly monthly yearly)
    local -a values=("$@")
    local i
    for i in "${!names[@]}"; do
        if (( values[i] > 0 )); then
            printf '%s\0%s\0' "--keep-${names[i]}" "${values[i]}"
        fi
    done
}

# free_kib DIR -- free space on DIR's disk; empty if unknown.
free_kib() {
    df -Pk -- "$1" 2>/dev/null | awk 'NR == 2 && $4 ~ /^[0-9]+$/ {print $4}'
}

# use_spare_tmp -- if restic's temp dir has less than 1 GiB free, use another
# disk for the rest of the run. It is usually on the local repo's disk; once
# that is nearly full every copy fails, and local retention, the only thing that
# frees space, waits for the targets forever.
use_spare_tmp() {
    local now dir
    now="$(free_kib "${TMPDIR:-/tmp}")" || now=""
    [[ -n "${now}" ]] && (( now < 1048576 )) || return 0
    for dir in /var/tmp /tmp; do
        (( $(free_kib "${dir}") + 0 > now )) || continue
        SPARE_TMP="$(mktemp -d "${dir}/restic-backup.XXXXXX" 2>/dev/null)" || { SPARE_TMP=""; continue; }
        log "Only $(( now / 1024 )) MiB free in ${TMPDIR:-/tmp} -- using ${SPARE_TMP} for restic's temp files"
        export TMPDIR="${SPARE_TMP}"
        return 0
    done
    log "WARNING: only $(( now / 1024 )) MiB free in ${TMPDIR:-/tmp}, and neither /var/tmp nor /tmp can be used instead"
}

# apply_retention LABEL REPO PASSWORD_FILE DAILY WEEKLY MONTHLY YEARLY
# Returns RC_OK, RC_FAIL, or RC_WARN if skipped because REPO holds a snapshot
# from the future. module_snapshot_sanity only sees the local repo; a target
# can still hold such a snapshot (e.g. after the local one was forgotten or
# the local repo was rebuilt).
apply_retention() {
    local label="$1"
    local repo="$2"
    local password_file="$3"
    shift 3
    local -a keep_args=()
    mapfile -d '' keep_args < <(retention_args "$@")

    if (( ${#keep_args[@]} == 0 )); then
        log "[${label}] Retention disabled (all KEEP_* are 0) -- skipping forget/prune"
        return 0
    fi
    if [[ "${RETENTION_BLOCKED}" == "yes" ]]; then
        log "[${label}] WARNING: skipping retention this run -- ${RETENTION_BLOCKED_REASON}"
        return 0
    fi
    local json newest
    if ! json="$(latest_snapshots "${repo}" "${password_file}" --host "${RESTIC_HOST}")"; then
        log "[${label}] ERROR: could not list snapshots -- not applying retention"
        return "${RC_FAIL}"
    fi
    if ! newest="$(newest_time "${json}")"; then
        log "[${label}] WARNING: snapshot timestamps could not be read (incompatible 'date' command?) -- retention skipped"
        return "${RC_WARN}"
    fi
    if [[ -n "${newest}" ]] && (( newest > $(date +%s) + CLOCK_SKEW_TOLERANCE )); then
        log "[${label}] WARNING: ${repo} holds a snapshot from the future" \
            "($(date -d "@${newest}" '+%Y-%m-%d %H:%M:%S %z')) -- retention skipped, it could delete the newest real" \
            "snapshot. Fix the clock, or remove that snapshot with 'restic -r ${repo} forget <id>'."
        return "${RC_WARN}"
    fi
    log "[${label}] Applying retention (${keep_args[*]}) ..."
    if ! run_logged "${RESTIC_RUN[@]}" -r "${repo}" --password-file "${password_file}" \
        "${RETRY_LOCK_ARGS[@]}" forget \
        --tag "${RESTIC_TAG}" --host "${RESTIC_HOST}" \
        "${keep_args[@]}" --prune "${PRUNE_ARGS[@]}"; then
        log "[${label}] ERROR: retention/prune failed"
        return 1
    fi
    log "[${label}] Retention/prune complete."
    return 0
}

# ensure_repo LABEL REPO PASSWORD_FILE CHUNKER_MODE MOUNTPOINT FSTYPES
# Probes REPO with `restic cat config`:
#   exit 0  -> exists, fine; in backup mode stale locks left by an
#              interrupted run (SIGKILL, power loss, container restart) are
#              removed with `restic unlock` (stale locks only)
#   exit 10 -> no repository: init it if AUTO_INIT=yes (in validate mode:
#              report only); CHUNKER_MODE "copy-chunker" makes a new target
#              repo share the local repo's chunker parameters
#   exit 12 -> wrong password
#   other   -> unreachable / permission / lock: report restic's message
# The probe takes no lock: `cat config` with one fails (exit 11) on the
# exclusive lock of a killed prune/check, so the unlock would never be
# reached and every later run would fail.
# Never initializes on anything but exit 10, and not even then if:
#   - REPO was seen on an earlier run (STATE_DIR/known-repos): a wrong disk
#     at the mount point, an emptied bucket or a wiped NAS,
#   - MOUNTPOINT is set and is no longer a real mount (it vanished since it
#     was checked),
#   - REPO is a directory that already has content (an interrupted init,
#     a deleted/corrupted `config`, or the wrong directory),
#   - REPO is remote and a second probe a few seconds later no longer says
#     "does not exist" (transient 404 from the backend).
# Sets REPO_INIT_WARNED=yes (module-local, modules are subshells) when a
# filesystem TARGET repo without MOUNTPOINT was created on the root
# filesystem -- the classic sign of an unplugged USB disk.
REPO_INIT_WARNED="no"
ensure_repo() {
    local label="$1"
    local repo="$2"
    local password_file="$3"
    local chunker_mode="${4:-}"
    local mountpoint="${5:-}"
    local fstypes="${6:-}"
    local probe_out probe_rc
    local -a init_extra=()
    local is_path="no"
    [[ "${repo}" == /* ]] && is_path="yes"

    probe_out="$("${RESTIC_RUN[@]}" -r "${repo}" --password-file "${password_file}" --no-lock cat config 2>&1 >/dev/null)"
    probe_rc=$?

    case "${probe_rc}" in
        0)
            if [[ "${MODE}" == "validate" ]]; then
                log "[${label}] OK: repository ${repo} opens"
                return 0
            fi
            if ! run_logged "${RESTIC_RUN[@]}" -r "${repo}" --password-file "${password_file}" unlock; then
                log "[${label}] WARNING: 'restic unlock' (stale locks) failed -- continuing"
            fi
            remember_repo "${repo}"
            return 0
            ;;
        10)
            if [[ "${is_path}" == "yes" && -d "${repo}" ]] && dir_has_entries "${repo}" lost+found; then
                log "[${label}] ERROR: ${repo} exists and is not empty, but restic finds no repository config in it" \
                    "(interrupted init, deleted config, or wrong path?) -- refusing to initialize over it; inspect it manually"
                return 1
            fi
            if repo_is_known "${repo}"; then
                log "[${label}] ERROR: there was a repository at ${repo} on an earlier run and now there is none" \
                    "(wrong disk, emptied bucket, wiped share?) -- refusing to create a new one. If it was removed on" \
                    "purpose, delete its line from ${STATE_DIR}/known-repos"
                return 1
            fi
            if [[ "${MODE}" == "validate" ]]; then
                if [[ "${AUTO_INIT}" == "yes" ]]; then
                    log "[${label}] NOTE: no repository at ${repo} yet -- it will be initialized on the first run"
                    return 0
                fi
                log "[${label}] ERROR: no repository at ${repo} and AUTO_INIT=no"
                return 1
            fi
            if [[ "${AUTO_INIT}" != "yes" ]]; then
                log "[${label}] ERROR: no repository at ${repo} and AUTO_INIT=no -- initialize it manually"
                return 1
            fi
            if [[ -n "${mountpoint}" ]] && ! is_real_mount "${mountpoint}" "${fstypes}"; then
                log "[${label}] ERROR: ${mountpoint} is no longer mounted -- refusing to initialize ${repo}"
                return 1
            fi
            if [[ "${is_path}" != "yes" ]]; then
                sleep 5
                "${RESTIC_RUN[@]}" -r "${repo}" --password-file "${password_file}" --no-lock cat config >/dev/null 2>&1
                probe_rc=$?
                if (( probe_rc != 10 )); then
                    log "[${label}] ERROR: ${repo} first reported 'no repository', then restic exit ${probe_rc} --" \
                        "backend answers are inconsistent, refusing to initialize"
                    return 1
                fi
            fi
            log "[${label}] No repository at ${repo} -- initializing"
            if [[ "${chunker_mode}" == "copy-chunker" ]]; then
                init_extra=(--from-repo "${LOCAL_REPO}"
                            --from-password-file "${LOCAL_PASSWORD_FILE}"
                            --copy-chunker-params)
            fi
            if ! run_logged "${RESTIC_RUN[@]}" -r "${repo}" --password-file "${password_file}" \
                init "${init_extra[@]}"; then
                log "[${label}] ERROR: repository init failed"
                return 1
            fi
            remember_repo "${repo}"
            if [[ "${chunker_mode}" == "copy-chunker" && "${is_path}" == "yes" && -z "${mountpoint}" ]] \
                && [[ "$(findmnt -n -o TARGET -T "${repo}" 2>/dev/null)" == "/" ]]; then
                log "[${label}] WARNING: created a NEW repository ${repo} on the root filesystem. If it should be on" \
                    "a separate disk, that disk is not mounted: set a mount point in the config so this is refused."
                REPO_INIT_WARNED="yes"
            fi
            return 0
            ;;
        12)
            log "[${label}] ERROR: wrong password for ${repo} (password file: ${password_file})"
            return 1
            ;;
        *)
            log "[${label}] ERROR: cannot open repository ${repo} (restic exit ${probe_rc}): ${probe_out}"
            return 1
            ;;
    esac
}

# ---- Mount verification --------------------------------------------------------

# is_real_mount PATH [FSTYPES] -- true if something other than an autofs
# trigger is mounted exactly at PATH (and, if FSTYPES is given as e.g.
# "nfs,nfs4", is one of those types). `mountpoint -q` cannot tell an idle
# systemd automount (autofs) from a real mount; this can.
is_real_mount() {
    local path="$1"
    local fstypes="${2:-}"
    local fstype

    while read -r fstype; do
        [[ "${fstype}" == "autofs" ]] && continue
        if [[ -z "${fstypes}" || ",${fstypes}," == *",${fstype},"* ]]; then
            return 0
        fi
    done < <(findmnt -n -o FSTYPE --mountpoint "${path}" 2>/dev/null)
    return 1
}

# ensure_mount LABEL PATH FSTYPES RECOVER
# Returns 0 only if PATH is a real mount (of FSTYPES, if given). With
# RECOVER=yes and systemd present, a dead mount is recovered first:
#   1. start the path's .automount unit (automounts are not restarted when a
#      parent mount is stopped and started again),
#   2. trigger it by listing the directory (timeout-guarded, retried),
#   3. fall back to starting the .mount unit directly (timeout-guarded).
# Callers must treat 1 as "do not touch the repository".
ensure_mount() {
    local label="$1"
    local path="$2"
    local fstypes="$3"
    local recover="$4"
    local automount_unit mount_unit attempt

    if is_real_mount "${path}" "${fstypes}"; then
        log "[${label}] ${path} is mounted${fstypes:+ (${fstypes})}"
        return 0
    fi

    if [[ "${recover}" != "yes" ]]; then
        log "[${label}] ERROR: ${path} is not mounted${fstypes:+ as ${fstypes}} (AUTOMOUNT_RECOVER is off)"
        return 1
    fi
    if ! command -v systemctl >/dev/null 2>&1 || ! command -v systemd-escape >/dev/null 2>&1; then
        log "[${label}] ERROR: ${path} is not mounted and systemd tools for recovery are missing"
        return 1
    fi

    automount_unit="$(systemd-escape --path --suffix=automount "${path}")"
    mount_unit="$(systemd-escape --path --suffix=mount "${path}")"
    log "[${label}] ${path} is not mounted -- starting ${automount_unit}"

    if ! run_logged systemctl start "${automount_unit}"; then
        log "[${label}] WARNING: could not start ${automount_unit} (will try a direct mount)"
    fi

    for ((attempt = 1; attempt <= MOUNT_RECOVER_ATTEMPTS; attempt++)); do
        log "[${label}] triggering mount (attempt ${attempt}/${MOUNT_RECOVER_ATTEMPTS})"
        path_responds "${path}" || true
        if is_real_mount "${path}" "${fstypes}"; then
            log "[${label}] ${path} mounted via automount"
            return 0
        fi
        if (( attempt < MOUNT_RECOVER_ATTEMPTS )); then
            sleep "${MOUNT_RETRY_DELAY}"
        fi
    done

    log "[${label}] automount did not produce a mount -- starting ${mount_unit} directly"
    if run_logged timeout -k "${TIMEOUT_KILL_AFTER}" "${MOUNT_FALLBACK_TIMEOUT}" \
        systemctl start "${mount_unit}" && is_real_mount "${path}" "${fstypes}"; then
        log "[${label}] ${path} mounted via ${mount_unit}"
        return 0
    fi

    log "[${label}] ERROR: ${path} could not be mounted${fstypes:+ as ${fstypes}}"
    return 1
}

# ---- Preflight -----------------------------------------------------------------

# validate_target_config NAME -- static config checks for one target.
# Prints problems via log; returns 1 if any.
validate_target_config() {
    local name="$1"
    local ok=0
    local type repo password_file key value

    type="$(target_var "${name}" TYPE)"
    repo="$(target_var "${name}" REPO)"
    password_file="$(target_var "${name}" PASSWORD_FILE)"

    if [[ -z "${type}" || -z "${repo}" || -z "${password_file}" ]]; then
        log "ERROR: target '${name}': TARGET_${name^^}_TYPE, _REPO and _PASSWORD_FILE must all be set"
        ok=1
    fi
    case "${type}" in
        path|url|"") ;;
        s3)
            if [[ -z "$(target_var "${name}" ENV_FILE)" ]]; then
                log "ERROR: target '${name}': TARGET_${name^^}_ENV_FILE is required for type s3"
                ok=1
            fi
            ;;
        *)
            log "ERROR: target '${name}': unknown TYPE '${type}' (expected path, s3 or url)"
            ok=1
            ;;
    esac
    if [[ "${type}" == "path" ]]; then
        local mountpoint
        mountpoint="$(target_var "${name}" MOUNTPOINT)"
        if [[ -n "${repo}" ]] && ! is_abs_path "${repo}"; then
            log "ERROR: target '${name}': REPO ${repo} must be an absolute path for type path"
            ok=1
        fi
        if [[ -n "${mountpoint}" ]] && ! is_abs_path "${mountpoint}"; then
            log "ERROR: target '${name}': MOUNTPOINT ${mountpoint} must be an absolute path"
            ok=1
        elif [[ -n "${mountpoint}" ]] && ! path_within "${repo}" "${mountpoint}"; then
            log "ERROR: target '${name}': REPO ${repo} is not inside MOUNTPOINT ${mountpoint}"
            ok=1
        fi
    elif [[ -n "${repo}" ]] && ! is_repo_location "${repo}"; then
        log "ERROR: target '${name}': REPO ${repo} is neither <backend>:... nor an absolute path"
        ok=1
    fi
    for key in KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY KEEP_YEARLY TIMEOUT; do
        value="$(target_var "${name}" "${key}")"
        if [[ -n "${value}" ]] && ! is_uint "${value}"; then
            log "ERROR: target '${name}': TARGET_${name^^}_${key} must be a non-negative integer, got '${value}'"
            ok=1
        fi
    done
    for key in AUTOMOUNT_RECOVER CHECK RESTORE_TEST VERIFY; do
        value="$(target_var "${name}" "${key}")"
        if [[ -n "${value}" ]] && ! is_yes_no "${value}"; then
            log "ERROR: target '${name}': TARGET_${name^^}_${key} must be yes or no, got '${value}'"
            ok=1
        fi
    done
    return "${ok}"
}

# check_setting_names -- warn about settings nobody reads. A misspelled one
# (KEEP_DALY=30, TARGET_NAS_MOUNTPONT=...) means its default applies: history
# is pruned to 7 days, the mount guard is off. Backups go on, but retention
# waits if a KEEP_* name is involved.
# The same goes for a variable meant for restic itself (RESTIC_COMPRESSION=max)
# without `export`: restic never sees it.
check_setting_names() {
    local var name key known type_var flags
    for var in "${CONFIG_VARS[@]}"; do
        known="yes"
        case "${var}" in
            RESTIC_TAG|RESTIC_HOST|RESTIC_BIN) ;;
            RESTIC_*)
                # Unset by now: one that would conflict with this script's flags.
                read -r _ flags _ < <(declare -p "${var}" 2>/dev/null) || flags="x"
                if [[ "${flags}" != *x* ]]; then
                    preflight_warn "${CONFIG_FILE} sets ${var} without 'export' -- restic does not see it" \
                        "(write: export ${var}=...). If it is meant for this script, it is misspelled"
                fi
                ;;
            TARGET_*)
                for name in "${TARGETS[@]}"; do
                    [[ "${var}" == "TARGET_${name^^}_"* ]] && known="no"
                done
                # Fine if it is <defined target>_<known key>. Not only enabled
                # targets: TARGET_NAS_OLD_REPO isn't a bad key of "nas" if a
                # (disabled) target "nas_old" exists.
                for key in ${KNOWN_TARGET_KEYS}; do
                    type_var="${var%"_${key}"}_TYPE"
                    [[ "${var}" == *"_${key}" && -n "${!type_var:-}" ]] && known="yes"
                done
                ;;
            BACKUP_*|REQUIRED_*|LOCAL_*|EXCLUDE_*|ONE_FILE*|LOCK_*|LOG_*|STATE_DIR*|KEEP_*|AUTO_*|RETRY_*|CHECK_*|\
            ENABLED_*|SHRINK_*|RESTORE_*|VERIFY_*|MOUNT_*|MAIL_*|NOTIFY_*|HEALTHCHECK_*)
                [[ "${KNOWN_SETTINGS}" == *" ${var} "* ]] || known="no"
                ;;
        esac
        [[ "${known}" == "yes" ]] && continue
        preflight_warn "${CONFIG_FILE} sets ${var}, which is not a setting (misspelled?) -- it is ignored"
        if [[ "${var}" == *KEEP* ]]; then
            block_retention "unknown retention setting ${var} in ${CONFIG_FILE}"
            COPY_ALL="yes"
        fi
    done
    # E.g. TARGETS="nas b2": nothing would be copied and the run would say OK.
    # ENABLED_TARGETS="" is a choice, not setting it at all isn't.
    if ! declare -p ENABLED_TARGETS >/dev/null 2>&1 && grep -q '^TARGET_.*_TYPE$' < <(printf '%s\n' "${CONFIG_VARS[@]}"); then
        preflight_warn "${CONFIG_FILE} defines targets but never sets ENABLED_TARGETS -- nothing is copied to them" \
            "(set ENABLED_TARGETS=\"\" if that is intended)"
    fi
}

# sources_ready -- log and return 1 if a source looks unmounted.
sources_ready() {
    local src m rc=0
    for m in "${REQUIRED_MOUNT_LIST[@]}"; do
        # Listing it triggers an idle automount.
        if ! path_responds "${m}"; then
            log "[local] ERROR: ${m} (REQUIRED_MOUNTS) does not respond (server down?) -- refusing to back up"
            rc=1
        elif ! is_real_mount "${m}"; then
            log "[local] ERROR: ${m} (REQUIRED_MOUNTS) is not mounted -- refusing to back up"
            rc=1
        fi
    done
    # An empty source directory is almost always an unmounted share or disk.
    # Backing it up would succeed, and after KEEP_DAILY runs retention would
    # have replaced every real snapshot (locally and on every target).
    for src in "${SOURCES[@]}"; do
        if [[ -d "${src}" ]] && ! dir_has_entries "${src}"; then
            log "[local] ERROR: backup source ${src} is an empty directory (unmounted?) -- refusing to back up"
            rc=1
        fi
    done
    return "${rc}"
}

# exclude_pattern PATH SOURCE [FOLLOW] -- if PATH lies inside SOURCE, print a
# restic exclude pattern for it, spelled the way restic will see it (below
# SOURCE as configured) and with glob characters escaped. FOLLOW=yes also
# resolves symlinks; not for target paths, as that could hang on a dead mount.
exclude_pattern() {
    local path base pattern
    path="$(norm_path "$1")" && base="$(norm_path "$2")" || return 0
    pattern="${base%/}/"
    if [[ "${path}" != "${base%/}/"* && "${3:-no}" == "yes" ]]; then
        path="$(realpath -m -- "$1")" && base="$(realpath -m -- "$2")" || return 0
    fi
    [[ "${path}" == "${base%/}/"* ]] || return 0
    pattern+="${path#"${base%/}/"}"
    # shellcheck disable=SC2001  # a character class with "&" needs sed
    sed 's/[][*?\\]/\\&/g' <<< "${pattern}"
}

preflight() {
    local src key value name reason restic_version
    local -A repos=()
    local config_ok=0
    local -a cred_vars=()

    if (( ${#CONFIG_ERRORS[@]} > 0 )); then
        for value in "${CONFIG_ERRORS[@]}"; do
            log "ERROR: ${CONFIG_FILE}: ${value}"
        done
        fail "${CONFIG_FILE} did not load cleanly (${#CONFIG_ERRORS[@]} error(s), see above) -- nothing was backed up"
    fi
    for key in BACKUP_SOURCE LOCAL_REPO LOCAL_PASSWORD_FILE; do
        if [[ -z "${!key:-}" ]]; then
            fail "${key} must be set in ${CONFIG_FILE}"
        fi
    done
    if [[ "${MODE}" == "backup" ]] && ! { : >> "${LOG_FILE}"; } 2>/dev/null; then
        preflight_warn "LOG_FILE ${LOG_FILE} is not writable -- this run is only in the report and on stdout"
    fi
    # Credentials in the script's own environment (systemd Environment=,
    # the main config) reach EVERY target, not just the one they are for.
    for key in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN B2_ACCOUNT_ID B2_ACCOUNT_KEY \
               AZURE_ACCOUNT_KEY AZURE_ACCOUNT_SAS GOOGLE_APPLICATION_CREDENTIALS; do
        [[ -n "${!key:-}" ]] && cred_vars+=("${key}")
    done
    if (( ${#cred_vars[@]} > 0 )); then
        log "WARNING: ${cred_vars[*]} set in the environment or main config -- every target sees them;" \
            "put credentials in TARGET_<NAME>_ENV_FILE instead"
    fi

    if [[ ! -x "${RESTIC_BIN}" ]]; then
        fail "restic binary not found (${RESTIC_BIN}) -- see README.md"
    fi
    restic_version="$("${RESTIC_BIN}" version 2>/dev/null | awk '{print $2}')" || restic_version=""
    if [[ -z "${restic_version}" ]] || ! version_ge "${restic_version}" "${RESTIC_MIN_VERSION}"; then
        fail "restic ${restic_version:-(unknown version)} is too old -- need >= ${RESTIC_MIN_VERSION} (see README.md)"
    fi
    for key in findmnt flock timeout; do
        if ! command -v "${key}" >/dev/null 2>&1; then
            fail "required tool not found in PATH: ${key}"
        fi
    done

    # Numeric / yes-no settings.
    for key in KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY KEEP_YEARLY \
               MOUNT_RECOVER_ATTEMPTS MOUNT_TRIGGER_TIMEOUT MOUNT_RETRY_DELAY MOUNT_FALLBACK_TIMEOUT \
               NOTIFY_TIMEOUT SHRINK_GUARD_PERCENT VERIFY_EVERY_DAYS VERIFY_PARTS VERIFY_TIMEOUT; do
        if ! is_uint "${!key}"; then
            fail "${key} must be a non-negative decimal integer without leading zeros, got '${!key}'"
        fi
    done
    if (( NOTIFY_TIMEOUT == 0 )); then
        fail "NOTIFY_TIMEOUT must be at least 1"
    fi
    if (( SHRINK_GUARD_PERCENT > 100 )); then
        fail "SHRINK_GUARD_PERCENT must be 0-100, got ${SHRINK_GUARD_PERCENT}"
    fi
    # restic takes at most 256 parts; `timeout 0` means no limit.
    if (( VERIFY_PARTS < 1 || VERIFY_PARTS > 256 )); then
        fail "VERIFY_PARTS must be 1-256, got ${VERIFY_PARTS}"
    fi
    for key in ONE_FILE_SYSTEM AUTO_INIT MAIL_ON_WARNING MAIL_ON_SUCCESS LOCAL_RETENTION_WAITS_FOR_TARGETS; do
        if ! is_yes_no "${!key}"; then
            fail "${key} must be yes or no, got '${!key}'"
        fi
    done

    # Targets: names, duplicates, per-target config.
    read -r -a TARGETS <<< "${TARGET_LIST}"
    if is_abs_path "${LOCAL_REPO}"; then
        repos["$(norm_path "${LOCAL_REPO}")"]="LOCAL_REPO"
    else
        repos["${LOCAL_REPO}"]="LOCAL_REPO"
    fi
    local -A seen=()
    for name in "${TARGETS[@]}"; do
        if [[ ! "${name}" =~ ^[A-Za-z0-9_]+$ ]]; then
            fail "invalid target name '${name}' in ENABLED_TARGETS (letters, digits, underscores only)"
        fi
        if [[ -n "${seen[${name^^}]:-}" ]]; then
            fail "target '${name}' is listed twice in ENABLED_TARGETS"
        fi
        seen[${name^^}]=1
        validate_target_config "${name}" || config_ok=1
        # The same repository twice: its retention would be applied under two
        # policies, and pruning LOCAL_REPO as a "target" would come before the
        # other targets have copied from it.
        value="$(target_var "${name}" REPO)"
        [[ -n "${value}" ]] || continue
        is_abs_path "${value}" && value="$(norm_path "${value}")"
        if [[ -n "${repos[${value}]:-}" ]]; then
            log "ERROR: target '${name}': REPO ${value} is already used by ${repos[${value}]}"
            config_ok=1
        fi
        repos["${value}"]="target '${name}'"
    done
    check_setting_names
    if (( config_ok != 0 )); then
        fail "invalid target configuration in ${CONFIG_FILE} (see errors above)"
    fi

    # Snapshot identity. An empty host makes `copy`/`forget --host ""`
    # match nothing (targets silently get no snapshots).
    if [[ -z "${RESTIC_HOST}" ]]; then
        fail "RESTIC_HOST is empty and the hostname could not be determined -- set RESTIC_HOST in ${CONFIG_FILE}"
    fi

    if ! is_repo_location "${LOCAL_REPO}"; then
        fail "LOCAL_REPO ${LOCAL_REPO} must be an absolute path"
    fi
    for key in LOCAL_TMP LOG_FILE LOCK_FILE STATE_DIR; do
        if [[ -n "${!key}" ]] && ! is_abs_path "${!key}"; then
            fail "${key} ${!key} must be an absolute path"
        fi
    done
    for value in "${REQUIRED_MOUNT_LIST[@]}"; do
        if ! is_abs_path "${value}"; then
            fail "REQUIRED_MOUNTS: '${value}' must be an absolute path"
        fi
    done
    for value in "${EXTRA_BACKUP_ARGS[@]}"; do
        case "${value}" in
            -n|--dry-run|--dry-run=*)
                fail "BACKUP_EXTRA_ARGS contains ${value}: every run would \"succeed\" without saving anything" ;;
            -H|--host|--host=*)
                fail "BACKUP_EXTRA_ARGS contains ${value}: copies and retention look for RESTIC_HOST -- set that instead" ;;
        esac
    done

    # Local repository.
    if [[ -n "${LOCAL_MOUNTPOINT}" ]] && ! is_abs_path "${LOCAL_MOUNTPOINT}"; then
        fail "LOCAL_MOUNTPOINT ${LOCAL_MOUNTPOINT} must be an absolute path"
    fi
    if is_abs_path "${LOCAL_REPO}" && ! path_responds "${LOCAL_MOUNTPOINT:-${LOCAL_REPO}}"; then
        fail "LOCAL_REPO ${LOCAL_REPO} does not respond (dead mount?)"
    fi
    if [[ -n "${LOCAL_MOUNTPOINT}" ]]; then
        if ! is_real_mount "${LOCAL_MOUNTPOINT}"; then
            fail "LOCAL_MOUNTPOINT ${LOCAL_MOUNTPOINT} is not mounted -- refusing to back up into an unmounted mount point"
        fi
        if ! path_within "${LOCAL_REPO}" "${LOCAL_MOUNTPOINT}"; then
            fail "LOCAL_REPO ${LOCAL_REPO} is not inside LOCAL_MOUNTPOINT ${LOCAL_MOUNTPOINT}"
        fi
    fi
    if ! reason="$(assert_safe_to_source "${LOCAL_PASSWORD_FILE}")"; then
        fail "local password file ${LOCAL_PASSWORD_FILE} ${reason}"
    fi
    if is_world_readable "${LOCAL_PASSWORD_FILE}"; then
        log "WARNING: ${LOCAL_PASSWORD_FILE} is world-readable -- run: chmod 600 ${LOCAL_PASSWORD_FILE}"
    fi

    # A dead source doesn't keep --status from showing the repositories.
    [[ "${MODE}" != "status" ]] || return 0

    # Sources.
    if (( ${#SOURCES[@]} == 0 )); then
        fail "BACKUP_SOURCE is empty"
    fi
    for src in "${SOURCES[@]}"; do
        # Relative paths are recorded relative to the working directory, so
        # cron, systemd and manual runs would form separate snapshot groups
        # that retention and parent detection treat as unrelated.
        if ! is_abs_path "${src}"; then
            fail "backup source ${src} must be an absolute path"
        fi
        if ! path_responds "${src}"; then
            fail "backup source ${src} does not respond (dead mount?)"
        fi
        if [[ ! -e "${src}" ]]; then
            fail "backup source ${src} does not exist"
        fi
        # restic stores a symlink given as source as the link itself.
        if [[ -L "$(norm_path "${src}")" ]]; then
            fail "backup source ${src} is a symlink -- restic would save only the link, not the data. Use $(realpath -m -- "${src}")"
        fi
    done
    if [[ -n "${RESTORE_TEST_FILE}" ]]; then
        local inside="no"
        for src in "${SOURCES[@]}"; do
            path_within "${RESTORE_TEST_FILE}" "${src}" && inside="yes"
        done
        if ! is_abs_path "${RESTORE_TEST_FILE}" || [[ "${inside}" != "yes" ]]; then
            fail "RESTORE_TEST_FILE ${RESTORE_TEST_FILE} must be an absolute path inside BACKUP_SOURCE"
        fi
    fi
    if [[ -n "${EXCLUDE_FILE}" && ! -f "${EXCLUDE_FILE}" ]]; then
        fail "EXCLUDE_FILE ${EXCLUDE_FILE} does not exist (unset it to use no excludes)"
    fi

    # Mail sanity (warn only).
    if [[ -n "${MAIL_TO}" && ! -x "${MAIL_BIN}" ]]; then
        preflight_warn "MAIL_TO is set but no 'mail' command was found -- emails will not be sent"
        echo "restic-backup.sh: MAIL_TO is set but no 'mail' command was found" >&2
    fi
}

# ==============================================================================
# Modules -- each runs in a subshell and returns RC_OK / RC_WARN / RC_FAIL
# (or RC_SKIP / RC_CLOCK where noted).
# ==============================================================================

# module_snapshot_sanity -- before anything is written, look at the newest
# existing snapshot of each host/path group in the local repo (read-only,
# no lock). Returns:
#   RC_CLOCK  the clock is behind the newest snapshot (booted before NTP
#             sync, dead RTC battery, wrong container clock): a new snapshot
#             would be the "oldest" and `forget` would delete it at once, so
#             the caller blocks retention for this run
#   RC_WARN   snapshots with RESTIC_TAG exist only under other hostnames:
#             the hostname changed (rename, reinstall, container restart), so
#             host-scoped copy/retention will never touch the old snapshots
#   RC_WARN   snapshot times could not be parsed: the clock can't be judged
#   RC_OK     otherwise, including "no repository yet" (the local backup
#             step reports real repository errors)
module_snapshot_sanity() (
    set +e
    local json newest
    local -a hosts=()

    json="$(latest_snapshots "${LOCAL_REPO}" "${LOCAL_PASSWORD_FILE}")" || return "${RC_OK}"

    if ! newest="$(newest_time "${json}")"; then
        log "[sanity] WARNING: snapshot timestamps could not be read (incompatible 'date' command?) -- can't check the clock"
        return "${RC_WARN}"
    fi
    if [[ -n "${newest}" ]] && (( newest > $(date +%s) + CLOCK_SKEW_TOLERANCE )); then
        log "[sanity] WARNING: the newest snapshot ($(date -d "@${newest}" '+%Y-%m-%d %H:%M:%S %z')) is newer than" \
            "the system clock ($(now_ts)). Retention is SKIPPED on every repository this run, because" \
            "forget would delete the snapshot being taken now. Fix the clock (timedatectl, NTP); if that snapshot's" \
            "time is the wrong one, remove it with 'restic forget <id>'."
        return "${RC_CLOCK}"
    fi

    mapfile -t hosts < <(grep -o '"hostname":"[^"]*"' <<< "${json}" | cut -d'"' -f4 | sort -u)
    if (( ${#hosts[@]} > 0 )) && ! grep -qxF -- "${RESTIC_HOST}" < <(printf '%s\n' "${hosts[@]}"); then
        log "[sanity] WARNING: the local repo has '${RESTIC_TAG}' snapshots only for host(s) ${hosts[*]}, none for" \
            "RESTIC_HOST=${RESTIC_HOST}. If the hostname changed, set RESTIC_HOST to the old name -- copies and" \
            "retention are scoped to RESTIC_HOST, so the old snapshots would never be copied or pruned."
        return "${RC_WARN}"
    fi
    return "${RC_OK}"
)

# shrink_check CAPTURE -- compare the file count of the snapshot just saved
# (id from restic's own backup output) with the last normal one. Prints a
# message and returns 1 if it dropped by SHRINK_GUARD_PERCENT or more -- a
# nested mount that went away, a partly unmounted share, a deleted directory.
# Returns 0 if fine or nothing to compare with, 2 (with a message) if the
# counts can't be read, i.e. the guard can't work.
#
# "Last normal" is STATE_BASELINE, not just the parent: in the second night
# of an outage the parent is as small as the new snapshot, and retention would
# go on to replace every good snapshot. Its lines are the count, a hash of
# BACKUP_SOURCE (other sources are a separate snapshot group, not comparable)
# and, while retention is held, since when. The parent is used without it.
shrink_check() {
    local capture="$1"
    local parent new json token last_count="" parent_count="" new_count=""
    local sources_id base_count="" base_id="" since="" ref="" what
    (( SHRINK_GUARD_PERCENT > 0 )) || return 0
    parent="$(grep -o 'using parent snapshot [0-9a-f]*' "${capture}" | tail -n 1 | awk '{print $4}')"
    new="$(grep -o 'snapshot [0-9a-f]* saved' "${capture}" | tail -n 1 | awk '{print $2}')"
    if [[ -z "${new}" ]]; then
        printf "no snapshot id in restic's output (--quiet or --json in BACKUP_EXTRA_ARGS, or a full temp dir?)"
        return 2
    fi
    json="$("${RESTIC_BIN}" -r "${LOCAL_REPO}" --password-file "${LOCAL_PASSWORD_FILE}" --no-lock \
        snapshots --json ${parent:+"${parent}"} "${new}" 2>/dev/null)"
    # Each snapshot object has its summary (total_files_processed) before
    # its short_id.
    while IFS= read -r token; do
        case "${token}" in
            '"total_files_processed":'*) last_count="${token#*:}" ;;
            '"short_id":'*)
                [[ -n "${parent}" && "${token}" == *"\"${parent}"* ]] && parent_count="${last_count}"
                [[ "${token}" == *"\"${new}"* ]] && new_count="${last_count}"
                last_count=""
                ;;
        esac
    done < <(grep -o '"total_files_processed":[0-9]*\|"short_id":"[0-9a-f]*"' <<< "${json}")
    if [[ -z "${new_count}" ]]; then
        printf 'the file count of snapshot %s could not be read' "${new}"
        return 2
    fi

    sources_id="$(printf '%s\n' "${SOURCES[@]}" | sha256sum | cut -c 1-16)"
    if [[ -n "${STATE_BASELINE}" && -e "${STATE_BASELINE}" ]]; then
        { read -r base_count; read -r base_id; read -r since; } < "${STATE_BASELINE}"
    fi
    if [[ "${base_id}" == "${sources_id}" ]] && is_uint "${base_count}"; then
        ref="${base_count}"
        what="the last normal one"
    else
        ref="${parent_count:-0}"
        since=""
        what="its parent ${parent}"
    fi
    if (( ref > 0 && new_count * 100 <= ref * (100 - SHRINK_GUARD_PERCENT) )); then
        printf 'snapshot %s has %s files, %s had %s (down %s%%, SHRINK_GUARD_PERCENT=%s)' \
            "${new}" "${new_count}" "${what}" "${ref}" \
            "$(( (ref - new_count) * 100 / ref ))" "${SHRINK_GUARD_PERCENT}"
        [[ -z "${since}" ]] || printf ', since %s' "${since}"
        baseline_write "${ref}" "${sources_id}" "${since:-$(now_ts)}" \
            || printf '. This could NOT be saved: the next run may prune'
        return 1
    fi
    if ! baseline_write "${new_count}" "${sources_id}" ""; then
        printf 'the file count could not be saved in STATE_DIR'
        return 2
    fi
    return 0
}

# baseline_write COUNT SOURCES_ID HELD_SINCE -- replace STATE_BASELINE
# atomically: a half-written one would be ignored and the hold with it.
baseline_write() {
    [[ -n "${STATE_BASELINE}" ]] || return 0    # no STATE_DIR; already warned about
    ( umask 077; printf '%s\n' "$@" > "${STATE_BASELINE}.new" \
        && mv -f -- "${STATE_BASELINE}.new" "${STATE_BASELINE}" ) 2>/dev/null
}

# shrink_held -- true while the shrink guard holds retention (line 3 of
# STATE_BASELINE, see shrink_check).
shrink_held() {
    (( SHRINK_GUARD_PERCENT > 0 )) && [[ -n "${STATE_BASELINE}" && -n "$(sed -n 3p "${STATE_BASELINE}" 2>/dev/null)" ]]
}

# sources_check -- compare BACKUP_SOURCE with that of the last backup and
# remember it. Prints the old one and returns 1 if it changed. restic keeps the
# snapshots of every set of paths as a separate history and `forget` never
# removes the newest ones of any, so those of the old set, and their data, stay
# on every repository until somebody removes them by hand.
sources_check() {
    local file now old
    [[ -n "${STATE_RUNNING}" ]] || return 0    # no STATE_DIR; already warned about
    file="$(state_path sources)"
    now="$(for old in "${SOURCES[@]}"; do norm_path "${old}"; done | LC_ALL=C sort -u)"
    old="$(cat -- "${file}" 2>/dev/null)" || old=""
    [[ "${now}" != "${old}" ]] || return 0
    ( umask 077; printf '%s\n' "${now}" > "${file}.new" && mv -f -- "${file}.new" "${file}" ) 2>/dev/null || true
    [[ -n "${old}" ]] || return 0
    printf '%s' "${old//$'\n'/, }"
    return 1
}

module_local_backup() (
    set +e
    local src name path pattern
    log "--- [local] Backing up ${SOURCES[*]} to ${LOCAL_REPO} ---"

    sources_ready || return "${RC_FAIL}"

    if ! ensure_repo "local" "${LOCAL_REPO}" "${LOCAL_PASSWORD_FILE}" "" "${LOCAL_MOUNTPOINT}" ""; then
        return "${RC_FAIL}"
    fi

    local -a args=(--tag "${RESTIC_TAG}" --host "${RESTIC_HOST}")
    [[ "${ONE_FILE_SYSTEM}" == "yes" ]] && args+=(--one-file-system)
    [[ -n "${EXCLUDE_FILE}" ]] && args+=(--exclude-file "${EXCLUDE_FILE}")
    args+=("${EXTRA_BACKUP_ARGS[@]}")

    # Never back up our own repositories or temp files: each run would save
    # the packs the previous one wrote, growing without end.
    local follow
    local -A own_paths=()    # path -> follow symlinks?
    is_abs_path "${LOCAL_REPO}" && own_paths["${LOCAL_REPO}"]="yes"
    [[ -n "${LOCAL_TMP}" ]] && own_paths["${LOCAL_TMP}"]="yes"
    for name in "${TARGETS[@]}"; do
        path="$(target_var "${name}" REPO)"
        is_abs_path "${path}" && own_paths["${path}"]="no"
    done
    for src in "${SOURCES[@]}"; do
        for path in "${!own_paths[@]}"; do
            follow="${own_paths[${path}]}"
            pattern="$(exclude_pattern "${path}" "${src}" "${follow}")"
            [[ -n "${pattern}" ]] || continue
            log "[local] ${path} is inside backup source ${src} -- excluding it"
            args+=(--exclude "${pattern}")
        done
    done

    # Exit 3 = snapshot written but some source files could not be read:
    # a WARNING (retention still runs), not a failed backup.
    local backup_rc module_rc shrink_msg shrink_rc old_sources
    # Next to RUN_LOG, so on_exit removes it if this module is killed.
    if [[ -n "${RUN_LOG}" ]]; then
        RUN_CAPTURE="${RUN_LOG}.backup"
    else
        RUN_CAPTURE="$(mktemp)" || RUN_CAPTURE=""
    fi
    run_logged "${RESTIC_BIN}" "${RETRY_LOCK_ARGS[@]}" backup "${args[@]}" "${SOURCES[@]}"
    backup_rc=$?
    case "${backup_rc}" in
        0)
            log "[local] Backup complete."
            module_rc="${RC_OK}"
            ;;
        3)
            log "[local] WARNING: snapshot created, but some source files could not be read (restic exit 3) -- see errors above"
            module_rc="${RC_WARN}"
            ;;
        *)
            log "[local] ERROR: restic backup failed (exit ${backup_rc})"
            module_rc="${RC_FAIL}"
            grep -qiE 'no space left on device|disk quota exceeded' "${RUN_CAPTURE:-/dev/null}" \
                && module_rc="${RC_NOSPACE}"
            rm -f "${RUN_CAPTURE}"
            return "${module_rc}"
            ;;
    esac

    shrink_msg="$(shrink_check "${RUN_CAPTURE:-/dev/null}")"
    shrink_rc=$?
    if (( shrink_rc == 2 )); then
        log "[local] WARNING: the shrink guard could not run: ${shrink_msg} -- fix that, or set SHRINK_GUARD_PERCENT=0"
        module_rc="${RC_WARN}"
    elif (( shrink_rc != 0 )); then
        log "[local] WARNING: ${shrink_msg}. Retention is SKIPPED on every repository this run, and until the" \
            "files are back. If they were removed on purpose, run: $0 --accept-shrink ${CONFIG_FILE}"
        module_rc="${RC_SHRUNK}"
    fi
    if ! old_sources="$(sources_check)"; then
        log "[local] WARNING: BACKUP_SOURCE changed (it was: ${old_sources}). The newest snapshots of the old set are" \
            "never removed by retention, so their data stays on every repository until you delete them -- see" \
            "\"Changing BACKUP_SOURCE\" in README.md. You are told this once."
        (( module_rc != RC_OK )) || module_rc="${RC_WARN}"
    fi
    rm -f "${RUN_CAPTURE}"
    return "${module_rc}"
)

# module_free_space -- the backup ran out of space: delete the data it left
# behind. `forget --prune` does that only if it also removes a snapshot, which
# it usually does not when there is no new one. No snapshot is touched, so this
# is safe while retention is on hold. Repacking (for packs that are only partly
# unused) writes first: none at first, then no more than there is free space.
module_free_space() (
    set +e
    local limit
    log "[local] Disk full -- removing what the failed backup left behind ..."
    for limit in 0 free; do
        [[ "${limit}" == "0" ]] || limit="$(repack_limit)"
        if ! run_logged "${RESTIC_BIN}" -r "${LOCAL_REPO}" --password-file "${LOCAL_PASSWORD_FILE}" \
            "${RETRY_LOCK_ARGS[@]}" prune --max-repack-size "${limit}"; then
            log "[local] WARNING: that failed -- free some space on the local disk by hand"
            return "${RC_FAIL}"
        fi
    done
)

# repack_limit -- free space on the local repo's disk as a restic size.
repack_limit() {
    local free
    free="$(free_kib "${LOCAL_REPO}")" || free=""
    printf '%s' "${free:+${free}K}"
    [[ -n "${free}" ]] || printf '0'
}

# module_local_retention -- forget/prune on the local repo. Runs after the
# targets so that every reachable target has copied a snapshot before it
# can be pruned locally.
module_local_retention() (
    set +e
    log "--- [local] Retention ---"
    apply_retention "local" "${LOCAL_REPO}" "${LOCAL_PASSWORD_FILE}" \
        "${KEEP_DAILY}" "${KEEP_WEEKLY}" "${KEEP_MONTHLY}" "${KEEP_YEARLY}"
)

# module_target NAME [verify] -- copy snapshots to one target and apply
# retention, or verify the target instead. With --validate only check that the
# target is usable, with --status print its row of the table.
module_target() (
    set +e
    local name="$1"
    local action="${2:-copy}"
    local type repo password_file env_file mountpoint fstypes recover check restore_test
    local module_rc="${RC_OK}" retention_rc limit id mark have
    local -a keep_values=() keep_args=() copy_ids=()

    type="$(target_var "${name}" TYPE)"
    repo="$(target_var "${name}" REPO)"
    password_file="$(target_var "${name}" PASSWORD_FILE)"
    env_file="$(target_var "${name}" ENV_FILE)"
    mountpoint="$(target_var "${name}" MOUNTPOINT)"
    fstypes="$(target_var "${name}" MOUNT_FSTYPE)"
    recover="$(target_var "${name}" AUTOMOUNT_RECOVER no)"
    check="$(target_var "${name}" CHECK no)"
    restore_test="$(target_var "${name}" RESTORE_TEST yes)"
    limit="$(target_var "${name}" TIMEOUT 0)"
    [[ "${type}" == "path" ]] || { mountpoint=""; fstypes=""; }
    if (( limit > 0 )); then
        # shellcheck disable=SC2030  # for this module only, on purpose
        RESTIC_RUN=(timeout -k "${TIMEOUT_KILL_AFTER}" "${limit}" "${RESTIC_BIN}")
    fi

    log "--- [${name}] Target '${name}' (type ${type}): ${repo} ---"

    if ! check_secret_file "${name}" "${password_file}"; then
        return "${RC_FAIL}"
    fi

    case "${type}" in
        path)
            if [[ -n "${mountpoint}" ]] && ! ensure_mount "${name}" "${mountpoint}" "${fstypes}" "${recover}"; then
                log "[${name}] ERROR: refusing to touch ${repo} -- its mount is not available"
                return "${RC_FAIL}"
            fi
            if ! path_responds "${mountpoint:-${repo}}"; then
                log "[${name}] ERROR: ${mountpoint:-${repo}} does not respond (server down?) -- skipping this target"
                return "${RC_FAIL}"
            fi
            ;;
        s3)
            if ! source_env_file "${name}" "${env_file}"; then
                return "${RC_FAIL}"
            fi
            if [[ -z "${AWS_ACCESS_KEY_ID:-}" || -z "${AWS_SECRET_ACCESS_KEY:-}" ]]; then
                log "[${name}] ERROR: AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY not set after sourcing ${env_file}"
                return "${RC_FAIL}"
            fi
            ;;
        url)
            if [[ -n "${env_file}" ]] && ! source_env_file "${name}" "${env_file}"; then
                return "${RC_FAIL}"
            fi
            ;;
    esac

    if [[ "${MODE}" == "status" ]]; then
        status_repo "${name}" "target:${name}" "${repo}" "${password_file}"
        return
    fi

    if ! ensure_repo "${name}" "${repo}" "${password_file}" copy-chunker "${mountpoint}" "${fstypes}"; then
        return "${RC_FAIL}"
    fi
    [[ "${REPO_INIT_WARNED}" == "yes" ]] && module_rc="${RC_WARN}"
    if [[ "${MODE}" == "validate" ]]; then
        return "${RC_OK}"
    fi
    if [[ "${action}" == "verify" ]]; then
        verify_repo "target:${name}" "${repo}" "${password_file}"
        return
    fi

    keep_values=("$(target_var "${name}" KEEP_DAILY "${KEEP_DAILY}")"
                 "$(target_var "${name}" KEEP_WEEKLY "${KEEP_WEEKLY}")"
                 "$(target_var "${name}" KEEP_MONTHLY "${KEEP_MONTHLY}")"
                 "$(target_var "${name}" KEEP_YEARLY "${KEEP_YEARLY}")")
    mapfile -d '' keep_args < <(retention_args "${keep_values[@]}")

    # Copy only what this target's retention would keep (see copy_selection).
    # Everything is copied if there is no retention, if the policy can't be
    # trusted (COPY_ALL: with a wrong clock it would drop the new snapshot),
    # or if it can't be evaluated.
    if (( ${#keep_args[@]} > 0 )) && [[ "${COPY_ALL}" != "yes" ]]; then
        # "oldest" extras only seed an empty target: one with history has an
        # older snapshot in that role and would prune them again.
        have="$(latest_snapshots "${repo}" "${password_file}" --host "${RESTIC_HOST}")"
        [[ "${have}" == *'"time":'* ]] || have=""
        while read -r id mark; do
            [[ -n "${mark}" && -n "${have}" ]] || copy_ids+=("${id}")
        done < <(copy_selection "${keep_args[@]}")
        if (( ${#copy_ids[@]} == 0 )); then
            log "[${name}] could not work out which snapshots this target's retention keeps -- copying all"
        fi
    fi
    # Ids or filters: restic rejects both together. The ids are already
    # limited to RESTIC_TAG and RESTIC_HOST.
    local -a copy_what=("${copy_ids[@]}")
    if (( ${#copy_ids[@]} == 0 )); then
        copy_what=(--tag "${RESTIC_TAG}" --host "${RESTIC_HOST}")
    fi

    log "[${name}] Copying snapshots ..."
    if ! run_logged "${RESTIC_RUN[@]}" "${RETRY_LOCK_ARGS[@]}" copy \
        --from-repo "${LOCAL_REPO}" \
        --from-password-file "${LOCAL_PASSWORD_FILE}" \
        -r "${repo}" \
        --password-file "${password_file}" \
        "${copy_what[@]}"; then
        log "[${name}] ERROR: copy failed"
        return "${RC_FAIL}"
    fi
    log "[${name}] Copy complete."

    apply_retention "${name}" "${repo}" "${password_file}" "${keep_values[@]}"
    retention_rc=$?
    case "${retention_rc}" in
        "${RC_OK}") ;;
        "${RC_WARN}") module_rc="${RC_WARN}" ;;
        *) return "${RC_FAIL}" ;;
    esac

    if [[ -n "${RESTORE_TEST_FILE}" && "${restore_test}" == "yes" ]]; then
        local want got
        log "[${name}] Restore test: ${RESTORE_TEST_FILE} from the latest snapshot ..."
        if ! want="$(dump_sha256 "${LOCAL_REPO}" "${LOCAL_PASSWORD_FILE}")"; then
            log "[${name}] WARNING: restore test skipped -- ${RESTORE_TEST_FILE} is not in the local repo's latest snapshot"
            module_rc="${RC_WARN}"
        elif ! got="$(dump_sha256 "${repo}" "${password_file}")"; then
            log "[${name}] ERROR: restore test FAILED -- could not read ${RESTORE_TEST_FILE} back from ${repo}"
            return "${RC_FAIL}"
        elif [[ "${got}" != "${want}" ]]; then
            log "[${name}] ERROR: restore test FAILED -- ${RESTORE_TEST_FILE} restored from ${repo} differs from the local copy"
            return "${RC_FAIL}"
        else
            log "[${name}] Restore test OK (sha256 ${want:0:16}...)"
        fi
    fi

    if [[ "${check}" == "yes" ]]; then
        log "[${name}] Running repository structure check ..."
        if ! run_logged "${RESTIC_RUN[@]}" -r "${repo}" --password-file "${password_file}" \
            "${RETRY_LOCK_ARGS[@]}" check; then
            log "[${name}] ERROR: repository check failed"
            return "${RC_FAIL}"
        fi
    fi
    return "${module_rc}"
)

# dump_sha256 REPO PASSWORD_FILE -- sha256 of RESTORE_TEST_FILE in REPO's
# latest RESTIC_TAG/RESTIC_HOST snapshot (streamed with `restic dump`, no
# temp files). Returns 1 if it can't be read.
dump_sha256() {
    local sum
    # shellcheck disable=SC2031
    sum="$("${RESTIC_RUN[@]}" -r "$1" --password-file "$2" --no-lock dump \
        --tag "${RESTIC_TAG}" --host "${RESTIC_HOST}" latest "${RESTORE_TEST_FILE}" 2>/dev/null \
        | sha256sum; exit "${PIPESTATUS[0]}")" || return 1
    printf '%s' "${sum%% *}"
}

module_local_check() (
    set +e
    local -a args=()
    if [[ -n "${CHECK_READ_DATA_SUBSET}" ]]; then
        args=(--read-data-subset "${CHECK_READ_DATA_SUBSET}")
    fi
    log "--- [check] Checking local repository${CHECK_READ_DATA_SUBSET:+ (reading ${CHECK_READ_DATA_SUBSET} of data)} ---"
    if ! run_logged "${RESTIC_BIN}" "${RETRY_LOCK_ARGS[@]}" check "${args[@]}"; then
        log "[check] ERROR: repository check failed"
        return "${RC_FAIL}"
    fi
    return "${RC_OK}"
)

module_local_verify() (
    set +e
    verify_repo "local" "${LOCAL_REPO}" "${LOCAL_PASSWORD_FILE}"
)

# duration SECONDS -- in one unit, e.g. "9 hours".
duration() {
    local n="$1" unit="second" step
    (( n >= 0 )) || { printf 'in the future'; return; }
    for step in "60 minute" "60 hour" "24 day"; do
        (( n >= ${step% *} * (${step% *} == 24 ? 2 : 1) )) || break
        n=$(( n / ${step% *} ))
        unit="${step#* }"
    done
    printf '%s %s' "${n}" "${unit}"
    (( n == 1 )) || printf 's'
}

# status_repo NAME LABEL REPO PASSWORD_FILE -- one row of the --status table
# (read-only, no lock). Returns 1 if there is no snapshot or it can't be read.
readonly STATUS_ROW='%-16s %-17s %-12s %-10s %s\n'
status_repo() {
    local name="$1" label="$2"
    local json newest now ok verified="never" errors
    now="$(date +%s)"
    read -r _ ok _ < <(verify_state "${label}")
    (( ok == 0 )) || verified="$(duration "$(( now - ok ))") ago"
    errors="$(mktemp)" || return 1
    if ! json="$(timeout -k "${TIMEOUT_KILL_AFTER}" "${STATUS_TIMEOUT}" "${RESTIC_BIN}" -r "$3" --password-file "$4" \
        --no-lock snapshots --tag "${RESTIC_TAG}" --host "${RESTIC_HOST}" --json 2>"${errors}")"; then
        log "[${name}] ERROR: could not list the snapshots: $(tail -n 1 "${errors}" | grep . || echo "no answer in ${STATUS_TIMEOUT}s")"
        rm -f -- "${errors}"
        # shellcheck disable=SC2059
        printf "${STATUS_ROW}" "${name}" "NOT READABLE" "-" "-" "${verified}"
        return 1
    fi
    rm -f -- "${errors}"
    newest="$(newest_time "${json}")" || newest=""
    if [[ -z "${newest}" ]]; then
        # shellcheck disable=SC2059
        printf "${STATUS_ROW}" "${name}" "none" "-" "0" "${verified}"
        return 1
    fi
    # shellcheck disable=SC2059
    printf "${STATUS_ROW}" "${name}" "$(date -d "@${newest}" '+%Y-%m-%d %H:%M')" "$(duration "$(( now - newest ))")" \
        "$(grep -o '"time":"' <<< "${json}" | wc -l)" "${verified}"
}

# status_last_run -- the last run as remember_run kept it, and what else is
# known without touching a repository. Returns 1 if it failed.
status_last_run() {
    local file started="" ended="" status="" subject="" line held rc=0
    file="$(state_path last)"
    if { read -r started ended status subject; } 2>/dev/null < "${file}" && is_uint "${ended:0:9}"; then
        printf 'Last run: %s (%s ago, took %s): %s\n' "$(date -d "@${started}" '+%Y-%m-%d %H:%M')" \
            "$(duration "$(( $(date +%s) - ended ))")" "$(duration "$(( ended - started ))")" "${subject}"
        while IFS= read -r line; do
            [[ "${line}" == *": OK" ]] || printf '  %s\n' "${line}"
        done < <(tail -n +2 "${file}")
        [[ "${status}" != "failure" ]] || rc=1
    else
        printf 'Last run: none recorded (kept since version 2.4.0)\n'
    fi
    # The lock is only tried if a run left its mark: taking it, even for a
    # moment, could turn away a backup that is just starting.
    file="$(state_path running)"
    if [[ -e "${file}" ]]; then
        if flock -n "${LOCK_FILE}" true 2>/dev/null; then
            printf 'The run started %s was killed before it could report.\n' "$(head -n 1 "${file}")"
            rc=1
        else
            printf 'A backup is running now, since %s.\n' "$(head -n 1 "${file}")"
        fi
    fi
    held="$(sed -n 3p "$(state_path files)" 2>/dev/null)" || held=""
    [[ -z "${held}" ]] || printf 'Retention is on hold since %s: many files went missing (see --accept-shrink).\n' "${held}"
    return "${rc}"
}

# run_module MODULE [ARGS...] -- run MODULE and return its status. It runs in
# the background because bash delays traps while a foreground command runs:
# a signal sent only to this script (`docker stop`, `kill PID`) would wait
# for restic to finish, usually until the SIGKILL that follows.
run_module() {
    local rc=0
    "$@" &
    MODULE_PID=$!
    wait "${MODULE_PID}" || rc=$?
    MODULE_PID=""
    return "${rc}"
}

# record_module LABEL RC [SKIP_REASON] -- file a module's outcome.
record_module() {
    local label="$1"
    local rc="$2"
    local reason="${3:-}"
    case "${rc}" in
        "${RC_OK}")
            MODULE_SUMMARY+=("${label}: OK")
            ;;
        "${RC_WARN}")
            MODULE_SUMMARY+=("${label}: WARNING")
            WARNINGS+=("${label}")
            ;;
        "${RC_SKIP}")
            MODULE_SUMMARY+=("${label}: SKIPPED${reason:+ (${reason})}")
            ;;
        *)
            MODULE_SUMMARY+=("${label}: FAILED")
            FAILURES+=("${label}")
            ;;
    esac
}

# ==============================================================================
# Main
# ==============================================================================

if [[ "${MODE}" == "backup" ]]; then
    mkdir -p "$(dirname "${LOG_FILE}")" 2>/dev/null || true
    RUN_LOG="$(mktemp "${TMPDIR:-/tmp}/restic-backup-run.XXXXXX" 2>/dev/null)" || RUN_LOG=""
fi
trap 'on_exit $?' EXIT

# ---- Accept a shrink -------------------------------------------------------------
if [[ "${MODE}" == "accept-shrink" ]]; then
    if (( ${#CONFIG_ERRORS[@]} > 0 )); then
        echo "ERROR: ${CONFIG_FILE} did not load cleanly: ${CONFIG_ERRORS[*]}" >&2
        exit 1
    fi
    # A run in progress would write the old count back.
    if [[ -e "${LOCK_FILE}" ]] && ! flock -n "${LOCK_FILE}" true; then
        echo "ERROR: a backup is running -- try again when it is done" >&2
        exit 1
    fi
    baseline="$(state_path files)"
    if [[ -z "$(sed -n 3p "${baseline}" 2>/dev/null)" ]]; then
        echo "Nothing to accept: retention is not on hold for ${CONFIG_FILE}."
        exit 0
    fi
    # Without it the next run compares with its parent, the small snapshot.
    rm -f -- "${baseline}"
    log "Shrink accepted (--accept-shrink): the next run takes the current state as normal"
    exit 0
fi

# ---- Status ----------------------------------------------------------------------
if [[ "${MODE}" == "status" ]]; then
    exit_code=0
    # First: it needs no repository, and preflight exits if e.g. a disk is gone.
    status_last_run || exit_code=1
    echo
    preflight
    # shellcheck disable=SC2059
    printf "${STATUS_ROW}" "Repository" "Newest snapshot" "Age" "Snapshots" "Data verified"
    ( status_repo "local" "local" "${LOCAL_REPO}" "${LOCAL_PASSWORD_FILE}" ) || exit_code=1
    for name in "${TARGETS[@]}"; do
        row="$(module_target "${name}")" || exit_code=1
        # Nothing came out if it couldn't be reached.
        # shellcheck disable=SC2059
        [[ -n "${row}" ]] || row="$(printf "${STATUS_ROW}" "${name}" "NOT REACHABLE" "-" "-" "-")"
        printf '%s\n' "${row}"
    done
    exit "${exit_code}"
fi

preflight

# ---- Validate mode -------------------------------------------------------------
if [[ "${MODE}" == "validate" ]]; then
    log "Config ${CONFIG_FILE}: static checks passed"
    if [[ "${PREFLIGHT_WARNED}" == "yes" ]]; then
        record_module "config" "${RC_WARN}"
    fi
    rc=0
    sources_ready || rc="${RC_FAIL}"
    ( set +e; ensure_repo "local" "${LOCAL_REPO}" "${LOCAL_PASSWORD_FILE}" "" "${LOCAL_MOUNTPOINT}" "" ) || rc=$?
    record_module "local" "${rc}"
    for name in "${TARGETS[@]}"; do
        rc=0; module_target "${name}" || rc=$?
        record_module "target ${name}" "${rc}"
    done
    log "===== Validation summary ====="
    for line in "${MODULE_SUMMARY[@]}"; do
        log "  ${line}"
    done
    if (( ${#FAILURES[@]} > 0 )); then
        log "Validation found problems."
        exit 1
    fi
    log "Validation OK."
    exit 0
fi

# ---- Backup mode ---------------------------------------------------------------
if [[ -n "${LOCAL_TMP}" ]]; then
    # Private if we create it. An existing directory keeps its mode: with
    # LOCAL_TMP=/var/tmp a chmod 700 would break every other user of it.
    if [[ ! -d "${LOCAL_TMP}" ]]; then
        ( umask 077; mkdir -p "${LOCAL_TMP}" )
    fi
    export TMPDIR="${LOCAL_TMP}"
fi

mkdir -p "$(dirname "${LOCK_FILE}")"
if [[ -L "${LOCK_FILE}" ]]; then
    fail "${LOCK_FILE} is a symlink -- refusing to open it (it would be truncated as root)"
fi
exec 200>"${LOCK_FILE}"
if ! flock -n 200; then
    fail "another backup run is already in progress (lock: ${LOCK_FILE})"
fi

log "===== Starting restic backup (restic-backup.sh ${SCRIPT_VERSION}, host ${RESTIC_HOST}) ====="
healthcheck_ping "/start" || true
state_init
if [[ "${PREFLIGHT_WARNED}" == "yes" ]]; then
    record_module "preflight" "${RC_WARN}"
fi

# `restic check` builds a temporary cache (restic-check-cache-*) inside the
# restic cache directory and deletes it on exit; a killed run leaves it
# behind, one per interrupted check. We hold the run lock, so day-old ones
# are leftovers.
check_cache_parent="${RESTIC_CACHE_DIR:-${XDG_CACHE_HOME:-${HOME:-/root}/.cache}/restic}"
if [[ -d "${check_cache_parent}" ]]; then
    find "${check_cache_parent}" -mindepth 1 -maxdepth 1 -type d -name 'restic-check-cache-*' -mmin +1440 \
        -exec rm -rf -- {} + 2>/dev/null \
        || log "WARNING: could not remove old restic check caches in ${check_cache_parent}"
fi

# `cmd || rc=$?` keeps a non-zero module status from tripping `set -e`.
rc=0; run_module module_snapshot_sanity || rc=$?
if (( rc == RC_CLOCK )); then
    block_retention "the system clock is behind the newest snapshot (see the [sanity] warning)"
    COPY_ALL="yes"
    record_module "snapshot sanity (clock)" "${RC_WARN}"
elif (( rc != RC_OK )); then
    record_module "snapshot sanity" "${RC_WARN}"
fi

rc=0; run_module module_local_backup || rc=$?
if (( rc == RC_SHRUNK )); then
    block_retention "the new snapshot is much smaller than the last normal one (see the [local] warning)"
    rc="${RC_WARN}"
elif shrink_held; then
    # No new file count (e.g. the backup failed), so an earlier run's hold
    # stands: the targets would prune the good snapshots.
    block_retention "an earlier snapshot was much smaller than the last normal one, and this run could not tell if the files are back"
fi
# A full disk stays full unless retention runs: every later backup would fail.
# Safe without a new snapshot, as forget keeps the newest ones of each tier.
disk_full="no"
if (( rc == RC_NOSPACE )); then
    disk_full="yes"
    use_spare_tmp
    run_module module_free_space || true
    PRUNE_ARGS=(--max-repack-size "$(repack_limit)")
    rc="${RC_FAIL}"
else
    use_spare_tmp
fi
record_module "local backup" "${rc}"
local_backup_rc="${rc}"

target_failed="no"
# Repositories that worked in this run (labels as in verify_state).
declare -a reachable=()
if (( local_backup_rc == RC_OK || local_backup_rc == RC_WARN )); then
    reachable+=("local")
fi
for name in "${TARGETS[@]}"; do
    rc=0; run_module module_target "${name}" || rc=$?
    record_module "target ${name}" "${rc}"
    if (( rc != RC_OK && rc != RC_WARN )); then
        target_failed="yes"
    elif [[ "$(target_var "${name}" VERIFY yes)" == "yes" ]]; then
        reachable+=("target:${name}")
    fi
done

# Local retention last: a target that is unreachable for longer than the
# local retention window would otherwise never receive the snapshots pruned
# meanwhile (a permanent gap in its history, e.g. lost offsite monthlies).
if (( local_backup_rc != RC_OK && local_backup_rc != RC_WARN )) && [[ "${disk_full}" != "yes" ]]; then
    record_module "local retention" "${RC_SKIP}" "local backup failed"
elif [[ "${target_failed}" == "yes" && "${LOCAL_RETENTION_WAITS_FOR_TARGETS}" == "yes" ]]; then
    log "[local] Retention skipped: a target failed, keeping local snapshots until every target has copied them" \
        "(LOCAL_RETENTION_WAITS_FOR_TARGETS=yes)"
    record_module "local retention" "${RC_SKIP}" "a target failed"
else
    rc=0; run_module module_local_retention || rc=$?
    record_module "local retention" "${rc}"
fi

rc=0; run_module module_local_check || rc=$?
record_module "local repository check" "${rc}"

# Last, so that it can cost neither a backup nor a copy if it is cut off.
verify_label="$(verify_pick "${reachable[@]}")"
if [[ "${verify_label}" == "local" ]]; then
    rc=0; run_module module_local_verify || rc=$?
    record_module "verify local" "${rc}"
elif [[ -n "${verify_label}" ]]; then
    rc=0; run_module module_target "${verify_label#target:}" verify || rc=$?
    record_module "verify ${verify_label#target:}" "${rc}"
fi

# ---- Wrap-up --------------------------------------------------------------------
log "===== Summary ====="
for line in "${MODULE_SUMMARY[@]}"; do
    log "  ${line}"
done

if (( ${#FAILURES[@]} > 0 )); then
    status="failure"
    subject="FAILED (${#FAILURES[@]} of ${#MODULE_SUMMARY[@]} steps)"
    outcome="completed with ${#FAILURES[@]} failed step(s)"
    exit_code=1
elif (( ${#WARNINGS[@]} > 0 )); then
    status="warning"
    subject="WARNING (${#WARNINGS[@]} of ${#MODULE_SUMMARY[@]} steps)"
    outcome="completed with ${#WARNINGS[@]} warning(s) and no failures"
    exit_code=0
else
    status="success"
    subject="OK (${#MODULE_SUMMARY[@]} steps)"
    outcome="completed successfully"
    exit_code=0
fi
log "===== restic backup ${outcome} ====="

report_body="$(cat <<EOF
restic-backup.sh on ${HOST_NAME} ${outcome}.

Warnings and errors:
$(log_problems)

Failed steps:
$(printf '  - %s\n' "${FAILURES[@]:-(none)}")

Steps with warnings:
$(printf '  - %s\n' "${WARNINGS[@]:-(none)}")

Full summary:
$(printf '  %s\n' "${MODULE_SUMMARY[@]}")

Time: $(now_ts)

--- last 60 log lines ---
$(log_tail 60)
EOF
)"
notify "${status}" "${subject}" "${report_body}"
exit "${exit_code}"
