#!/usr/bin/env bash
# Read-only audit of the finished server (host, VPN stack, AmneziaWG). Changes nothing.
#   sudo bash 90-verify.sh <SSH_PORT> <SERVER_IP> [final]      ("final" = also require the handover to be complete)
# Prints PASS/FAIL per check; exit status is non-zero if any check failed. Prints no secret.
set -u
SSH_PORT="${1:?usage: $0 <SSH_PORT> <SERVER_IP> [final]}"; SERVER_IP="${2:?SERVER_IP}"; FINAL="${3:-}"
EXTRA="80 443"
AWG_PORT=443; [ -r /etc/awg/awg.env ] && AWG_PORT=$(awk -F= '$1 == "AWG_PORT" {print $2}' /etc/awg/awg.env)
fail=0
ok()   { printf 'PASS  %s\n' "$1"; }
bad()  { printf 'FAIL  %s\n' "$1"; fail=1; }
info() { printf 'INFO  %s\n' "$1"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }

echo "== sshd (effective config)"
cfg="$(sshd -T 2>/dev/null)"
val() { printf '%s\n' "$cfg" | awk -v k="$1" '$1==k {sub(/^[^ ]+ /,""); print}'; }
expect() { local got; got="$(val "$1")"; if [ "$got" = "$2" ]; then ok "sshd $1 = $2"; else bad "sshd $1 = '$got' (expected '$2')"; fi; }
expect port "$SSH_PORT"
expect permitrootlogin no
expect passwordauthentication no
expect kbdinteractiveauthentication no
expect pubkeyauthentication yes
expect maxauthtries 3
expect logingracetime 20
expect x11forwarding no
[ -n "$(val allowusers)" ] && ok "sshd allowusers = $(val allowusers)" || bad "sshd allowusers not set"

echo "== network exposure"
listen="$(ss -tlnH | awk '$4 !~ /^(127\.|\[::1\])/ {n=split($4,a,":"); print a[n]}' | sort -un)"
unexpected=""
for p in $listen; do case " $SSH_PORT $EXTRA " in *" $p "*) ;; *) unexpected="$unexpected $p";; esac; done
[ -z "$unexpected" ] && ok "only expected TCP ports listen on non-loopback addresses ($(echo $listen))" || bad "unexpected listening TCP ports:$unexpected"
udp="$(ss -ulnpH | awk '$4 !~ /^(127\.|\[::1\])/ && $0 !~ /xray/ {n=split($4,a,":"); if (a[n] != 68 && a[n] != 546) print a[n]}' | sort -un | tr '\n' ' ')"
[ "${udp% }" = "$AWG_PORT" ] && ok "the only UDP listener is $AWG_PORT (the tunnel; xray's unconnected outbound sockets and the DHCP client are ignored)" || bad "UDP listeners: '${udp% }' (expected $AWG_PORT)"

echo "== ufw"
u="$(ufw status verbose 2>&1)"
printf '%s\n' "$u" | grep -q '^Status: active' && ok "ufw active" || bad "ufw not active"
printf '%s\n' "$u" | grep -q 'deny (incoming)' && ok "ufw default deny incoming" || bad "ufw default is not deny incoming"
printf '%s\n' "$u" | grep -Eq "^$SSH_PORT/tcp +ALLOW IN" && ok "ufw allows $SSH_PORT/tcp" || bad "ufw rule for $SSH_PORT/tcp missing"
for p in $EXTRA; do printf '%s\n' "$u" | grep -Eq "^$p/tcp +ALLOW IN" && ok "ufw allows $p/tcp" || bad "ufw rule for $p/tcp missing"; done
printf '%s\n' "$u" | grep -Eq '^22/tcp' && bad "ufw still has a rule for 22/tcp" || ok "no ufw rule for 22/tcp"
printf '%s\n' "$u" | grep -Eq "^$SERVER_IP $AWG_PORT/udp +ALLOW IN" && ok "ufw allows $AWG_PORT/udp to $SERVER_IP (IPv4 only)" || bad "ufw rule for $AWG_PORT/udp missing"
printf '%s\n' "$u" | grep -Eq 'ALLOW FWD +10\.89\.37\.0/24 on awg0' && ok "ufw forwards the tunnel subnet" || bad "ufw route rule for the tunnel missing"
printf '%s\n' "$u" | grep -E 'ALLOW FWD' | grep -q '(v6)' && bad "ufw has an IPv6 forward rule" || ok "no IPv6 forward rule"
n=$(ufw status | grep -c ALLOW)
[ "$n" = 8 ] && ok "ufw has exactly the 8 expected allow lines" || bad "ufw allow lines: $n (expected 8: ssh, 80, 443/tcp each v4+v6, 443/udp, one FWD)"

