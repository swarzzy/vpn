#!/usr/bin/env bash
# As root. Usage: bash 10-web.sh <DOMAIN> <DECOY_TGZ>
# nginx (port 80: ACME + redirect), Let's Encrypt certificate (HTTP-01, no contact email), the decoy site on 127.0.0.1:8443:
# Ente Photos' sign-in screen (static port, AGPL) with a mock of its SRP login API that never receives a password and
# answers every attempt with 401 "incorrect password" after about a second. The mock is not logged.
# The domain must already resolve to this server (A record, no AAAA).
set -euo pipefail
DOMAIN=${1:?DOMAIN}; DECOY=${2:?DECOY_TGZ}
[ -s "$DECOY" ] || { echo "ABORT: $DECOY missing"; exit 1; }
PUB=$(curl -4 -s -m 10 https://api.ipify.org)
A=$(curl -s -m 10 "https://dns.google/resolve?name=$DOMAIN&type=A" | grep -oE '"data":"[0-9.]+"' | cut -d'"' -f4 | tr '\n' ' ' || true)
AAAA=$(curl -s -m 10 "https://dns.google/resolve?name=$DOMAIN&type=AAAA" | grep -oE '"data":"[0-9a-fA-F:.]*:[0-9a-fA-F:.]*"' | wc -l || true)
[ "${A% }" = "$PUB" ] || { echo "ABORT: $DOMAIN resolves to '${A% }', this server is $PUB"; exit 1; }
[ "$AAAA" = 0 ] || { echo "ABORT: $DOMAIN has an AAAA record: remove it (HTTP-01 would be validated over IPv6)"; exit 1; }
echo "DNS OK: $DOMAIN -> $PUB, no AAAA"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq < /dev/null
apt-get install -y -qq nginx certbot curl sqlite3 < /dev/null
mkdir -p /var/www/acme
cat > /etc/nginx/conf.d/10-http.conf <<EOT
# Managed by the vpn runbook. Port 80: ACME challenges and a redirect to https, nothing else.
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    location ^~ /.well-known/acme-challenge/ { root /var/www/acme; default_type text/plain; }
    location / { return 301 https://$DOMAIN\$request_uri; }
}
EOT
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl reload nginx
ufw allow 80/tcp

install -d /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/nginx-reload.sh <<'EOT'
#!/bin/sh
# Managed by the vpn runbook.
systemctl reload nginx
EOT
chmod 755 /etc/letsencrypt/renewal-hooks/deploy/nginx-reload.sh
# staging first, so a mistake does not cost a rate-limited real order
certbot certonly --dry-run --webroot -w /var/www/acme -d "$DOMAIN" --register-unsafely-without-email --agree-tos --non-interactive
certbot certonly --webroot -w /var/www/acme -d "$DOMAIN" --register-unsafely-without-email --agree-tos --non-interactive
certbot certificates
certbot renew --dry-run --no-random-sleep-on-renew
systemctl list-timers certbot.timer --no-pager

rm -rf /var/www/decoy.new; install -d -m 755 /var/www/decoy.new
tar -xzf "$DECOY" -C /var/www/decoy.new --no-same-owner --no-same-permissions
chmod -R u=rwX,go=rX /var/www/decoy.new
rm -rf /var/www/decoy; mv /var/www/decoy.new /var/www/decoy
[ -s /var/www/decoy/index.html ] || { echo "FAIL: decoy index.html missing"; exit 1; }
# per-server constants for the mock API, so two servers never answer byte-identically
uuid=$(cat /proc/sys/kernel/random/uuid); sid=$(cat /proc/sys/kernel/random/uuid)
salt=$(openssl rand -base64 16); kek=$(openssl rand -base64 16); srpb=$(openssl rand -base64 384 | tr -d '\n')
pad=$(printf '%*s' 420 '')
cat > /etc/nginx/conf.d/20-decoy.conf <<EOT
# Managed by the vpn runbook. Decoy site on loopback; Reality's "target" points here.
# Ente Photos sign-in page (static) and a mock of its login API. The mock never logs: no access log, and the client sends
# no password (random SRP proof values only).
server {
    listen 127.0.0.1:8443 ssl default_server;
    http2 on;
    server_name $DOMAIN;

    ssl_certificate     /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:decoy:2m;
    ssl_session_timeout 1h;
    ssl_session_tickets off;

    root /var/www/decoy;
    server_tokens off;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    location = / { try_files /index.html =404; }
    location ~ ^/(login|signup|credentials|verify|recover)\$ { try_files /index.html =404; }
    location ^~ /images/ { expires 7d; try_files \$uri =404; }
    location ^~ /fonts/ { expires 30d; try_files \$uri =404; }
    location = /LICENSE.txt { default_type text/plain; try_files \$uri =404; }

    location = /api/ping { access_log off; default_type application/json; return 200 '{"message":"pong","id":"$sid"}'; }
    location = /api/users/srp/attributes {
        access_log off; default_type application/json;
        return 200 '{"attributes":{"srpUserID":"$uuid","srpSalt":"$salt","memLimit":1073741824,"opsLimit":4,"kekSalt":"$kek","isEmailMFAEnabled":false}}';
    }
    location = /api/users/srp/create-session {
        access_log off; default_type application/json;
        return 200 '{"sessionID":"$sid","srpB":"$srpb"}';
    }
    location = /api/users/srp/verify-session {
        # about one second, like a real key derivation: the padded body is sent at 400 bytes/s
        access_log off; default_type application/json; limit_rate 400;
        return 401 '{"code":"UNAUTHORIZED","message":"incorrect password"}$pad';
    }
    location / { return 404; }
}
EOT
nginx -t
systemctl reload nginx

H="--resolve $DOMAIN:8443:127.0.0.1"
[ "$(curl -sk $H -o /dev/null -w '%{http_code} h%{http_version}' https://$DOMAIN:8443/)" = "200 h2" ] || { echo "FAIL: decoy page is not 200/h2"; exit 1; }
grep -q 'Ente' /var/www/decoy/index.html && grep -q 'Affero' /var/www/decoy/LICENSE.txt || { echo "FAIL: decoy page or its license missing"; exit 1; }
[ "$(curl -sk $H -o /dev/null -w '%{http_code}' "https://$DOMAIN:8443/api/users/srp/attributes?email=a%40b.c")" = 200 ] || { echo "FAIL: mock attributes is not 200"; exit 1; }
t=$(curl -sk $H -X POST -d '{}' -o /dev/null -w '%{http_code} %{time_total}' https://$DOMAIN:8443/api/users/srp/verify-session)
echo "mock login: $t"
[ "${t% *}" = 401 ] && awk -v s="${t#* }" 'BEGIN { exit !(s >= 0.5 && s < 5) }' || { echo "FAIL: mock login is not a delayed 401"; exit 1; }
[ "$(curl -sk $H -o /dev/null -w '%{http_code}' https://$DOMAIN:8443/nope)" = 404 ] || { echo "FAIL: unknown path is not 404"; exit 1; }
[ "$(curl -s -o /dev/null -w '%{http_code}' "http://$DOMAIN/x")" = 301 ] || { echo "FAIL: port 80 does not redirect"; exit 1; }
echo | openssl s_client -connect 127.0.0.1:8443 -servername "$DOMAIN" 2>/dev/null | grep -E 'subject=|issuer=|Verification'
echo "10-web OK"
