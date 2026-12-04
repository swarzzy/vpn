#!/usr/bin/env bash
# As root through sudo (admin user, new SSH port). Usage: bash 03-lockdown.sh <ADMIN_USER> <SSH_PORT>
# Cancels the dead-man's switch of 02, closes port 22, then fail2ban, automatic security updates, scheduled reboot.
set -euo pipefail
ADMIN=${1:?ADMIN_USER}; SSH_PORT=${2:?SSH_PORT}
export DEBIAN_FRONTEND=noninteractive

# the caller proved the new path; refuse to close port 22 unless sshd and ufw really serve the new port
[ "$SSH_PORT" != 22 ] || { echo "ABORT: SSH_PORT is 22: run the port migration (02-ssh-fw) first"; exit 1; }
ss -tlnH | awk '{print $4}' | grep -E ":${SSH_PORT}\$" > /dev/null || { echo "ABORT: sshd does not listen on $SSH_PORT"; exit 1; }
ufw status | grep -E "^${SSH_PORT}/tcp +ALLOW" > /dev/null || { echo "ABORT: no ufw rule for $SSH_PORT"; exit 1; }
systemctl stop ssh-harden-revert.timer 2>/dev/null || true
sed -i '/^Port 22$/d' /etc/ssh/sshd_config.d/00-hardening.conf
sshd -t && systemctl reload ssh
ufw --force delete allow 22/tcp                 # removes the v4 and v6 rules
ss -tlnp | grep sshd

# fail2ban last on purpose: its default jail on port 22 would ban the workstation during the port migration
apt-get install -y -qq fail2ban < /dev/null
cat > /etc/fail2ban/jail.d/sshd-hardening.local <<EOF
# Managed by the vpn runbook.
[sshd]
enabled  = true
port     = ${SSH_PORT}
maxretry = 5
findtime = 10m
bantime  = 1h
bantime.increment = true
bantime.maxtime   = 1w
EOF
fail2ban-client -t
systemctl restart fail2ban
systemctl is-active fail2ban; systemctl is-enabled fail2ban
for i in $(seq 1 30); do fail2ban-client status sshd > /dev/null 2>&1 && break; sleep 1; done
fail2ban-client status sshd
fail2ban-client set sshd banip 192.0.2.1      # documentation address: cannot affect anyone
for i in $(seq 1 10); do nft list table inet f2b-table 2> /dev/null | grep dport > /dev/null && break; sleep 1; done
nft list table inet f2b-table | grep dport
fail2ban-client set sshd unbanip 192.0.2.1

apt-get install -y -qq unattended-upgrades < /dev/null
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
// Managed by the vpn runbook.
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
cat > /etc/apt/apt.conf.d/52unattended-upgrades-local <<'EOF'
// Managed by the vpn runbook. Read after 50unattended-upgrades, so it overrides it.
// unattended-upgrades itself never reboots. Reboots are done by reboot-if-required.timer
// (03:00 Moscow time, only when /run/reboot-required exists).
Unattended-Upgrade::Automatic-Reboot "false";
EOF
apt-config dump | grep -E 'APT::Periodic::(Update-Package-Lists|Unattended-Upgrade)|Unattended-Upgrade::Automatic-Reboot '
systemctl start apt-daily.service apt-daily-upgrade.service
[ "$(systemctl show -p Result --value apt-daily-upgrade.service)" = success ] || { echo "FAIL: apt-daily-upgrade did not succeed"; exit 1; }
systemctl list-timers 'apt-daily*' --no-pager

cat > /etc/systemd/system/reboot-if-required.service <<'EOF'
# Managed by the vpn runbook.
[Unit]
Description=Reboot if a package update requires it
# Only reboot when an update asked for it; otherwise this unit is skipped.
ConditionPathExists=/run/reboot-required

[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl reboot
EOF
cat > /etc/systemd/system/reboot-if-required.timer <<'EOF'
# Managed by the vpn runbook.
[Unit]
Description=Reboot if required, daily at 03:00 Moscow time

[Timer]
# systemd evaluates the zone suffix itself, so this stays 03:00 Moscow time
# regardless of the server's own timezone or its DST changes.
OnCalendar=*-*-* 03:00:00 Europe/Moscow
AccuracySec=1s
Persistent=false

[Install]
WantedBy=timers.target
EOF
chmod 644 /etc/systemd/system/reboot-if-required.{service,timer}
systemd-analyze verify /etc/systemd/system/reboot-if-required.service /etc/systemd/system/reboot-if-required.timer
systemctl daemon-reload
systemctl enable --now reboot-if-required.timer
systemctl is-enabled reboot-if-required.timer; systemctl is-active reboot-if-required.timer
echo "03-lockdown OK: port 22 closed, fail2ban, updates, reboot timer"
