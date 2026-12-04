#!/usr/bin/env bash
# Is this server's address welcome at popular services? Sends one GET per target FROM THE SERVER (IPv4, browser
# headers, redirects followed) and sorts each answer into OK / CHALL / BLOCK / FAIL / ODD. Read-only, needs no root.
#
#   bash reach.sh <SERVER_IP>     # exit 0: nothing to look at; 1: BLOCK, FAIL or ODD seen
#
# OK     answered with 2xx, 3xx, 401, 404 or 405 (401/404/405: the service is there, the endpoint wants a login)
# CHALL  a Cloudflare "Just a moment" challenge: it wants a browser and does not refuse the address by itself
# BLOCK  403, 429, 451 or 999; a captcha or "sorry" page; YouTube's bot check
# FAIL   no HTTP answer at all (DNS failure, timeout, reset): the address or the name is cut off
# ODD    any other 4xx or a 5xx: the service is unhappy; try again later
# CHALL and BLOCK are leads, not verdicts: some sites turn plain-curl clients away from clean addresses. Compare with
# a control (the same request from another address, or a real browser through the VPN) before blaming the address.

shopt -s nocasematch   # the [[ =~ ]] tests below ignore case
UA='Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0'
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# class;name;url;extra regex (case-insensitive, searched in the body; a match means BLOCK)
TARGETS='
social;YouTube (watch page);https://www.youtube.com/watch?v=dQw4w9WgXcQ;"playabilityStatus":\{"status":"(LOGIN_REQUIRED|UNPLAYABLE)"
social;Google Search;https://www.google.com/search?q=weather&hl=en;
social;Instagram;https://www.instagram.com/;
social;Facebook;https://www.facebook.com/;
social;X (Twitter);https://x.com/;
social;TikTok;https://www.tiktok.com/;
social;Telegram (t.me);https://t.me/telegram;
social;WhatsApp Web;https://web.whatsapp.com/;
social;Reddit;https://www.reddit.com/;
social;LinkedIn;https://www.linkedin.com/;
social;Pinterest;https://www.pinterest.com/;
social;Discord;https://discord.com/;
social;Twitch;https://www.twitch.tv/;
social;Netflix;https://www.netflix.com/;
social;Spotify (web player);https://open.spotify.com/;
social;Wikipedia;https://en.wikipedia.org/wiki/Main_Page;
social;Snapchat;https://www.snapchat.com/;
social;Threads;https://www.threads.com/;
social;Bluesky;https://bsky.app/;
social;ChatGPT;https://chatgpt.com/;
dev;GitHub;https://github.com/;
dev;GitHub API;https://api.github.com/;
dev;GitHub raw;https://raw.githubusercontent.com/torvalds/linux/master/README;
dev;GitLab;https://gitlab.com/;
dev;Bitbucket;https://bitbucket.org/;
dev;npm registry;https://registry.npmjs.org/left-pad;
dev;PyPI;https://pypi.org/simple/pip/;
dev;Docker Hub registry;https://registry-1.docker.io/v2/;
dev;GitHub container registry;https://ghcr.io/v2/;
dev;crates.io index;https://index.crates.io/config.json;
dev;Go module proxy;https://proxy.golang.org/github.com/gin-gonic/gin/@v/list;
dev;Maven Central;https://repo.maven.apache.org/maven2/junit/junit/maven-metadata.xml;
dev;Stack Overflow;https://stackoverflow.com/;
dev;Hugging Face;https://huggingface.co/;
dev;Cloudflare;https://www.cloudflare.com/;
dev;AWS;https://aws.amazon.com/;
dev;Microsoft Learn;https://learn.microsoft.com/;
dev;ACME (letsencrypt.org);https://acme-v02.api.letsencrypt.org/directory;
dev;OpenAI API;https://api.openai.com/v1/models;
dev;Anthropic API;https://api.anthropic.com/;
'

BAD_TITLE='attention required|access denied|forbidden|blocked|captcha|robot|unusual traffic|verify you|security check|are you human'

ip=$(curl -4 -s --max-time 8 https://api.ipify.org)
echo "egress address seen from outside: ${ip:-unknown}"
if [ -n "$1" ] && [ "$ip" != "$1" ]; then
  echo "WARNING: expected $1; this test describes another address"
fi
echo

n_ok=0; n_chall=0; n_block=0; n_fail=0; n_odd=0
while IFS=';' read -r class name url extra; do
  [ -n "$url" ] || continue
  out=$(curl -4 -sS -L --max-redirs 5 --connect-timeout 8 --max-time 20 --compressed -A "$UA" \
    -H 'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' \
    -H 'Accept-Language: en-US,en;q=0.5' -H 'Upgrade-Insecure-Requests: 1' \
    -H 'Sec-Fetch-Dest: document' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Site: none' \
    -D "$TMP/h" -o "$TMP/b" -w '%{http_code} %{time_total} %{url_effective}' "$url" 2>"$TMP/e")
  rc=$?
  read -r code secs eff <<<"$out"
  title=$(grep -aioP '<title[^>]*>\K[^<]{0,70}' "$TMP/b" 2>/dev/null | head -1 | tr -d '\r\n')
  # what the page says, for the report: the title, else the first visible words
  note=${title:-$(perl -0pe 's/<(style|script|svg)\b.*?<\/\1>//gis; s/<[^>]+>/ /g; s/\s+/ /g' "$TMP/b" 2>/dev/null | head -c 80)}
  if [ "$code" = 000 ]; then
    v=FAIL; note="curl $rc: $(head -c 100 "$TMP/e" | tr -d '\r\n')"
  elif grep -aqi '^cf-mitigated: challenge' "$TMP/h" 2>/dev/null || [[ $title == 'Just a moment'* ]]; then
    v=CHALL; note='Cloudflare challenge (needs a browser)'
  elif [[ $code =~ ^(403|429|451|999)$ ]]; then
    v=BLOCK
  elif [[ $eff =~ /sorry/|captcha|/challenge|/blocked ]]; then
    v=BLOCK; note="redirected to $eff"
  elif [[ -n $title && $title =~ ($BAD_TITLE) ]]; then
    v=BLOCK
  elif [ -n "$extra" ] && grep -aqiE "$extra" "$TMP/b"; then
    v=BLOCK; note='the page matches this target'"'"'s bot-check pattern'
  elif [[ $code -ge 400 && ! $code =~ ^(401|404|405)$ ]]; then
    v=ODD
  else
    v=OK; note=
  fi
  case $v in OK) ((n_ok++));; CHALL) ((n_chall++));; BLOCK) ((n_block++));; FAIL) ((n_fail++));; ODD) ((n_odd++));; esac
  printf '%-5s %-6s %-26s %3s %5.2fs %s\n' "$v" "$class" "$name" "$code" "$secs" "$note"
done <<<"$TARGETS"

echo
echo "summary: $n_ok OK, $n_chall CHALL, $n_block BLOCK, $n_fail FAIL, $n_odd ODD (of $((n_ok + n_chall + n_block + n_fail + n_odd)))"
[ $((n_block + n_fail + n_odd)) -eq 0 ]
