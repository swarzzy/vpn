#!/usr/bin/env bash
# As root through sudo. Usage: bash 04-limits.sh <ADMIN_USER> apply|cancel
# apply: arms a 3-minute dead-man's switch, writes the extra sshd limits, reloads sshd. The caller must then prove a
# FRESH admin login and run `cancel` (stops the switch). If nothing is done, the old config returns by itself.
set -euo pipefail
ADMIN=${1:?ADMIN_USER}
case "${2:?apply|cancel}" in
  apply)
    systemctl stop sshd-limits-revert.timer 2>/dev/null || true     # a switch left over from an earlier apply
    systemd-run --quiet --unit=sshd-limits-revert --on-active=180 \
      /bin/sh -c 'rm -f /etc/ssh/sshd_config.d/10-limits.conf && systemctl reload ssh'
    cat > /etc/ssh/sshd_config.d/10-limits.conf <<EOF
# Managed by the vpn runbook. Extra sshd limits; first value wins, so this beats sshd_config.
AllowUsers $ADMIN
MaxAuthTries 3
LoginGraceTime 20
X11Forwarding no
EOF
    chmod 644 /etc/ssh/sshd_config.d/10-limits.conf
    sshd -t && echo "sshd -t OK"
    sshd -T -C user="$ADMIN",host=client,addr=203.0.113.9 | grep -E '^(allowusers|maxauthtries|logingracetime|x11forwarding|allowtcpforwarding)'
    systemctl reload ssh
    echo "applied: prove a fresh login within 3 minutes, then run cancel" ;;
  cancel)
    systemctl stop sshd-limits-revert.timer
    systemctl is-active sshd-limits-revert.timer || true
    test -f /etc/ssh/sshd_config.d/10-limits.conf && echo "limits kept" ;;
  *) echo "usage: apply|cancel"; exit 2 ;;
esac
