#!/usr/bin/env bash
# What the outside world sees of the finished server. Runs ON the server, but every port probe comes from check-host.net
# nodes outside it (a probe from the server itself would only test the loopback path). Usage: bash 92-ext-check.sh <SERVER_IP> <DOMAIN> <SSH_PORT>
# Third-party probes: indicative. "NO RESULT" means check-host.net did not answer, not that the port is closed.
SERVER_IP=${1:?SERVER_IP}; DOMAIN=${2:?DOMAIN}; SSH_PORT=${3:?SSH_PORT}
fail=0
ok()  { echo "PASS  $*"; }
bad() { echo "FAIL  $*"; fail=1; }
info() { echo "INFO  $*"; }

# ext_tcp <port>: "<connected> <answered>" over up to 4 check-host.net nodes (any country)
ext_tcp() {
  local id r="" i t
  for t in 1 2 3; do   # check-host.net rate-limits bursts: retry after a pause
    id=$(curl -s -m 20 -H 'Accept: application/json' "https://check-host.net/check-tcp?host=$SERVER_IP:$1&max_nodes=4" | grep -oE '"request_id":"[^"]+"' | cut -d'"' -f4)
    [ -n "$id" ] && break; sleep 10
  done
  [ -n "$id" ] || { echo "0 0"; return; }
  for i in 1 2 3 4 5 6 7 8; do
    sleep 4; r=$(curl -s -m 20 -H 'Accept: application/json' "https://check-host.net/check-result/$id")
    case "$r" in *null*|"") ;; *) break;; esac
  done
  printf '%s' "$r" | python3 -c '
import json, sys
try: d = json.load(sys.stdin)
except Exception: print("0 0"); sys.exit()
v = [x for x in d.values() if x]
print(sum(1 for x in v if isinstance(x, list) and x and isinstance(x[0], dict) and "time" in x[0]), len(v))'
}

echo "== ports, probed from check-host.net nodes"
for p in "$SSH_PORT" 443 80; do
  read -r c n < <(ext_tcp "$p")
  if [ "$n" = 0 ]; then info "TCP $p: NO RESULT from check-host.net"
  elif [ "$c" -gt 0 ]; then ok "TCP $p reachable from outside ($c/$n nodes)"
  else bad "TCP $p not reachable from outside (0/$n nodes): a provider firewall?"; fi
done
for p in 22 8443; do
  read -r c n < <(ext_tcp "$p")
  if [ "$n" = 0 ]; then info "TCP $p: NO RESULT from check-host.net"
  elif [ "$c" = 0 ]; then ok "TCP $p closed from outside (0/$n nodes)"
  else bad "TCP $p is open from outside ($c/$n nodes)"; fi
done

echo "== web (decoy), as any visitor sees it"
r=$(curl -s -m 15 -o /dev/null -w '%{http_code} %{redirect_url}' "http://$DOMAIN/x")
[ "$r" = "301 https://$DOMAIN/x" ] && ok "http redirects to https with the same path" || bad "http answer: $r"
r=$(curl -s -m 15 -o /dev/null -w '%{http_code} verify=%{ssl_verify_result}' "https://$DOMAIN/")
[ "$r" = "200 verify=0" ] && ok "https answers 200 with a certificate that verifies for $DOMAIN" || bad "https answer: $r"
r=$(curl -s -m 15 -X POST -d '{}' -o /dev/null -w '%{http_code}' "https://$DOMAIN/api/users/srp/verify-session")
[ "$r" = 401 ] && ok "decoy login answers 401 (incorrect password)" || bad "login answer: $r"
r=$(curl -s -m 15 -o /dev/null -w '%{http_code}' "https://$DOMAIN/nope")
[ "$r" = 404 ] && ok "unknown path is a 404" || bad "unknown path answered $r"
echo "certificate: $(echo | openssl s_client -connect "$SERVER_IP:443" -servername "$DOMAIN" 2>/dev/null | openssl x509 -noout -issuer -enddate 2>/dev/null | tr '\n' ' ')"
echo; [ "$fail" = 0 ] && echo "RESULT: external checks passed" || echo "RESULT: external checks FAILED"
exit "$fail"
