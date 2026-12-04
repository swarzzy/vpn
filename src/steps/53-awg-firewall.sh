#!/usr/bin/env bash
# As root through sudo. Usage: bash 53-awg-firewall.sh <SERVER_IP>
# IPv4 forwarding and the two ufw rules for the tunnel (UDP/<AWG_PORT> to <SERVER_IP>, IPv4 only; the route rule limited to the tunnel
# subnet, else ufw also adds an IPv6 forward rule). Only ADDS allow rules. Reads names and port from /etc/awg/awg.env.
set -eu
SERVER_IP=${1:?usage: bash 53-awg-firewall.sh <SERVER_IP>}
. /etc/awg/awg.env
: "${AWG_IF:?}" "${WAN_IF:?}" "${AWG_PORT:?}"

echo "before: ip_forward=$(sysctl -n net.ipv4.ip_forward) ipv6_forwarding=$(sysctl -n net.ipv6.conf.all.forwarding) v6 default: $(ip -6 route show default | head -1)"
cat > /etc/sysctl.d/92-awg.conf <<CONF
# Managed by the vpn runbook: IPv4 forwarding for the AmneziaWG tunnel (IPv6 forwarding stays 0)
net.ipv4.ip_forward = 1
CONF
chmod 644 /etc/sysctl.d/92-awg.conf
sysctl -q -p /etc/sysctl.d/92-awg.conf

# IPv4 only: the destination is the server's IPv4 address, so ufw makes no v6 rule (the NIC may have a global IPv6 address)
ufw allow proto udp from any to "$SERVER_IP" port "$AWG_PORT" comment 'amneziawg'
# the route rule is limited to the tunnel's IPv4 subnet: without `from`, ufw also adds an IPv6 forward rule
ufw route allow in on "$AWG_IF" out on "$WAN_IF" from "$AWG_SUBNET" comment 'amneziawg'

echo "--- after"
echo "ip_forward=$(sysctl -n net.ipv4.ip_forward) ipv6_forwarding=$(sysctl -n net.ipv6.conf.all.forwarding) v6 default: $(ip -6 route show default | head -1)"
ufw status verbose | sed -n '1,40p'
echo "--- ufw rules mentioning amneziawg: $(ufw status | grep -c amneziawg)"
