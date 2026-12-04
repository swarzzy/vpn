#!/usr/bin/env bash
# As root through sudo. Usage: bash 91-test-reality.sh <DOMAIN>
# End-to-end test of the VLESS + Reality inbound with an independent client: the panel's own xray binary, configured from the
# live subscription, connects to the server's public name (the packet takes the loopback route on this host) and fetches
# things through it. Proves keys, flow, subscription link, exit address and the Russian block. It does NOT test the
# network path from the user: that is the user's own client test.
set -u
umask 077
DOMAIN=${1:?DOMAIN}
. /etc/x-ui/panel-credentials.env
W=$(mktemp -d); XP=
trap '[ -n "$XP" ] && kill "$XP" 2>/dev/null; rm -rf "$W"' EXIT
pass=0; fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
PUB=$(curl -4 -s -m 10 https://api.ipify.org)

curl -sk --resolve "$DOMAIN:8443:127.0.0.1" -o "$W/sub.b64" "https://$DOMAIN:8443/$SUB_PATH/$SUB_ID"
python3 - "$W" <<'PY' || { echo "FAIL  cannot build the client config from the subscription"; exit 1; }
import base64, json, re, sys, urllib.parse
W = sys.argv[1]
txt = base64.b64decode(open(W + "/sub.b64", "rb").read()).decode().split()[0]
m = re.match(r"vless://([^@]+)@([^:]+):(\d+)\?(.*?)(#.*)?$", txt)
uid, host, port, q, _ = m.groups(); p = dict(urllib.parse.parse_qsl(q))
assert p["security"] == "reality" and p["fp"] == "firefox" and p["flow"] == "xtls-rprx-vision", p
json.dump({"log": {"loglevel": "warning"},
 "inbounds": [{"listen": "127.0.0.1", "port": 19808, "protocol": "socks", "settings": {"udp": True}}],
 "outbounds": [{"protocol": "vless", "settings": {"vnext": [{"address": host, "port": int(port),
   "users": [{"id": uid, "encryption": "none", "flow": p["flow"]}]}]},
   "streamSettings": {"network": "tcp", "security": "reality", "realitySettings": {
     "serverName": p["sni"], "fingerprint": p["fp"], "publicKey": p["pbk"], "shortId": p["sid"], "spiderX": p.get("spx", "/")}}}]},
  open(W + "/client.json", "w"))
print("client config built: reality, flow xtls-rprx-vision, fingerprint firefox")
PY
/usr/local/x-ui/bin/xray-linux-amd64 run -c "$W/client.json" > "$W/xray.log" 2>&1 &
XP=$!; sleep 3
X="--socks5-hostname 127.0.0.1:19808"

exitip=$(curl -s -m 25 $X https://api.ipify.org)
[ "$exitip" = "$PUB" ] && ok "exit address through the tunnel is $PUB" || { bad "exit address '$exitip', expected $PUB"; tail -5 "$W/xray.log"; }
for u in example.com api.telegram.org www.google.com; do
  c=$(curl -s -k -m 15 $X -o /dev/null -w '%{http_code}' "https://$u/"); case "$c" in 2*|3*) ok "$u answers ($c)";; *) bad "$u failed ($c)";; esac
done
for u in ya.ru rutube.ru yandex.com vk.com; do
  s=$(date +%s%N); c=$(curl -s -k -m 12 $X -o /dev/null -w '%{http_code}' "https://$u/"); d=$(( ($(date +%s%N) - s) / 1000000 ))
  [ "$c" = 000 ] && [ "$d" -lt 3000 ] && ok "$u is refused fast (${d} ms)" || bad "$u was not blocked ($c, ${d} ms)"
done
ruip=$(getent ahostsv4 ya.ru | awk 'NR==1 {print $1}')
c=$(curl -s -k -m 12 --socks5 127.0.0.1:19808 -o /dev/null -w '%{http_code}' "https://${ruip:-5.255.255.242}/")
[ "$c" = 000 ] && ok "a bare Russian address is refused (client-side DNS)" || bad "bare Russian address answered ($c)"
down=$(curl -s -m 60 $X -o /dev/null -w '%{speed_download}' 'https://speed.cloudflare.com/__down?bytes=10000000')
awk -v d="${down:-0}" 'BEGIN { printf "      download through the tunnel (server side, one vCPU): %.0f Mbit/s\n", d * 8 / 1e6 }'
[ "${down%.*}" -gt 100000 ] 2>/dev/null && ok "10 MB downloaded through the tunnel" || bad "download through the tunnel failed or is under 0.8 Mbit/s"
echo "result: $pass passed, $fail failed"
[ "$fail" = 0 ]
