#!/usr/bin/env bash
# As root through sudo. Usage: bash 30-inbound.sh <DOMAIN> <SSH_PORT>
# VLESS + Reality inbound on 443 (target = the decoy, uTLS fingerprint firefox), the one client `main`, a check of the served
# share link, ufw 443/tcp, and removal of the panel API token. Keys and ids are generated here and never printed.
set -euo pipefail
umask 077
trap 'rm -f /tmp/inbound.json /tmp/client.json /tmp/body' EXIT
DOMAIN=${1:?DOMAIN}; SSH_PORT=${2:?SSH_PORT}
. /etc/x-ui/panel-credentials.env
X=/usr/local/x-ui
wait_panel() { for i in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$PANEL_PORT/$PANEL_PATH/" && break; sleep 1; done; }
wait_panel
# Resumable: the database is snapshotted before the first change. A rerun after a partial run (inbound added, then a
# failure) puts the snapshot back, so nothing is added twice. The snapshot is removed when this step succeeds.
SNAP=/etc/x-ui/x-ui.db.pre-inbound
if [ -s "$SNAP" ]; then
  echo "a partial earlier run left changes: restoring the database from before it"
  systemctl stop x-ui
  rm -f /etc/x-ui/x-ui.db-wal /etc/x-ui/x-ui.db-shm
  install -m 600 -o root -g root "$SNAP" /etc/x-ui/x-ui.db
  sed -i '/^SUB_ID=/d' /etc/x-ui/panel-credentials.env
  systemctl start x-ui
  wait_panel
else
  [ "$(sqlite3 /etc/x-ui/x-ui.db 'select count(*) from inbounds')" = 0 ] || { echo "ABORT: inbounds exist but no snapshot from an earlier run: not touching them"; exit 1; }
  sqlite3 /etc/x-ui/x-ui.db ".backup '$SNAP.tmp'"; chmod 600 "$SNAP.tmp"; mv "$SNAP.tmp" "$SNAP"
fi
TOKEN=$($X/x-ui setting -getApiToken 2>/dev/null | grep -Eo 'apiToken: .+' | awk '{print $2}')
B="http://127.0.0.1:$PANEL_PORT/$PANEL_PATH"
auth="Authorization: Bearer $TOKEN"
KEYS=$($X/bin/xray-linux-amd64 x25519)
PRIV=$(printf '%s\n' "$KEYS" | awk -F': *' '/^PrivateKey/{print $2}')
PUB=$(printf '%s\n' "$KEYS" | awk -F': *' '/^(Password|PublicKey)/{print $2; exit}')
SID=$(openssl rand -hex 8)
SUBID=$(openssl rand -base64 48 | tr -dc 'a-z0-9' | head -c 24)
[ ${#PRIV} -ge 40 ] && [ ${#PUB} -ge 40 ] && [ ${#SUBID} -eq 24 ] || { echo "key generation failed"; exit 1; }
python3 - "$DOMAIN" "$PRIV" "$PUB" "$SID" > /tmp/inbound.json <<'PY'
import json, sys
domain, priv, pub, sid = sys.argv[1:5]
settings = {"clients": [], "decryption": "none", "fallbacks": []}
stream = {
  "network": "tcp", "security": "reality", "externalProxy": [],
  "realitySettings": {
    "show": False, "xver": 0, "target": "127.0.0.1:8443", "serverNames": [domain],
    "privateKey": priv, "minClientVer": "", "maxClientVer": "", "maxTimediff": 0,
    "shortIds": [sid],
    "settings": {"publicKey": pub, "fingerprint": "firefox", "serverName": "", "spiderX": "/", "mldsa65Verify": ""}
  },
  "tcpSettings": {"acceptProxyProtocol": False, "header": {"type": "none"}}
}
sniffing = {"enabled": True, "destOverride": ["http", "tls", "quic"], "metadataOnly": False, "routeOnly": False}
print(json.dumps({
  "enable": True, "remark": "reality-443", "listen": "", "port": 443, "protocol": "vless",
  "expiryTime": 0, "total": 0, "tag": "in-443-tcp",
  "settings": json.dumps(settings), "streamSettings": json.dumps(stream), "sniffing": json.dumps(sniffing)
}))
PY
curl -s -H "$auth" -H 'Content-Type: application/json' -d @/tmp/inbound.json "$B/panel/api/inbounds/add" | python3 -c 'import sys,json; d=json.load(sys.stdin); print("success:", d.get("success"), "|", d.get("msg")); sys.exit(0 if d.get("success") else 1)'
rm -f /tmp/inbound.json
IID=$(curl -s -H "$auth" "$B/panel/api/inbounds/list" | python3 -c 'import sys,json; d=json.load(sys.stdin); print([i["id"] for i in d["obj"] if i["port"]==443][0])')
python3 - "$SUBID" "$IID" > /tmp/client.json <<'PY'
import json, sys
print(json.dumps({"client": {"email": "main", "subId": sys.argv[1], "flow": "xtls-rprx-vision", "enable": True,
  "limitIp": 0, "totalGB": 0, "expiryTime": 0, "tgId": 0, "comment": ""}, "inboundIds": [int(sys.argv[2])]}))
PY
curl -s -H "$auth" -H 'Content-Type: application/json' -d @/tmp/client.json "$B/panel/api/clients/add" | python3 -c 'import sys,json; d=json.load(sys.stdin); print("success:", d.get("success"), "|", d.get("msg")); sys.exit(0 if d.get("success") else 1)'
rm -f /tmp/client.json
printf 'SUB_ID=%s\n' "$SUBID" >> /etc/x-ui/panel-credentials.env          # appending keeps the file's mode 0600

sleep 15
ss -tlnpH | awk '{print $4, $6}' | sort | grep -E '(^|:)443 '

. /etc/x-ui/panel-credentials.env
curl -sk --resolve $DOMAIN:8443:127.0.0.1 -D - -o /tmp/body "https://$DOMAIN:8443/$SUB_PATH/$SUB_ID" | grep -iE '^(HTTP|content-type|profile-update-interval)'
python3 - <<'PY'
import base64, re, urllib.parse
txt = base64.b64decode(open('/tmp/body','rb').read()).decode().split()[0]
m = re.match(r'(\w+)://([^@]+)@([^:]+):(\d+)\?(.*?)(#.*)?$', txt)
scheme, uid, host, port, q, _ = m.groups(); p = dict(urllib.parse.parse_qsl(q))
print(scheme, host, port, {k: (p[k] if k in ('type','security','flow','sni','fp') else 'len %d' % len(p[k])) for k in ('type','security','flow','sni','fp','pbk','sid')})
PY
rm -f /tmp/body
ufw allow 443/tcp

echo | openssl s_client -connect 127.0.0.1:443 -servername $DOMAIN 2>/dev/null | grep -E 'subject=|issuer=|Verification'   # CN=$DOMAIN, Let's Encrypt, OK
curl -sk --resolve $DOMAIN:443:127.0.0.1 -o /dev/null -w '%{http_code} h%{http_version}\n' https://$DOMAIN/                # 200 h2
curl -sk --resolve $DOMAIN:443:127.0.0.1 -X POST -d '{}' -w ' %{http_code}\n' https://$DOMAIN/api/users/srp/verify-session   # ... 401

sqlite3 /etc/x-ui/x-ui.db "delete from api_tokens"; sqlite3 /etc/x-ui/x-ui.db "select count(*) from api_tokens"   # 0
[ "$(sqlite3 /etc/x-ui/x-ui.db "select count(*) from api_tokens")" = 0 ] || { echo "FAIL: API tokens remain"; exit 1; }
rm -f "$SNAP"
echo "30-inbound OK"
