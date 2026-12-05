#!/usr/bin/env bash
#
# install.sh -- install restic-backup.sh, its config template, systemd
# units and logrotate config. Safe to re-run: an existing config is never
# overwritten, the script and units are updated in place.
#
# Usage:
#   sudo ./install.sh [--time HH:MM] [--enable] [--no-systemd] [--config PATH]
#
#   --time HH:MM   daily run time for the timer (default 03:00)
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

RUN_TIME="03:00"
ENABLE_TIMER="no"
INSTALL_SYSTEMD="yes"
CONFIG="/etc/restic-backup.env"

usage() {
    sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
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
if [[ ! "${RUN_TIME}" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
    echo "--time must be HH:MM (24h), got '${RUN_TIME}'" >&2
    exit 2
fi

say() { printf '==> %s\n' "$*"; }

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
install -o root -g root -m 0755 "${SRC_DIR}/restic-backup.sh" "${BIN_DST}"

# ---- Config + secrets directory ------------------------------------------------
install -d -o root -g root -m 0700 /etc/restic
if [[ -e "${CONFIG}" ]]; then
    say "Keeping existing config ${CONFIG}"
else
    say "Creating ${CONFIG} from .env.example -- edit it before the first run"
    install -o root -g root -m 0600 "${SRC_DIR}/.env.example" "${CONFIG}"
fi

# ---- logrotate -----------------------------------------------------------------
if [[ -d /etc/logrotate.d ]]; then
    log_file="$(
        # shellcheck disable=SC1090
        source "${CONFIG}" >/dev/null 2>&1 || true
        printf '%s' "${LOG_FILE:-/var/log/restic-backup.log}"
    )"
    say "Installing ${LOGROTATE_DST} (for ${log_file})"
    sed "s#^/var/log/restic-backup.log {#${log_file} {#" \
        "${SRC_DIR}/examples/logrotate.conf" > "${LOGROTATE_DST}"
    chmod 0644 "${LOGROTATE_DST}"
fi

# ---- systemd -------------------------------------------------------------------
if [[ "${INSTALL_SYSTEMD}" == "yes" ]]; then
    if ! command -v systemctl >/dev/null 2>&1; then
        say "systemctl not found -- skipping systemd units (use cron, see README.md)"
    else
        say "Installing systemd units (daily at ${RUN_TIME})"
        install -o root -g root -m 0644 "${SRC_DIR}/examples/systemd/restic-backup.service" \
            "${UNIT_DIR}/restic-backup.service"
        if [[ "${CONFIG}" != "/etc/restic-backup.env" ]]; then
            sed -i "s|^# Environment=RESTIC_BACKUP_CONFIG=.*|Environment=RESTIC_BACKUP_CONFIG=${CONFIG}|" \
                "${UNIT_DIR}/restic-backup.service"
        fi
        sed "s|^OnCalendar=.*|OnCalendar=*-*-* ${RUN_TIME}:00|" \
            "${SRC_DIR}/examples/systemd/restic-backup.timer" > "${UNIT_DIR}/restic-backup.timer"
        chmod 0644 "${UNIT_DIR}/restic-backup.timer"

        # Automount drop-in, generated from path targets with
        # AUTOMOUNT_RECOVER=yes in the config (if it has been edited yet).
        mapfile -t automount_units < <(
            # shellcheck disable=SC1090
            source "${CONFIG}" >/dev/null 2>&1 || exit 0
            for name in ${ENABLED_TARGETS:-}; do
                upper="${name^^}"
                type_var="TARGET_${upper}_TYPE"; mp_var="TARGET_${upper}_MOUNTPOINT"
                rec_var="TARGET_${upper}_AUTOMOUNT_RECOVER"
                if [[ "${!type_var:-}" == "path" && -n "${!mp_var:-}" && "${!rec_var:-no}" == "yes" ]]; then
                    systemd-escape --path --suffix=automount "${!mp_var}"
                fi
            done
        )
        dropin_dir="${UNIT_DIR}/restic-backup.service.d"
        if (( ${#automount_units[@]} > 0 )); then
            say "Writing ${dropin_dir}/automounts.conf (${automount_units[*]})"
            install -d -m 0755 "${dropin_dir}"
            {
                echo "# Generated by install.sh from ${CONFIG}. Re-run install.sh after changing targets."
                echo "[Unit]"
                echo "Wants=${automount_units[*]}"
                echo "After=${automount_units[*]}"
            } > "${dropin_dir}/automounts.conf"
            chmod 0644 "${dropin_dir}/automounts.conf"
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
     then: sudo tail -n 50 $(printf '%s' "${log_file:-/var/log/restic-backup.log}")
EOF
if [[ "${INSTALL_SYSTEMD}" == "yes" && "${ENABLE_TIMER}" != "yes" ]]; then
    echo "  4. sudo systemctl enable --now restic-backup.timer"
fi
