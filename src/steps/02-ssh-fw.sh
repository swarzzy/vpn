#!/usr/bin/env bash
# As root over the initial SSH session (port 22). Usage: bash 02-ssh-fw.sh <SSH_PORT>
# Firewall on (22 + SSH_PORT open), sshd on both ports, no root login, no passwords. Arms a 15-minute dead-man's switch
# that undoes the sshd change (not the firewall rules) unless 03-lockdown.sh cancels it after the new path is proven.
set -euo pipefail
SSH_PORT=${1:?SSH_PORT}
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] && [ "$SSH_PORT" -ge 20000 ] && [ "$SSH_PORT" -le 31999 ] || { echo "ABORT: SSH_PORT must be 20000-31999"; exit 1; }
other=$(ss -tlnpH | awk -v p=":${SSH_PORT}\$" '$4 ~ p && $0 !~ /sshd/' || true)      # sshd's own listener (a rerun) is fine
[ -z "$other" ] || { echo "ABORT: port $SSH_PORT is used by another process"; exit 1; }

ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp comment 'ssh (temporary, remove after migration)'
ufw allow "${SSH_PORT}/tcp" comment 'ssh'
ufw --force enable

systemctl stop ssh-harden-revert.timer 2>/dev/null || true       # a switch left over from an aborted earlier run
systemd-run --quiet --unit=ssh-harden-revert --on-active=900 \
  /bin/sh -c 'rm -f /etc/ssh/sshd_config.d/00-hardening.conf && systemctl reload ssh'
cat > /etc/ssh/sshd_config.d/00-hardening.conf <<EOF
# Managed by the vpn runbook. Drop-ins are read before sshd_config; first value wins.
Port 22
Port ${SSH_PORT}
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
EOF
chmod 644 /etc/ssh/sshd_config.d/00-hardening.conf
sshd -t && echo "sshd -t OK"
sshd -T | grep -E '^(port|permitrootlogin|passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication)'
systemctl reload ssh
ss -tlnp | grep sshd
ufw status verbose | head -12
echo "02-ssh-fw OK: prove the admin login on port $SSH_PORT within 15 minutes"
