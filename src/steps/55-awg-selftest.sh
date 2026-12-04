#!/usr/bin/env bash
# As root through sudo. Usage: bash 55-awg-selftest.sh <SERVER_IP>
# Loopback test of the LIVE tunnel with an independent client in a network namespace on the server: a temporary second peer,
# a veth pair, an amneziawg interface inside the namespace. Exercises the 3.1 handshake, forwarding, NAT, the ufw route rule and
# the Russian/private block. Does NOT test the user's app or the real network path. Both tunnel ends run on this server's
# vCPUs: the panel bot (if already on) may send a CPU alert. Everything temporary is removed on exit.
set -u
umask 077
SERVER_IP=${1:?usage: bash 55-awg-selftest.sh <SERVER_IP>}
. /etc/awg/awg.env
SRV=/etc/amnezia/amneziawg/$AWG_IF.conf
NS=awgtest; VH=awgv0; VN=awgv1; PEER_IP=10.89.37.9
TMP=$(mktemp -d); PUB=
pass=0; fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
cleanup() {
  [ -n "$PUB" ] && awg set "$AWG_IF" peer "$PUB" remove 2>/dev/null
  ip netns del $NS 2>/dev/null; ip link del $VH 2>/dev/null; rm -rf "$TMP"
}
trap cleanup EXIT
inns() { ip netns exec $NS "$@"; }

CKEY=$(awg genkey); PUB=$(printf '%s' "$CKEY" | awg pubkey); awg genpsk > "$TMP/psk"
awg set "$AWG_IF" peer "$PUB" preshared-key "$TMP/psk" allowed-ips "$PEER_IP/32" || { echo "FAIL: cannot add the temporary peer"; exit 1; }
{
  echo "[Interface]"; echo "PrivateKey = $CKEY"
  grep -E '^(Jc|Jmin|Jmax|S[1-4]|H[1-4]|HeaderProtectionKey|RandomTrailers) *=' "$SRV"
  echo; echo "[Peer]"; echo "PublicKey = $(awg show "$AWG_IF" public-key)"; echo "PresharedKey = $(cat "$TMP/psk")"
  echo "AllowedIPs = 0.0.0.0/0, ::/0"; echo "Endpoint = $SERVER_IP:$AWG_PORT"; echo "PersistentKeepalive = 5"
} > "$TMP/client.conf"

ip netns add $NS && ip link add $VH type veth peer name $VN && ip link set $VN netns $NS || { echo "FAIL: namespace setup"; exit 1; }
ip addr add 10.99.0.1/24 dev $VH; ip link set $VH up
ip -n $NS addr add 10.99.0.2/24 dev $VN; ip -n $NS link set $VN up; ip -n $NS link set lo up
ip -n $NS route add "$SERVER_IP/32" via 10.99.0.1
ip -n $NS link add awgc type amneziawg || { echo "FAIL: cannot create the client interface"; exit 1; }
inns awg setconf awgc "$TMP/client.conf" || { echo "FAIL: client config rejected"; exit 1; }
ip -n $NS addr add "$PEER_IP/32" dev awgc; ip -n $NS link set awgc mtu 1280 up
ip -n $NS route add default dev awgc
ip -n $NS -6 addr add fd00:89:37::9/128 dev awgc; ip -n $NS -6 route add default dev awgc

# 1. handshake and the tunnel address
inns ping -c2 -W3 10.89.37.1 >/dev/null 2>&1 && ok "ping to the server's tunnel address answered (handshake done)" || bad "no answer from 10.89.37.1"
hs=$(awg show "$AWG_IF" latest-handshakes | awk -v k="$PUB" '$1==k {print $2}')
[ "${hs:-0}" -gt 0 ] 2>/dev/null && ok "server shows a handshake for the temporary peer" || bad "no handshake recorded"

# 2. forwarding + NAT: the exit address seen by a foreign service
trace=$(inns curl -sS -m 12 https://1.1.1.1/cdn-cgi/trace 2>&1 | grep -E '^(ip|loc)=' | tr '\n' ' ')
echo "      1.1.1.1 trace through the tunnel: $trace"
case "$trace" in *"ip=$SERVER_IP"*) ok "exit address is $SERVER_IP (forwarding, route rule and NAT work)";; *) bad "unexpected exit address";; esac

# 3. blocks: must fail fast, not time out
fastfail() { local url=$1 label=$2 s e rc d
  s=$(date +%s%N); inns curl -sS -m 6 -o /dev/null "$url" >/dev/null 2>&1; rc=$?; e=$(date +%s%N); d=$(( (e - s) / 1000000 ))
  echo "      $label: curl exit $rc after ${d} ms"
  [ "$rc" != 0 ] && [ "$d" -lt 2000 ] && ok "$label is refused fast" || bad "$label was not refused fast (exit $rc, ${d} ms)"; }
RU_IP=$(getent ahostsv4 ya.ru | awk 'NR==1 {print $1}'); RU_IP=${RU_IP:-5.255.255.242}
fastfail "http://$RU_IP/" "Russian address ($RU_IP, ya.ru)"
fastfail http://169.254.169.254/ "metadata address 169.254.169.254"
fastfail http://10.0.0.1/ "private address 10.0.0.1"
inns curl -sS -m 10 -o /dev/null http://1.1.1.1/ >/dev/null 2>&1 && ok "a foreign address (1.1.1.1) still works" || bad "1.1.1.1 failed"

# 4. IPv6 must not leave the tunnel
inns curl -6 -sS -m 6 -o /dev/null "https://[2606:4700:4700::1111]/" >/dev/null 2>&1 && bad "IPv6 reached the internet" || ok "IPv6 does not get out"

# 5. a bulk download through the tunnel against the same download straight from the server (MTU, padding, CPU)
URL="https://speed.cloudflare.com/__down?bytes=20000000"
base=$(curl -sS -m 25 -o /dev/null -w '%{size_download} %{speed_download}' "$URL" 2>/dev/null)
bytes=$(inns curl -sS -m 25 -o /dev/null -w '%{size_download} %{speed_download}' "$URL" 2>/dev/null)
bs=${base##* }; ts=${bytes##* }
echo "      20 MB direct from the server (bytes, bytes/s): $base"
echo "      20 MB through the tunnel     (bytes, bytes/s): $bytes"
[ "${bytes%% *}" = 20000000 ] && ok "20 MB arrived intact through the tunnel" || bad "the bulk download did not complete"
awk -v t="${ts%.*}" -v b="${bs%.*}" 'BEGIN { exit !(b > 0 && t * 2 >= b) }'   && ok "tunnel speed is at least half of the direct speed" || echo "WARN  tunnel speed is under half of the direct speed (see the numbers above)"
echo "      load while idle: $(cut -d' ' -f1-3 /proc/loadavg)"

echo "--- forward chain counters now"; nft list chain inet awg forward | grep -E 'reject|drop' | sed 's/^\s*//; s/iifname "awg0" //' | cut -c1-110
echo "result: $pass passed, $fail failed"
[ "$fail" = 0 ]