echo "== fail2ban"
check "fail2ban active" systemctl is-active --quiet fail2ban
check "fail2ban enabled at boot" systemctl is-enabled --quiet fail2ban
check "fail2ban sshd jail running" fail2ban-client status sshd
grep -Eqs "^port[[:space:]]*=[[:space:]]*$SSH_PORT\$" /etc/fail2ban/jail.d/sshd-hardening.local && ok "fail2ban sshd jail port = $SSH_PORT" || bad "fail2ban sshd jail port is not $SSH_PORT"

echo "== automatic updates and scheduled reboot"
ad="$(apt-config dump)"
printf '%s\n' "$ad" | grep -q 'APT::Periodic::Update-Package-Lists "1"' && ok "periodic package-list update on" || bad "periodic package-list update off"
printf '%s\n' "$ad" | grep -q 'APT::Periodic::Unattended-Upgrade "1"'  && ok "unattended-upgrade on" || bad "unattended-upgrade off"
printf '%s\n' "$ad" | grep -q 'Unattended-Upgrade::Automatic-Reboot "false"' && ok "unattended-upgrades does not reboot itself" || bad "Automatic-Reboot is not false"
check "apt-daily.timer enabled" systemctl is-enabled --quiet apt-daily.timer
check "apt-daily-upgrade.timer enabled" systemctl is-enabled --quiet apt-daily-upgrade.timer
check "reboot-if-required.timer enabled" systemctl is-enabled --quiet reboot-if-required.timer
check "reboot-if-required.timer active" systemctl is-active --quiet reboot-if-required.timer
systemctl cat reboot-if-required.timer 2>/dev/null | grep -q '^OnCalendar=.*03:00:00 Europe/Moscow' && ok "timer fires at 03:00 Europe/Moscow" || bad "timer is not 03:00 Europe/Moscow"
systemctl cat reboot-if-required.service 2>/dev/null | grep -q '^ConditionPathExists=/run/reboot-required' && ok "reboot only if /run/reboot-required exists" || bad "reboot condition missing"
[ -e /etc/ssh/sshd_config.d/10-limits.conf ] && ok "extra sshd limits file present" || bad "10-limits.conf missing"
for t in ssh-harden-revert sshd-limits-revert; do systemctl is-active --quiet $t.timer && bad "dead-man's switch $t is still armed" || ok "no pending $t"; done

echo "== VPN stack (nginx, certificate, 3x-ui, Xray)"
if [ ! -r /etc/x-ui/panel-credentials.env ]; then bad "/etc/x-ui/panel-credentials.env missing: 3x-ui not installed"; else
PANEL_PORT=""; SUB_PORT=""
eval "$(grep -E '^(PANEL_PORT|SUB_PORT)=' /etc/x-ui/panel-credentials.env)"
DOMAIN="$(awk '/^[[:space:]]*server_name/ && $2 != "_;" {gsub(/;/,"",$2); print $2; exit}' /etc/nginx/conf.d/20-decoy.conf 2>/dev/null)"
check "nginx enabled at boot" systemctl is-enabled --quiet nginx
check "nginx active" systemctl is-active --quiet nginx
check "nginx config valid" nginx -t
check "x-ui enabled at boot" systemctl is-enabled --quiet x-ui
check "x-ui active" systemctl is-active --quiet x-ui
check "Xray listens on 443" sh -c "ss -tlnH | awk '{print \$4}' | grep -Eq '(^|:)443\$'"
for p in 8443 "$PANEL_PORT" "$SUB_PORT"; do
  addrs="$(ss -tlnH | awk -v p=":$p" 'index($4,p) && substr($4,length($4)-length(p)+1)==p {print $4}' | tr '\n' ' ')"
  if [ -z "$addrs" ]; then bad "port $p is not listening"; continue; fi
  beyond=""
  for a in $addrs; do case "$a" in 127.0.0.1:*|\[::1\]:*) ;; *) beyond="$beyond $a";; esac; done
  [ -z "$beyond" ] && ok "port $p listens on loopback only" || bad "port $p listens beyond loopback:$beyond"
