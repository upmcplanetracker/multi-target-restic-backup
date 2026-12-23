#!/usr/bin/env bash
#
# install.sh -- install restic-backup.sh, its config template, systemd
# units and logrotate config. Safe to re-run: an existing config is never
# overwritten, the script and units are updated in place.
#
# Installed files that already exist with different content (e.g. a unit
# you edited) are copied to /var/backups/restic-backup-install/<timestamp>/
# first, then replaced atomically.
#
# Usage:
#   sudo ./install.sh [--time HH:MM] [--enable] [--no-systemd] [--config PATH]
#
#   --time HH:MM   daily run time for the timer (default: keep the installed
#                  timer's schedule; 03:00 on a first install)
#   --enable       enable + start the timer (default: installed, not enabled,
#                  so you can --validate and do a manual run first)
#   --no-systemd   don't install systemd units (e.g. you use cron)
#   --config PATH  config location (default /etc/restic-backup.env)

set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SRC_DIR
readonly BIN_DST="/usr/local/sbin/restic-backup.sh"
readonly UNIT_DIR="/etc/systemd/system"
readonly LOGROTATE_DST="/etc/logrotate.d/restic-backup"

RUN_TIME=""
ENABLE_TIMER="no"
INSTALL_SYSTEMD="yes"
CONFIG="/etc/restic-backup.env"

usage() {
    sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while (( $# > 0 )); do
    case "$1" in
        --time) RUN_TIME="${2:?--time needs HH:MM}"; shift ;;
        --enable) ENABLE_TIMER="yes" ;;
        --no-systemd) INSTALL_SYSTEMD="no" ;;
        --config) CONFIG="${2:?--config needs a path}"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

if [[ "${EUID}" -ne 0 ]]; then
    echo "run as root (sudo ./install.sh)" >&2
    exit 1
