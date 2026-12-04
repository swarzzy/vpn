#!/usr/bin/env bash
# As root through sudo. Usage: bash 20-xui.sh <DOMAIN> <SSH_PORT>
# 3x-ui v3.8.5 from the official release (sha256 pinned here, cross-checked with the release's own checksums), loopback-only
# panel and subscription server with random ports and paths, the systemd service, and the subscription proxy block inside the decoy vhost. Secrets go to
# /etc/x-ui/panel-credentials.env (root 600); nothing secret is printed.
set -euo pipefail
DOMAIN=${1:?DOMAIN}; SSH_PORT=${2:?SSH_PORT}
VER=v3.8.5
# Pinned: the release's own checksums (asset digest, .sha256 file) come from the same place as the tarball, so a tampered
# release would pass them. Moving to another version: update VER and this value together, from a download you checked.
PIN_SHA256=6a85c110a04a727613c933c54ae602b8d37dab8876c6e20a6d46623010dd9d3c
GH_DIGEST=$(curl -fsS --retry 3 --connect-timeout 15 https://api.github.com/repos/MHSanaei/3x-ui/releases/tags/$VER \
  | python3 -c 'import sys, json; d = json.load(sys.stdin); print([a["digest"] for a in d["assets"] if a["name"] == "x-ui-linux-amd64.tar.gz"][0].split(":", 1)[-1])') || GH_DIGEST=
