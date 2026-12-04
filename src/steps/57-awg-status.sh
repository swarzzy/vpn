#!/usr/bin/env bash
# As root through sudo. Usage: bash 57-awg-status.sh
# Read-only: handshake age, traffic, where the peer connects from, rule counters, warnings. Prints no key or parameter.
. /etc/awg/awg.env
now=$(date +%s)
echo "service: $(systemctl is-active awg-quick@$AWG_IF), up since $(systemctl show awg-quick@$AWG_IF -p ActiveEnterTimestamp --value)"
echo "load: $(cut -d' ' -f1-3 /proc/loadavg)"
echo "--- peers (public key shortened)"
awg show "$AWG_IF" latest-handshakes | while read -r k t; do
  ep=$(awg show "$AWG_IF" endpoints | awk -v k="$k" '$1==k {print $2}')
  tr=$(awg show "$AWG_IF" transfer | awk -v k="$k" '$1==k {print $2, $3}')
  if [ "$t" = 0 ]; then age="never"; else age="$((now - t)) s ago"; fi
  echo "${k:0:8}...  handshake: $age  received/sent bytes: $tr  endpoint: ${ep:-none}"
done
echo "--- nft counters"
nft list chain inet awg prerouting 2>/dev/null | grep -E 'redirect' | sed 's/^\s*//'
nft list chain inet awg postrouting | grep masquerade | sed 's/^\s*//'
nft list chain inet awg forward | grep -E 'reject|drop' | sed 's/^\s*//; s/iifname "awg0" //' | cut -c1-120
echo "--- conntrack of the UDP port (flows seen)"; (conntrack -L -p udp 2>/dev/null | grep -c "dport=$AWG_PORT") 2>/dev/null || echo "conntrack tool not installed"
echo "--- warnings in the journal (awg-quick, kernel) since boot"
journalctl -u "awg-quick@$AWG_IF" -p warning --no-pager -o cat 2>/dev/null | tail -5
journalctl -k -p warning --no-pager -o cat 2>/dev/null | grep -iE 'amnezia|awg' | tail -5
echo "(end)"
