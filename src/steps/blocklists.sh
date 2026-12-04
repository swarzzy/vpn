#!/usr/bin/env bash
# Is the address on a blocklist, and do Russian vantage points reach it? Runs on the workstation (curl + awk), no login.
# Usage: bash blocklists.sh <IP> [TCP port to probe from Russia, default 22]
# Third-party data (antifilter.download mirrors Roskomnadzor's registry; check-host.net probes): indicative, not proof.
IP=${1:?IP}; PORT=${2:-22}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

echo "== 1. Roskomnadzor registry (antifilter.download): exact address and listed subnets"
AWKP='function n(s, a) { split(s, a, "."); return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4] }
BEGIN { t = n(T); split(T, q, "."); pfx = q[1] "." q[2] "." q[3] "." }
{ split($1, p, "/"); b = n(p[1]); m = (p[2] == "" ? 32 : p[2]); z = 2 ^ (32 - m); lo = int(b / z) * z
  if (t >= lo && t < lo + z) hit = hit " " $1
  if (index($1, pfx) == 1) nb++ }
END { print "match:" hit; print "same-/24 entries:" nb + 0 }'
for f in ip subnet; do
  code=$(curl -s -m 40 -o "$T/$f.lst" -w '%{http_code}' "https://antifilter.download/list/$f.lst")
  if [ "$code" != 200 ] || [ ! -s "$T/$f.lst" ]; then echo "$f.lst: NOT CHECKED (http $code)"; continue; fi
  r=$(awk -v T="$IP" "$AWKP" "$T/$f.lst"); m=$(printf '%s\n' "$r" | sed -n 's/^match://p'); nb=$(printf '%s\n' "$r" | sed -n 's/^same-\/24 entries://p')
  [ -z "${m# }" ] && v="not listed" || v="LISTED ($m)"
  echo "$f.lst ($(wc -l < "$T/$f.lst") lines): $v; other entries in the same /24: $nb"
done
echo "-> LISTED = no-go. Neighbours in the /24 are a warning (the range is being watched), not a verdict."

echo; echo "== 2. Mail/abuse DNS blocklists (DNS over HTTPS; 'unknown' = the list refused the resolver)"
rev=$(echo "$IP" | awk -F. '{print $4 "." $3 "." $2 "." $1}')
for z in zen.spamhaus.org bl.spamcop.net b.barracudacentral.org dnsbl.dronebl.org all.s5h.net; do
  r=$(curl -s -m 10 "https://dns.google/resolve?name=$rev.$z&type=A")
  a=$(printf '%s' "$r" | grep -oE '"data":"127\.[0-9.]+"' | head -1 | cut -d'"' -f4)
  case "$a" in
    "") s=$(printf '%s' "$r" | grep -oE '"Status":[0-9]+' | cut -d: -f2); [ "$s" = 3 ] && v="not listed" || v="unknown (DoH status ${s:-none})";;
    127.255.255.*) v="unknown (resolver refused)";;
    *) v="LISTED ($a)";;
  esac
  printf '%-24s %s\n' "$z" "$v"
done

echo; echo "== 3. Reachability from Russian vantage points (check-host.net), TCP $PORT and ping"
nodes=$(curl -s -m 20 -H 'Accept: application/json' https://check-host.net/nodes/hosts | grep -oE '"ru[0-9]+\.node\.check-host\.net"' | tr -d '"')
N=""; for x in $nodes; do N="$N&node=$x"; done
[ -n "$N" ] || { echo "check-host.net unavailable: NOT CHECKED"; exit 0; }
ch() { # ch <check-tcp|check-ping|check-http> <host>: raw JSON result
  local id r=""
  id=$(curl -s -m 20 -H 'Accept: application/json' "https://check-host.net/$1?host=$2$N" | grep -oE '"request_id":"[^"]+"' | cut -d'"' -f4)
  [ -n "$id" ] || { echo '{"check-host.node":null}'; return; }
  for i in 1 2 3 4 5 6 7 8; do
    sleep 4; r=$(curl -s -m 20 -H 'Accept: application/json' "https://check-host.net/check-result/$id")
    case "$r" in *null*|"") ;; *) break;; esac
  done
  [ -n "$r" ] || r='{"check-host.node":null}'
  printf '%s' "$r"
}
show() { # show <tcp|ping|http>: one line per node from the JSON on stdin
  sed -e 's/^[[:space:]]*{[[:space:]]*//' -e 's/[[:space:]]*}[[:space:]]*$//' -e 's/\(\]\|null\)[[:space:]]*,[[:space:]]*"ru/\1\n"ru/g' | while IFS= read -r l || [ -n "$l" ]; do
    n=${l#\"}; n=${n%%.node*}
    case $1 in
      tcp)  case $l in *null) v="NO RESULT";; *'"time"'*) v=OK;; *) v="FAIL $(printf '%s' "$l" | grep -oE '"error": *"[^"]*"' | head -1)";; esac;;
      ping) case $l in *null) v="NO RESULT";; *) v="$(printf '%s' "$l" | grep -o '"OK"' | wc -l)/4 replies";; esac;;
      http) case $l in *null) v="NO RESULT";; *'"OK","200"'*) v=OK;; *) v="FAIL $l";; esac;;
    esac
    echo "  $n: $v"
  done
}
echo "TCP $PORT:"; ch check-tcp "$IP:$PORT" | show tcp
echo "ping:";      ch check-ping "$IP" | show ping
[ -n "${HTTPS_URL:-}" ] && { echo "HTTPS $HTTPS_URL:"; ch check-http "$HTTPS_URL" | show http; }
echo "-> TCP FAIL from most Russian nodes on a fresh VPS (port 22 open) = the range is cut off from Russia: no-go."
