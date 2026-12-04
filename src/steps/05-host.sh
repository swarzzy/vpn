#!/usr/bin/env bash
# As root through sudo: BBR with fq, a 1 GiB swapfile, swappiness 10. Usage: bash 05-host.sh
set -euo pipefail
[ "$(findmnt -no FSTYPE /)" != btrfs ] || { echo "ABORT: btrfs root: fallocate swapfile is unsafe"; exit 1; }
echo tcp_bbr > /etc/modules-load.d/bbr.conf
modprobe tcp_bbr
cat > /etc/sysctl.d/90-bbr.conf <<'EOT'
# Managed by the vpn runbook.
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOT
cat > /etc/sysctl.d/91-swap.conf <<'EOT'
# Managed by the vpn runbook.
vm.swappiness = 10
EOT
if [ ! -e /swapfile ]; then fallocate -l 1G /swapfile; chmod 600 /swapfile; mkswap /swapfile; fi
swapon --show=NAME | grep -qx /swapfile || swapon /swapfile
grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
/usr/sbin/sysctl --system >/dev/null
# systemd-resolved answers LLMNR on TCP/UDP 5355 on every interface in some cloud images: turn it off (ufw blocks it anyway)
if systemctl is-active --quiet systemd-resolved; then
  install -d -m 755 /etc/systemd/resolved.conf.d
  printf '# Managed by the vpn runbook.\n[Resolve]\nLLMNR=no\nMulticastDNS=no\n' > /etc/systemd/resolved.conf.d/90-no-llmnr.conf
  systemctl restart systemd-resolved
  for i in $(seq 1 10); do ss -lnH | grep -q ':5355 ' || break; sleep 1; done
  ss -lnH | grep -q ':5355 ' && { echo "FAIL: something still listens on 5355"; exit 1; }
  echo "LLMNR and mDNS off in systemd-resolved"
fi
echo "cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control) qdisc=$(cat /proc/sys/net/core/default_qdisc) swappiness=$(cat /proc/sys/vm/swappiness)"
/usr/sbin/swapon --show; free -m | sed -n 1,3p
[ "$(cat /proc/sys/net/ipv4/tcp_congestion_control)" = bbr ] && [ "$(cat /proc/sys/net/core/default_qdisc)" = fq ] || { echo "FAIL: bbr/fq not active"; exit 1; }
echo "05-host OK"