done
check "certbot.timer enabled" systemctl is-enabled --quiet certbot.timer
check "certbot.timer active" systemctl is-active --quiet certbot.timer
cert="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
if [ -n "$DOMAIN" ] && [ -r "$cert" ]; then
  check "certificate for $DOMAIN valid for at least 30 more days" openssl x509 -checkend $((30*86400)) -noout -in "$cert"
  info "certificate expires: $(openssl x509 -enddate -noout -in "$cert" | cut -d= -f2)"
else bad "certificate for '$DOMAIN' not found"; fi
test "$(stat -c '%a:%U' /etc/x-ui/panel-credentials.env)" = "600:root" && ok "panel-credentials.env is 600 root" || bad "panel-credentials.env permissions"
test "$(stat -c '%a:%U' /etc/x-ui/x-ui.db)" = "600:root" && ok "x-ui.db is 600 root" || bad "x-ui.db permissions"
test "$(find /usr/local/x-ui ! -user root 2>/dev/null | wc -l)" = 0 && ok "/usr/local/x-ui is entirely owned by root" || bad "/usr/local/x-ui has files not owned by root"
H="--resolve $DOMAIN:443:127.0.0.1"
test "$(curl -sk $H -o /dev/null -w '%{http_code}' "https://$DOMAIN/")" = 200 && ok "https://$DOMAIN/ (via 443) serves the decoy page" || bad "decoy page via 443 is not 200"
test "$(curl -sk $H -X POST -d '{}' -o /dev/null -w '%{http_code}' "https://$DOMAIN/api/users/srp/verify-session")" = 401 && ok "decoy login answers 401 (incorrect password)" || bad "decoy login is not 401"
test "$(curl -sk $H -o /dev/null -w '%{http_code}' "https://$DOMAIN/nope")" = 404 && ok "unknown path is a 404" || bad "unknown path is not a 404"
. /etc/x-ui/panel-credentials.env
a="$(curl -sk $H "https://$DOMAIN/$SUB_PATH/doesnotexist1234" | md5sum)"; b="$(curl -sk $H "https://$DOMAIN/nope" | md5sum)"
[ "$a" = "$b" ] && ok "unknown subscription id looks exactly like any other 404" || bad "unknown subscription id differs from the decoy 404"
test "$(curl -sk $H -o /dev/null -w '%{http_code}' "https://$DOMAIN/$SUB_PATH/$SUB_ID")" = 200 && ok "the subscription URL answers 200" || bad "the subscription URL is not 200"
test "$(curl -sk $H -o /dev/null -w '%{http_code}' "https://$DOMAIN/sub/$SUB_ID")" = 404 && ok "upstream default subscription path /sub/ is a 404" || bad "/sub/ is reachable"
ru="$(python3 - <<'PY' 2>/dev/null
import json
r = json.load(open("/usr/local/x-ui/bin/config.json"))["routing"]
def b(k, v): return any(x.get("outboundTag") == "blocked" and v in x.get(k, []) for x in r["rules"])
n = sum([b("domain", "geosite:tld-ru"), b("domain", "geosite:category-ru"), b("ip", "geoip:ru")])
print("full" if n == 3 and r.get("domainStrategy") == "IPIfNonMatch" else "none" if n == 0 else "partial")
PY
)"
[ "$ru" = full ] && ok "Xray blocks Russian destinations (tld-ru, category-ru, geoip:ru, IPIfNonMatch)" || bad "Xray Russian-destination block is $ru"
fp="$(curl -sk $H "https://$DOMAIN/$SUB_PATH/$SUB_ID" | python3 -c '
import base64, re, sys, urllib.parse
try:
    t = base64.b64decode(sys.stdin.read()).decode().split()[0]
    print(dict(urllib.parse.parse_qsl(re.match(r"vless://[^?]*\?(.*?)(#.*)?$", t).group(1))).get("fp", "none"))
except Exception:
    print("?")' 2>/dev/null)"
