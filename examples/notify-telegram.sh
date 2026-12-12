#!/usr/bin/env bash
# Telegram notifier. Needs TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID in the environment.
# Sends with parse_mode=Markdown (v1), which is the format wrap.sh and watchdog.sh escape for.
# Exits 0 only on HTTP 200, and appends every rejected send to $NOTIFY_LOG so the watchdog
# can notice a channel that drops messages.
set -uo pipefail
: "${TELEGRAM_BOT_TOKEN:?set TELEGRAM_BOT_TOKEN}" "${TELEGRAM_CHAT_ID:?set TELEGRAM_CHAT_ID}"
log="${NOTIFY_LOG:-/dev/null}"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
  "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
  --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
  --data-urlencode "parse_mode=Markdown" \
  --data-urlencode "text=${1:-}")
if [[ "$code" == 200 ]]; then exit 0; fi
echo "[$(date '+%F %T')] FAIL: HTTP $code" >> "$log"
exit 1