fi
if [[ -n "${RUN_TIME}" && ! "${RUN_TIME}" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
    echo "--time must be HH:MM (24h), got '${RUN_TIME}'" >&2
    exit 2
fi

say() { printf '==> %s\n' "$*"; }

BACKUP_DIR="/var/backups/restic-backup-install/$(date '+%Y%m%d-%H%M%S')"
readonly BACKUP_DIR
WORK="$(mktemp -d)"
readonly WORK
PENDING=""   # half-written file next to its destination (see install_file)
trap 'rm -rf "${WORK}"; [[ -z "${PENDING}" ]] || rm -f -- "${PENDING}"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# install_file SRC DST MODE -- install SRC as DST (root:root, MODE)
# atomically: a run interrupted half-way never leaves a truncated script or
# unit behind. An existing DST with different content is backed up first.
install_file() {
    local src="$1" dst="$2" mode="$3" tmp
    if [[ -e "${dst}" ]] && cmp -s "${src}" "${dst}"; then
        chmod "${mode}" "${dst}"
        return 0
    fi
    if [[ -e "${dst}" ]]; then
        install -d -o root -g root -m 0700 "${BACKUP_DIR}"
        cp -p -- "${dst}" "${BACKUP_DIR}/"
        say "Saved the previous ${dst} to ${BACKUP_DIR}/"
    fi
    tmp="$(mktemp "$(dirname "${dst}")/.$(basename "${dst}").XXXXXX")"
    PENDING="${tmp}"
    install -o root -g root -m "${mode}" "${src}" "${tmp}"
    # On disk before the rename: otherwise a power loss right after it can
    # leave an empty file under the final name.
    sync -- "${tmp}"
    mv -f -- "${tmp}" "${dst}"
    PENDING=""
}

# config_is_safe -- the config is executed by bash as root: only source it
# if it passes the same checks restic-backup.sh applies (root-owned, not
# group/other-writable, not a symlink, no CRLF).
config_is_safe() {
    local perms
    [[ -f "${CONFIG}" && ! -L "${CONFIG}" ]] || return 1
    [[ "$(stat -c '%u' "${CONFIG}")" == 0 ]] || return 1
    perms="$(stat -c '%a' "${CONFIG}")"
    (( (8#${perms} & 8#022) == 0 )) || return 1
    ! grep -q $'\r' "${CONFIG}"
}

# config_get NAME DEFAULT -- value of NAME from the config (DEFAULT if unset,
# empty, or the config can't be read safely). Unbound variables in the
# config are tolerated.
config_get() {
    (
        set +eu
        if config_is_safe; then
            # shellcheck disable=SC2317,SC2329  # called by the config
            exit() { :; }    # one in the config must not end this subshell early
            # shellcheck disable=SC1090
            source "${CONFIG}" >/dev/null 2>&1
            unset -f exit
        fi
        printf '%s' "${!1:-$2}"
    )
}

# ---- Dependencies (report only; package names differ per distro) ---------------
missing=()
for tool in restic flock findmnt timeout; do
    command -v "${tool}" >/dev/null 2>&1 || missing+=("${tool}")
done
if (( ${#missing[@]} > 0 )); then
    say "WARNING: not found in PATH: ${missing[*]}"
    say "         restic >= 0.17 is required -- see README.md (Installing restic)"
elif ! "$(command -v restic)" version >/dev/null 2>&1; then
    say "WARNING: 'restic version' failed"
fi
command -v mail >/dev/null 2>&1 || say "NOTE: no 'mail' command -- email notifications need e.g. mailutils + an MTA"

# ---- Script --------------------------------------------------------------------
say "Installing ${BIN_DST}"
install_file "${SRC_DIR}/restic-backup.sh" "${BIN_DST}" 0755

# ---- Config + secrets directory ------------------------------------------------
install -d -o root -g root -m 0700 /etc/restic
if [[ -e "${CONFIG}" ]]; then
    say "Keeping existing config ${CONFIG}"
else
    say "Creating ${CONFIG} from .env.example -- edit it before the first run"
    # Atomic as well: a truncated config would be kept as "existing" by every
    # later install.
    install_file "${SRC_DIR}/.env.example" "${CONFIG}" 0600
fi

# ---- logrotate -----------------------------------------------------------------
if ! config_is_safe; then
    say "WARNING: ${CONFIG} is not root-owned/600 (or is a symlink / has CRLF line endings) -- not reading it;"
    say "         using defaults for the log path and automount drop-in. Fix it and re-run install.sh."
fi
log_file="$(config_get LOG_FILE /var/log/restic-backup.log)"
if [[ -d /etc/logrotate.d ]]; then
    say "Installing ${LOGROTATE_DST} (for ${log_file})"
    # awk + ENVIRON: the path is used literally (no sed metacharacters).
    # Quoted if it has blanks; logrotate would read it as two files.
    [[ "${log_file}" == *[[:space:]]* ]] && log_file="\"${log_file}\""
    LOGF="${log_file}" awk '$0 == "/var/log/restic-backup.log {" { print ENVIRON["LOGF"] " {"; next } { print }' \
        "${SRC_DIR}/examples/logrotate.conf" > "${WORK}/logrotate"
    install_file "${WORK}/logrotate" "${LOGROTATE_DST}" 0644
fi

# ---- systemd -------------------------------------------------------------------
if [[ "${INSTALL_SYSTEMD}" == "yes" ]]; then
    if ! command -v systemctl >/dev/null 2>&1; then
        say "systemctl not found -- skipping systemd units (use cron, see README.md)"
    else
        # Re-running without --time keeps the installed schedule: every
        # OnCalendar= line of it, there may be several runs a day.
        on_calendar="OnCalendar=*-*-* ${RUN_TIME:-03:00}:00"
        if [[ -z "${RUN_TIME}" && -f "${UNIT_DIR}/restic-backup.timer" ]] \
            && existing="$(grep '^OnCalendar=' "${UNIT_DIR}/restic-backup.timer")"; then
            on_calendar="${existing}"
        fi
        say "Installing systemd units (${on_calendar//$'\n'/, })"
        cp "${SRC_DIR}/examples/systemd/restic-backup.service" "${WORK}/service"
        if [[ "${CONFIG}" != "/etc/restic-backup.env" ]]; then
            # Quoted for systemd (paths with spaces); awk keeps it literal.
            CFG="${CONFIG}" awk '/^# Environment=RESTIC_BACKUP_CONFIG=/ {
                    print "Environment=\"RESTIC_BACKUP_CONFIG=" ENVIRON["CFG"] "\""; next } { print }' \
                "${SRC_DIR}/examples/systemd/restic-backup.service" > "${WORK}/service"
        fi
        install_file "${WORK}/service" "${UNIT_DIR}/restic-backup.service" 0644
        OC="${on_calendar}" awk '/^OnCalendar=/ { if (!done++) print ENVIRON["OC"]; next } { print }' \
            "${SRC_DIR}/examples/systemd/restic-backup.timer" > "${WORK}/timer"
        install_file "${WORK}/timer" "${UNIT_DIR}/restic-backup.timer" 0644

        # Automount drop-in, generated from path targets with
        # AUTOMOUNT_RECOVER=yes in the config (if it has been edited yet).
        mapfile -t automount_units < <(
            set +eu
            config_is_safe || exit 0
            # shellcheck disable=SC2317,SC2329  # called by the config
            exit() { :; }    # see config_get
            # shellcheck disable=SC1090
            source "${CONFIG}" >/dev/null 2>&1
            unset -f exit
            # Array or multi-line value: see TARGET_LIST in restic-backup.sh.
            target_list="${ENABLED_TARGETS[*]}"
            read -r -a names <<< "${target_list//[$'\n\t']/ }"
            for name in "${names[@]}"; do
                upper="${name^^}"
                type_var="TARGET_${upper}_TYPE"; mp_var="TARGET_${upper}_MOUNTPOINT"
                rec_var="TARGET_${upper}_AUTOMOUNT_RECOVER"
                if [[ "${!type_var:-}" == "path" && -n "${!mp_var:-}" && "${!rec_var:-no}" == "yes" ]]; then
                    systemd-escape --path --suffix=automount "${!mp_var}"
                fi
            done
        )
        dropin_dir="${UNIT_DIR}/restic-backup.service.d"
        dropin="${dropin_dir}/automounts.conf"
        dropin_header="# Generated by install.sh from ${CONFIG}. Re-run install.sh after changing targets."
        if (( ${#automount_units[@]} > 0 )); then
            say "Writing ${dropin} (${automount_units[*]})"
            install -d -m 0755 "${dropin_dir}"
            {
                echo "${dropin_header}"
                echo "[Unit]"
                echo "Wants=${automount_units[*]}"
                echo "After=${automount_units[*]}"
            } > "${WORK}/automounts.conf"
            install_file "${WORK}/automounts.conf" "${dropin}" 0644
        elif [[ -f "${dropin}" ]] && grep -q '^# Generated by install.sh' < <(head -n 1 "${dropin}"); then
            # Targets changed: a stale generated drop-in would keep pulling in
            # automounts that are no longer backup targets.
            say "Removing stale ${dropin} (no AUTOMOUNT_RECOVER path targets in ${CONFIG} any more)"
            install -d -o root -g root -m 0700 "${BACKUP_DIR}"
            mv -f -- "${dropin}" "${BACKUP_DIR}/"
        fi

        if ! systemctl daemon-reload; then
            say "WARNING: systemctl daemon-reload failed (is systemd running?) -- units installed but not loaded"
        elif [[ "${ENABLE_TIMER}" == "yes" ]]; then
            systemctl enable --now restic-backup.timer
            say "Timer enabled: $(systemctl list-timers restic-backup.timer --no-legend | awk '{print $1, $2, $3}')"
        fi
    fi
fi

cat <<EOF

Next steps:
  1. Edit ${CONFIG} and create the password / credentials files it names
     (root-owned, chmod 600). Save copies of them OFF this machine.
  2. sudo ${BIN_DST} --validate ${CONFIG}
  3. sudo systemctl start restic-backup.service   (or run the script directly)
     then: sudo tail -n 50 ${log_file}
EOF
if [[ "${INSTALL_SYSTEMD}" == "yes" && "${ENABLE_TIMER}" != "yes" ]]; then
    echo "  4. sudo systemctl enable --now restic-backup.timer"
fi