[ "$fp" = firefox ] && ok "share-link fingerprint is firefox" || bad "share-link fingerprint is '$fp' (expected firefox)"
unset PANEL_USER PANEL_PASS PANEL_PATH SUB_PATH SUB_ID
[ "$(sqlite3 /etc/x-ui/x-ui.db 'select count(*) from api_tokens' 2>/dev/null)" = 0 ] && ok "no API tokens left in the panel" || bad "API tokens exist in the panel"
fi

echo "== host tuning and backups"
test "$(cat /proc/sys/net/ipv4/tcp_congestion_control)" = bbr && ok "TCP congestion control is bbr" || bad "TCP congestion control is not bbr"
test "$(cat /proc/sys/net/core/default_qdisc)" = fq && ok "default qdisc is fq" || bad "default qdisc is not fq"
swapon --show=NAME --noheadings | grep -qx /swapfile && ok "swapfile active" || bad "swapfile not active"
test "$(cat /proc/sys/vm/swappiness)" = 10 && ok "vm.swappiness = 10" || bad "vm.swappiness is not 10"
check "x-ui-backup.timer enabled" systemctl is-enabled --quiet x-ui-backup.timer
check "x-ui-backup.timer active" systemctl is-active --quiet x-ui-backup.timer
newest="$(ls -1t /var/backups/x-ui/x-ui-*.db 2>/dev/null | head -1)"
if [ -n "$newest" ] && [ -n "$(find "$newest" -mmin -$((60*36)) 2>/dev/null)" ]; then ok "newest database backup is under 36 h old"; else bad "no database backup newer than 36 h"; fi
[ -n "$newest" ] && [ "$(sqlite3 "$newest" 'pragma integrity_check' 2>/dev/null)" = ok ] && ok "newest backup passes integrity_check" || bad "newest backup missing or corrupt"
tg() { sqlite3 /etc/x-ui/x-ui.db "select value from settings where key='$1'" 2>/dev/null; }
if [ "$(tg tgBotEnable)" = true ]; then
  [ -n "$(tg tgBotToken)" ] && [ -n "$(tg tgBotChatId)" ] && ok "Telegram bot enabled with token and admin chat id set" || bad "Telegram bot enabled but token or chat id missing"
  [ "$(tg tgBotBackup)" = true ] && bad "Telegram bot sends database backups (they contain the Reality key and client UUIDs)" || ok "Telegram bot does not send database backups"
else info "Telegram bot disabled"; fi

