#!/usr/bin/env bash
# As root through sudo. Usage: bash 40-backup.sh
# Daily consistent copy of the 3x-ui database at 04:30 server time, newest 7 kept, root only.
set -euo pipefail
cat > /usr/local/sbin/x-ui-backup.sh <<'EOT'
#!/bin/sh
# Managed by the vpn runbook. Daily consistent copy of the 3x-ui database, keep the newest 7.
set -eu
d=/var/backups/x-ui
install -d -m 700 "$d"
f="$d/x-ui-$(date +%Y%m%d-%H%M%S).db"
sqlite3 /etc/x-ui/x-ui.db ".backup '$f'"
chmod 600 "$f"
ls -1t "$d"/x-ui-*.db | tail -n +8 | xargs -r rm -f
EOT
chmod 755 /usr/local/sbin/x-ui-backup.sh
cat > /etc/systemd/system/x-ui-backup.service <<'EOT'
# Managed by the vpn runbook.
[Unit]
Description=Back up the 3x-ui database

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/x-ui-backup.sh
EOT
cat > /etc/systemd/system/x-ui-backup.timer <<'EOT'
# Managed by the vpn runbook. 04:30 server time, after the 03:00 Moscow reboot window.
[Unit]
Description=Daily 3x-ui database backup

[Timer]
OnCalendar=*-*-* 04:30:00
Persistent=true

[Install]
WantedBy=timers.target
EOT
systemctl daemon-reload
systemctl enable --now x-ui-backup.timer
systemctl start x-ui-backup.service

systemctl is-enabled x-ui-backup.timer; systemctl is-active x-ui-backup.timer
systemctl show x-ui-backup.service -p Result
f=$(ls -1t /var/backups/x-ui/x-ui-*.db | head -1); sqlite3 "$f" 'pragma integrity_check'
for t in inbounds clients users settings; do echo "$t live=$(sqlite3 /etc/x-ui/x-ui.db "select count(*) from $t") backup=$(sqlite3 "$f" "select count(*) from $t")"; done
echo "40-backup OK"
