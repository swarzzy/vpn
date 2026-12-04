#!/usr/bin/env bash
# As root. Usage: bash 41-telegram.sh <TG_ENV_FILE>
# Needs the file (two lines: TG_TOKEN=..., TG_CHAT_ID=..., mode 600); the script deletes it on exit.
# Tests the token and the chat id before changing anything, configures the panel's bot, restarts x-ui (Xray restarts: a few seconds).
set -u
ENVF=${1:?TG_ENV_FILE}
trap 'rm -f "$ENVF"' EXIT
tg() { # tg <method> [curl args]; the token goes in through a curl config on stdin, not argv
  local m="$1"; shift
  printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$TG_TOKEN" "$m" | curl -sS -m 20 -K - "$@"
}
# 1. the file must hold exactly the two lines, in the expected format
[ "$(grep -Ec '^(TG_TOKEN=[0-9]+:[A-Za-z0-9_-]+|TG_CHAT_ID=-?[0-9]+)$' "$ENVF")" = 2 ] || { echo "FAIL bad format"; exit 1; }
. "$ENVF"
# 2. token valid?
tg getMe | grep -q '"ok":true' || { echo "FAIL token rejected"; exit 1; }
# 3. chat id valid and the bot started? Nothing is changed before this passes.
tg sendMessage -d "chat_id=$TG_CHAT_ID" --data-urlencode "text=3x-ui setup: connectivity test. No action needed." \
  | grep -q '"ok":true' || { echo "FAIL sendMessage: wrong chat id, or the user never pressed Start in the bot; nothing was changed"; exit 1; }
# 4. fresh database backup
systemctl start x-ui-backup.service || { echo "FAIL: no backup; nothing was changed"; exit 1; }
# 5. configure; flags come BEFORE any positional argument
/usr/local/x-ui/x-ui setting -tgbottoken "$TG_TOKEN" -tgbotchatid "$TG_CHAT_ID" -enabletgbot 2>&1 | sed "s/$TG_TOKEN/<token>/g"
# 6. restart (restarts Xray: connections drop for a few seconds; SSH is not affected)
systemctl restart x-ui
for i in $(seq 1 20); do systemctl is-active --quiet x-ui && ss -tlnH | awk '{print $4}' | grep -Eq '(^|:)443$' && break; sleep 1; done
systemctl is-active x-ui; ss -tlnH | awk '{print $4}' | grep -E '(^|:)443$'
# 7. the bot loop started
sleep 3; journalctl -u x-ui --since '-1 min' --no-pager | grep -i 'telegram' | sed "s/$TG_TOKEN/<token>/g"
sqlite3 /etc/x-ui/x-ui.db "select key, case when key='tgBotToken' and value<>'' then '<set>' else value end from settings where key like 'tg%' order by key"
# expected: tgBotChatId|<TG_CHAT_ID>   tgBotEnable|true   tgBotToken|<set>