echo "== AmneziaWG 3.1"
if [ ! -r /etc/awg/awg.env ]; then bad "/etc/awg/awg.env missing: AmneziaWG not installed"; else
. /etc/awg/awg.env
UNIT="awg-quick@$AWG_IF"
check "$UNIT enabled at boot" systemctl is-enabled --quiet "$UNIT"
check "$UNIT active" systemctl is-active --quiet "$UNIT"
[ "$(awg show "$AWG_IF" listen-port 2>/dev/null)" = "$AWG_PORT" ] && ok "the tunnel listens on UDP/$AWG_PORT" || bad "tunnel listen port is not $AWG_PORT"
[ "$(awg show "$AWG_IF" peers 2>/dev/null | wc -l)" = 1 ] && ok "exactly one peer (the shared client)" || bad "peer count is not 1 (a self-test peer left behind?)"
modinfo -F version amneziawg 2>/dev/null | grep -q '^3\.1\.' && ok "kernel module is AmneziaWG 3.1 ($(modinfo -F version amneziawg))" || bad "kernel module is not 3.1"
awg --version 2>&1 | grep -q 'v3\.1\.' && ok "tools are AmneziaWG 3.1" || bad "tools are not 3.1"
modinfo -k "$(uname -r)" amneziawg >/dev/null 2>&1 && ok "module exists for the running kernel $(uname -r)" || bad "no module for the running kernel (DKMS)"
dkms status 2>/dev/null | grep -q 'amneziawg.*installed' && ok "DKMS: amneziawg installed" || bad "DKMS status is not installed"
check "awg-block.service enabled" systemctl is-enabled --quiet awg-block.service
check "awg-block.service active" systemctl is-active --quiet awg-block.service
check "awg-block-refresh.timer enabled" systemctl is-enabled --quiet awg-block-refresh.timer
systemctl show "$UNIT" -p Requires -p After 2>/dev/null | grep -q 'awg-block.service' && ok "tunnel requires awg-block.service (fails closed)" || bad "fail-closed drop-in missing"
[ "$(systemctl is-enabled nftables 2>&1)" != enabled ] && ok "nftables.service stays disabled (own table; the stock file would flush ufw)" || bad "nftables.service is enabled"
nft list table inet awg >/dev/null 2>&1 && ok "table inet awg is loaded" || bad "table inet awg is not loaded"
nr=$(grep -oE 'geoip.dat: [0-9]+ ranges' /etc/awg/awg-table.nft 2>/dev/null | head -1 | awk '{print $2}')
[ "${nr:-0}" -ge 5000 ] && ok "ru4 holds $nr ranges" || bad "ru4 range count '${nr:-none}' (expected 5000 or more)"
in_set() { nft get element inet awg "$1" "{ $2 }" >/dev/null 2>&1; }
ruip=$(getent ahostsv4 ya.ru | awk 'NR==1 {print $1}'); ruip=${ruip:-5.255.255.242}
in_set ru4 "$ruip" && ok "$ruip (ya.ru) is in ru4" || bad "$ruip is not in ru4"
for ip in 1.1.1.1 8.8.8.8 149.154.167.99 91.108.56.1 140.82.121.4 "$SERVER_IP"; do in_set ru4 "$ip" && bad "$ip is in ru4 (should not be)" || ok "$ip is not in ru4"; done
for ip in 169.254.169.254 10.0.0.1 192.168.1.1 100.64.1.1 127.0.0.1; do in_set private4 "$ip" && ok "$ip is in private4" || bad "$ip is not in private4"; done
chain=$(nft list chain inet awg forward 2>&1)
echo "$chain" | grep -qE 'hook forward priority (filter - 10|-10);' && ok "forward chain at priority -10 (before ufw's 0)" || bad "forward chain priority"
[ "$(echo "$chain" | grep -c 'reject with')" = 4 ] && ok "four reject rules (tcp reset and icmpx, for private4 and ru4)" || bad "reject rule count"
echo "$chain" | grep -Eq 'meta nfproto ipv6 counter packets [0-9]+ bytes [0-9]+ drop' && ok "IPv6 from the tunnel is dropped" || bad "IPv6 drop rule missing"
nft list chain inet awg postrouting 2>&1 | grep -q masquerade && ok "masquerade rule present" || bad "masquerade rule missing"
nft list chain inet awg prerouting >/dev/null 2>&1 && bad "a prerouting chain exists (no redirect expected)" || ok "no redirect chain"
[ "$(sysctl -n net.ipv4.ip_forward)" = 1 ] && ok "net.ipv4.ip_forward = 1" || bad "ip_forward is not 1"
[ "$(sysctl -n net.ipv6.conf.all.forwarding)" = 0 ] && ok "IPv6 forwarding stays 0" || bad "IPv6 forwarding is on"
test "$(stat -c '%a:%U' /etc/amnezia/amneziawg/$AWG_IF.conf)" = "600:root" && ok "server tunnel config is 600 root" || bad "server tunnel config permissions"
[ -z "$(find /etc/amnezia -type f -perm /077 2>/dev/null)" ] && ok "nothing under /etc/amnezia is group- or world-accessible" || bad "loose permissions under /etc/amnezia"
age=$(( ( $(date +%s) - $(stat -c %Y /usr/local/x-ui/bin/geoip.dat) ) / 86400 ))
info "geoip.dat is $age days old (refresh through the panel when over 120; the block reloads itself daily if it changed)"
if [ -e /root/awg-client.conf ]; then
  [ "$FINAL" = final ] && bad "/root/awg-client.conf (client private key) is still on the server: fetch it, then shred it" || info "/root/awg-client.conf still on the server (fetch and shred it before 'final')"
else ok "no client config left on the server"; fi
fi

echo "== info"
info "pending package upgrades: $(apt-get -s dist-upgrade < /dev/null 2>/dev/null | awk '/^[0-9]+ upgraded/ {print $1}')"
info "reboot pending: $([ -e /run/reboot-required ] && echo yes || echo no)"
info "uptime: $(uptime -p); load: $(cut -d' ' -f1-3 /proc/loadavg)"
echo
[ "$fail" -eq 0 ] && echo "RESULT: ALL CHECKS PASSED" || echo "RESULT: SOME CHECKS FAILED"
exit "$fail"
