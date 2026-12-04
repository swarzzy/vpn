#!/usr/bin/env bash
# As root through sudo. Usage: bash 31-ru-block.sh
# Xray routing: geosite:tld-ru, geosite:category-ru and geoip:ru go to `blocked`, domainStrategy IPIfNonMatch. Backs the
# database up, lets Xray test the candidate config, saves it through the panel API, restarts Xray (connections drop for a
# few seconds) and rolls back by itself if Xray does not return on 443. Refuses to run on a non-stock routing template.
set -u
umask 077
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
. /etc/x-ui/panel-credentials.env
P="${PANEL_PATH#/}"; P="${P%/}"; B="http://127.0.0.1:$PANEL_PORT${P:+/$P}"
J="$W/jar"
csrf() { curl -s -c "$J" -b "$J" "$B/csrf-token" | grep -o '"obj":"[^"]*"' | cut -d'"' -f4; }
api() { # api <path> [curl args]: POST with a fresh CSRF token on the logged-in session
  local p="$1"; shift
  curl -s -m 40 -c "$J" -b "$J" -X POST -H "X-CSRF-Token: $(csrf)" "$@" "$B/$p"
}
code="$(curl -s -c "$J" -b "$J" -o /dev/null -w '%{http_code}' -H "X-CSRF-Token: $(csrf)" \
  --data-urlencode "username=$PANEL_USER" --data-urlencode "password=$PANEL_PASS" "$B/login")"
unset PANEL_USER PANEL_PASS
[ "$code" = 200 ] || { echo "FAIL panel login http $code"; exit 1; }
systemctl start x-ui-backup.service || { echo "FAIL: no backup; nothing was changed"; exit 1; }
echo "backup: $(ls -1t /var/backups/x-ui/x-ui-*.db | head -1)"
api panel/api/xray/ > "$W/cur.json"
python3 - "$W" <<'PY' || exit 1
import json, sys
W = sys.argv[1]
d = json.load(open(W + "/cur.json"))
assert d["success"], d
o = json.loads(d["obj"]) if isinstance(d["obj"], str) else d["obj"]
x = o["xraySetting"]
if isinstance(x, str): x = json.loads(x)
open(W + "/orig.json", "w").write(json.dumps(x, indent=2))
open(W + "/url.txt", "w").write(o["outboundTestUrl"])
r = x["routing"]
assert r["domainStrategy"] == "AsIs" and len(r["rules"]) == 3, "template is not the expected stock one: " + json.dumps(r)
r["domainStrategy"] = "IPIfNonMatch"
r["rules"] += [{"type": "field", "domain": ["geosite:tld-ru", "geosite:category-ru"], "outboundTag": "blocked"},
               {"type": "field", "ip": ["geoip:ru"], "outboundTag": "blocked"}]
open(W + "/new.json", "w").write(json.dumps(x, indent=2))
print("new routing:", json.dumps(r))
PY
# Xray tests the candidate (the live config with the new routing) without touching the running instance
python3 - "$W" <<'PY' || exit 1
import json, sys
W = sys.argv[1]
c = json.load(open("/usr/local/x-ui/bin/config.json"))
c["routing"] = json.load(open(W + "/new.json"))["routing"]
json.dump(c, open(W + "/cand.json", "w"))
PY
out="$(XRAY_LOCATION_ASSET=/usr/local/x-ui/bin /usr/local/x-ui/bin/xray-linux-amd64 run -test -c "$W/cand.json" 2>&1)"; rc=$?
echo "$out" | tail -2
[ "$rc" = 0 ] || { echo "FAIL xray -test; nothing was applied"; exit 1; }
r="$(api panel/api/xray/update --data-urlencode "xraySetting@$W/new.json" --data-urlencode "outboundTestUrl@$W/url.txt")"
printf '%s' "$r" | grep -q '"success":true' || { echo "FAIL update: $r; nothing was applied"; exit 1; }
restart_and_wait() {
  api panel/api/server/restartXrayService > /dev/null
  for i in $(seq 1 25); do
    sleep 1
    ss -tlnH | awk '{print $4}' | grep -Eq '(^|:)443$' && pgrep -f 'bin/xray-linux-amd64' > /dev/null \
      && grep -q 'geoip:ru' /usr/local/x-ui/bin/config.json && return 0
  done
  return 1
}
if restart_and_wait; then echo "PASS Xray restarted, listens on 443, live config has the RU rules"; else
  echo "FAIL Xray did not come back with the new rules: rolling back to the original template"
  api panel/api/xray/update --data-urlencode "xraySetting@$W/orig.json" --data-urlencode "outboundTestUrl@$W/url.txt"; echo
  api panel/api/server/restartXrayService > /dev/null; sleep 5
  ss -tlnH | awk '{print $4}' | grep -Eq '(^|:)443$' && echo "rollback: 443 listening again" || echo "ROLLBACK FAILED"
  exit 1
fi
python3 -c 'import json; print(json.dumps(json.load(open("/usr/local/x-ui/bin/config.json"))["routing"]))'
