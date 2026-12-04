#!/usr/bin/env bash
# As root through sudo. Usage: bash 54-awg-start.sh
# Starts the tunnel and enables it at boot. From here UDP/<AWG_PORT> answers valid peers. Prints no key and no obfuscation parameter.
set -u
. /etc/awg/awg.env
U="awg-quick@$AWG_IF"
systemctl enable --now "$U" || { echo "FAIL: could not start $U"; journalctl -u "$U" -n 20 --no-pager; exit 1; }
sleep 2
echo "service: active=$(systemctl is-active $U) enabled=$(systemctl is-enabled $U)"
echo "requires/after: $(systemctl show $U -p Requires -p After | tr '\n' ' ' | grep -o 'awg-block.service' | head -1)"
ip -br addr show "$AWG_IF"; echo "mtu: $(ip link show "$AWG_IF" | grep -o 'mtu [0-9]*')"
echo "listen-port as configured: $([ "$(awg show "$AWG_IF" listen-port)" = "$AWG_PORT" ] && echo yes || echo NO)"
echo "peers: $(awg show "$AWG_IF" peers | wc -l); allowed-ips: $(awg show "$AWG_IF" allowed-ips | awk '{print $2,$3}')"
echo "latest handshakes (0 = none yet): $(awg show "$AWG_IF" latest-handshakes | awk '{print $2}')"
echo "UDP listeners: $(ss -ulnH | awk '{print $4}' | tr '\n' ' ')"
echo "forward chain counters (all 0 before any traffic):"; nft list chain inet awg forward | grep -c 'packets 0 bytes 0' | sed 's/^/  rules at zero: /'
echo "--- journal (commands only, no keys)"; journalctl -u "$U" -n 12 --no-pager -o cat
