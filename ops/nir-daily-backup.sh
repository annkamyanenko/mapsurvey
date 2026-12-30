#!/bin/bash
# Install a local daily database snapshot for the self-hosted pilot.
# No data or credentials leave the server.
set -euo pipefail
umask 077
service=nir-db-backup.service
timer=nir-db-backup.timer
dest=/opt/mapsurvey-native/backups/daily
install -d -m 700 "$dest"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat > "$work/backup" <<'SCRIPT'
#!/bin/bash
set -euo pipefail
umask 077
dest=/opt/mapsurvey-native/backups/daily
install -d -m 700 "$dest"
f="$(mktemp "$dest/.database-XXXXXX")"
trap 'rm -f "$f"' EXIT
runuser -u postgres -- pg_dump -p 55434 -Fc mapsurveypilot > "$f"
pg_restore -l "$f" > /dev/null
pg_restore -f /dev/null "$f"
mv -T "$f" "$dest/database-$(date -u +%Y%m%dT%H%M%SZ).dump"
SCRIPT
cat > "$work/$service" <<'UNIT'
[Unit]
Description=Private daily geosurvey database backup

[Service]
Type=oneshot
UMask=0077
ExecStart=/usr/local/sbin/nir-db-backup
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=6
TimeoutStartSec=300
UNIT
cat > "$work/$timer" <<'UNIT'
[Unit]
Description=Daily geosurvey database backup

[Timer]
OnCalendar=*-*-* 03:15:00 Europe/Moscow
Persistent=true
Unit=nir-db-backup.service

[Install]
WantedBy=timers.target
UNIT
bash -n "$work/backup"
systemd-analyze calendar '*-*-* 03:15:00 Europe/Moscow' >/dev/null
for f in /usr/local/sbin/nir-db-backup /etc/systemd/system/"$service" /etc/systemd/system/"$timer"; do
  test ! -e "$f" || { echo "Existing configuration: $f; not replacing"; exit 1; }
done
install -m 700 "$work/backup" /usr/local/sbin/nir-db-backup
install -m 644 "$work/$service" "/etc/systemd/system/$service"
install -m 644 "$work/$timer" "/etc/systemd/system/$timer"
systemd-analyze verify "/etc/systemd/system/$service" "/etc/systemd/system/$timer"
systemctl daemon-reload
systemctl start "$service"
systemctl enable --now "$timer"
systemctl is-active "$timer"
systemctl list-timers "$timer" --no-pager
find "$dest" -maxdepth 1 -name 'database-*.dump' -printf '%f %s bytes mode=%m\n'
echo 'BACKUP TIMER ACTIVE; FIRST SNAPSHOT CHECKED'