[ ${#GH_DIGEST} -eq 64 ] || { echo "note: no digest from the GitHub API (rate limit?): checking the pinned and the .sha256 values"; GH_DIGEST=; }
BASE=https://github.com/MHSanaei/3x-ui/releases/download/$VER
D=/root/xui-dl; rm -rf $D; install -d -m 700 $D; cd $D
curl -fLsS --retry 3 --connect-timeout 15 -o x-ui.tgz $BASE/x-ui-linux-amd64.tar.gz
curl -fLsS --retry 3 --connect-timeout 15 -o x-ui.tgz.sha256 $BASE/x-ui-linux-amd64.tar.gz.sha256
file_sum=$(awk 'NR==1{print $1}' x-ui.tgz.sha256); actual=$(sha256sum x-ui.tgz | awk '{print $1}')
[ "$actual" = "$PIN_SHA256" ] && [ "$actual" = "$file_sum" ] && [ "$actual" = "${GH_DIGEST:-$actual}" ] && echo CHECKSUMS MATCH || { echo CHECKSUM MISMATCH; exit 1; }
[ "$(tar tzf x-ui.tgz | grep -cE '^/|(^|/)\.\./' || true)" = 0 ] || { echo "ABORT: the tarball has absolute or .. paths"; exit 1; }

test ! -e /usr/local/x-ui || { echo "/usr/local/x-ui exists, stop"; exit 1; }
tar -C /usr/local -xzf /root/xui-dl/x-ui.tgz
chown -R root:root /usr/local/x-ui && chmod -R go-w /usr/local/x-ui
chmod +x /usr/local/x-ui/x-ui /usr/local/x-ui/x-ui.sh /usr/local/x-ui/bin/xray-linux-amd64
install -m 755 /usr/local/x-ui/x-ui.sh /usr/bin/x-ui
install -d -m 755 /var/log/x-ui
install -d -m 700 /etc/x-ui
/usr/local/x-ui/bin/xray-linux-amd64 version | sed -n 1p        # Xray 26.9.9 ...

rnd() { local s=""; while [ ${#s} -lt $1 ]; do s="$s$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')"; done; printf '%s' "${s:0:$1}"; }
port() { shuf -i 20000-31999 -n 1; }
PANEL_PORT=$(port); SUB_PORT=$(port)
while [ "$SUB_PORT" = "$PANEL_PORT" ] || [ "$PANEL_PORT" = $SSH_PORT ] || [ "$SUB_PORT" = $SSH_PORT ]; do PANEL_PORT=$(port); SUB_PORT=$(port); done
PANEL_PATH=$(rnd 18); PANEL_USER=$(rnd 10); PANEL_PASS=$(rnd 20); SUB_PATH=api/files/$(rnd 24)    # looks like an Ente API path
X=/usr/local/x-ui/x-ui
$X setting -username "$PANEL_USER" -password "$PANEL_PASS" -port "$PANEL_PORT" -webBasePath "$PANEL_PATH" >/dev/null
$X setting -listenIP 127.0.0.1 >/dev/null
umask 077
cat > /etc/x-ui/panel-credentials.env <<EOT
# Root-only. Written by 20-xui.sh. Never copy it into a repository or a chat.
PANEL_USER=$PANEL_USER
PANEL_PASS=$PANEL_PASS
PANEL_PORT=$PANEL_PORT
PANEL_PATH=$PANEL_PATH
SUB_PORT=$SUB_PORT
SUB_PATH=$SUB_PATH
EOT
chmod 600 /etc/x-ui/panel-credentials.env
# subscription settings, written before the first start so the sub server never binds a public address
DB=/etc/x-ui/x-ui.db
set_s() { if [ "$(sqlite3 $DB "select count(*) from settings where key='$1'")" = 0 ]; then
            sqlite3 $DB "insert into settings(key,value) values('$1','$2')"
          else sqlite3 $DB "update settings set value='$2' where key='$1'"; fi; }
set_s subEnable true
set_s subListen 127.0.0.1
set_s subPort "$SUB_PORT"
set_s subPath "/$SUB_PATH/"
set_s subURI "https://$DOMAIN/$SUB_PATH/"
set_s subJsonEnable false
set_s subClashEnable false
$X setting -show true | sed -E 's/(username|password|apiToken|webBasePath): .*/\1: <masked>/'

install -m 644 /usr/local/x-ui/x-ui.service.debian /etc/systemd/system/x-ui.service
systemctl daemon-reload
systemctl enable --now x-ui
for i in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$PANEL_PORT/$PANEL_PATH/" && break; sleep 1; done      # first start can be slow on one vCPU
systemctl is-enabled x-ui; systemctl is-active x-ui                      # enabled / active
ss -tlnpH | awk '{print $4, $6}' | sort
. /etc/x-ui/panel-credentials.env
curl -s -o /dev/null -w 'panel base path: %{http_code}\n' "http://127.0.0.1:$PANEL_PORT/$PANEL_PATH/"      # 200
curl -s -o /dev/null -w 'panel root     : %{http_code}\n' "http://127.0.0.1:$PANEL_PORT/"                  # 404
curl -s -o /dev/null -w 'sub unknown id : %{http_code}\n' "http://127.0.0.1:$SUB_PORT/$SUB_PATH/doesnotexist1234"   # 404
[ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PANEL_PORT/$PANEL_PATH/")" = 200 ] || { echo "FAIL: the panel does not answer on its base path"; exit 1; }
[ "$(systemctl is-active x-ui)" = active ] || { echo "FAIL: x-ui is not active"; exit 1; }

. /etc/x-ui/panel-credentials.env
DB=/etc/x-ui/x-ui.db
if [ "$(sqlite3 $DB "select count(*) from settings where key='subDomain'")" = 0 ]; then
  sqlite3 $DB "insert into settings(key,value) values('subDomain','$DOMAIN')"
else sqlite3 $DB "update settings set value='$DOMAIN' where key='subDomain'"; fi
if [ -e /root/20-decoy.conf.bak.step7 ]; then cp -a /root/20-decoy.conf.bak.step7 /etc/nginx/conf.d/20-decoy.conf; else cp -a /etc/nginx/conf.d/20-decoy.conf /root/20-decoy.conf.bak.step7; fi
python3 - "$SUB_PATH" "$SUB_PORT" "$DOMAIN" <<'PY'
import sys
sub_path, sub_port, domain = sys.argv[1:4]
p = '/etc/nginx/conf.d/20-decoy.conf'
s = open(p).read()
assert '# Subscription:' not in s, 'already patched'
block = f'''    # Subscription: one id per client, proxied to the panel's sub server on loopback.
    location ~ "^/{sub_path}/[A-Za-z0-9_-]{{8,64}}$" {{
        access_log off;
        proxy_pass http://127.0.0.1:{sub_port};
        proxy_http_version 1.1;
        proxy_set_header Host {domain};
        proxy_set_header Connection "";
        proxy_read_timeout 30s;
        proxy_intercept_errors on;
        error_page 400 403 404 405 500 502 503 504 =404 @decoy404;
    }}
    location @decoy404 {{ return 404; }}

'''
marker = '    location / { return 404; }'
assert marker in s
open(p, 'w').write(s.replace(marker, block + marker))
PY
nginx -t
systemctl restart x-ui
systemctl reload nginx
for i in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$SUB_PORT/" && break; sleep 1; done      # the sub server needs a moment after the restart

. /etc/x-ui/panel-credentials.env; DOMAIN=$DOMAIN; H="--resolve $DOMAIN:8443:127.0.0.1"
curl -sk $H -o /tmp/b1 -w "%{http_code} %{size_download}\n" "https://$DOMAIN:8443/$SUB_PATH/doesnotexist1234"   # 404 146
curl -sk $H -o /tmp/b2 -w "%{http_code} %{size_download}\n" "https://$DOMAIN:8443/nope"                      # 404 146
cmp /tmp/b1 /tmp/b2 && echo identical || { echo "FAIL: an unknown subscription id differs from the decoy 404"; exit 1; }                                                                   # identical
curl -sk $H -o /dev/null -w '%{http_code}\n' "https://$DOMAIN:8443/$SUB_PATH/abc"                # 404 (id too short)
curl -sk $H -o /dev/null -w '%{http_code}\n' "https://$DOMAIN:8443/sub/doesnotexist1234"         # 404 (upstream default path)
[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.example' "http://127.0.0.1:$SUB_PORT/$SUB_PATH/x1234567")" = 403 ] || { echo "FAIL: subDomain is not enforced"; exit 1; }   # 403 (subDomain enforced)
rm -f /tmp/b1 /tmp/b2
echo "20-xui OK"
