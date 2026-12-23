#!/usr/bin/env bash
#
# tests/install-smoke.sh -- run install.sh for real, re-run it, and start the
# installed service (sandboxed with hardening.conf) under systemd.
#
# This INSTALLS restic-backup on the machine it runs on. For CI runners and
# throwaway VMs only.

set -euo pipefail

if [[ "${1:-}" != "--modify-this-system" || "${EUID}" -ne 0 ]]; then
    echo "Usage: sudo tests/install-smoke.sh --modify-this-system   (throwaway machines only)" >&2
    exit 2
fi
if [[ -e /etc/restic-backup.env ]]; then
    echo "/etc/restic-backup.env exists -- this machine is in use, refusing" >&2
    exit 2
fi

cd "$(dirname "${BASH_SOURCE[0]}")/.."
readonly UNITS=/etc/systemd/system

die() { echo "FAIL: $*" >&2; exit 1; }

./install.sh --time 04:15
cmp .env.example /etc/restic-backup.env || die "config template not installed intact"
[[ "$(stat -c '%a %u' /etc/restic-backup.env)" == "600 0" ]] || die "config mode/owner"
grep -qx 'OnCalendar=\*-\*-\* 04:15:00' "${UNITS}/restic-backup.timer" || die "--time not applied"

# A second daily run and an edited config must survive a re-install.
sed -i '/^OnCalendar=/a OnCalendar=*-*-* 16:15:00' "${UNITS}/restic-backup.timer"
install -d -m 755 /srv/smoke/src "/var/log/smoke logs"
echo data > /srv/smoke/src/file
echo secret > /etc/restic/local.pass
chmod 600 /etc/restic/local.pass
cat > /etc/restic-backup.env <<'CFG'
BACKUP_SOURCE=/srv/smoke/src
LOCAL_REPO=/srv/smoke/repo
LOCAL_PASSWORD_FILE=/etc/restic/local.pass
LOG_FILE="/var/log/smoke logs/backup.log"
ENABLED_TARGETS=(one auto)
TARGET_ONE_TYPE=path
TARGET_ONE_REPO=/srv/smoke/one
TARGET_ONE_PASSWORD_FILE=/etc/restic/local.pass
TARGET_AUTO_TYPE=path
TARGET_AUTO_REPO=/mnt/smoke/repo
TARGET_AUTO_PASSWORD_FILE=/etc/restic/local.pass
TARGET_AUTO_MOUNTPOINT=/mnt/smoke
TARGET_AUTO_AUTOMOUNT_RECOVER=yes
CFG
./install.sh
[[ "$(grep -c '^OnCalendar=' "${UNITS}/restic-backup.timer")" == 2 ]] || die "an OnCalendar= line was lost"
grep -q 'mnt-smoke.automount' "${UNITS}/restic-backup.service.d/automounts.conf" \
    || die "target after the first in an ENABLED_TARGETS array ignored"
if command -v logrotate >/dev/null; then
    logrotate -d /etc/logrotate.d/restic-backup 2>&1 | tee /tmp/logrotate.out
    grep -qF 'considering log /var/log/smoke logs/backup.log' /tmp/logrotate.out || die "logrotate: path with a space"
fi
leftovers="$(find /usr/local/sbin /etc -maxdepth 3 -name '.restic-backup*')"
[[ -z "${leftovers}" ]] || die "temporary files left behind: ${leftovers}"

# `exit` in the config: used to give a logrotate file without a path, or to
# abort the install half-way.
echo 'exit 3' >> /etc/restic-backup.env
./install.sh
grep -qF '"/var/log/smoke logs/backup.log" {' /etc/logrotate.d/restic-backup || die "exit in config: logrotate path lost"
[[ -e "${UNITS}/restic-backup.service.d/automounts.conf" ]] || die "exit in config: automounts.conf lost"
sed -i '/^exit 3$/d' /etc/restic-backup.env

# Run it as a sandboxed service. mnt-smoke doesn't exist, so drop that target.
sed -i 's/^ENABLED_TARGETS=.*/ENABLED_TARGETS=(one)/' /etc/restic-backup.env
./install.sh
[[ ! -e "${UNITS}/restic-backup.service.d/automounts.conf" ]] || die "stale automounts.conf kept"
sed 's#-/mnt/backup#-/srv/smoke#' examples/systemd/restic-backup.service.d/hardening.conf \
    > "${UNITS}/restic-backup.service.d/hardening.conf"
systemctl daemon-reload
systemd-analyze verify "${UNITS}/restic-backup.service" "${UNITS}/restic-backup.timer"
if ! systemctl start restic-backup.service; then
    journalctl -u restic-backup --no-pager | tail -n 30
    tail -n 60 "/var/log/smoke logs/backup.log"
    die "service failed"
fi
tail -n 12 "/var/log/smoke logs/backup.log"
grep -q 'target one: ' "/var/log/smoke logs/backup.log" || die "target not run"
! grep -q 'STATE_DIR .* not writable' "/var/log/smoke logs/backup.log" || die "STATE_DIR not writable in the sandbox"
grep -qx /srv/smoke/repo /var/lib/restic-backup/known-repos || die "state not kept"
echo "install smoke test OK"
