#!/usr/bin/env bash
# wrap.sh, run a scheduled job and record whether it worked.
#
#   wrap.sh <name> -- <command> [args...]
#
# Writes state/<name>.hb after every run: "<epoch> <exit_code>".
# Alerts (Telegram) when a job STARTS failing, and once when it recovers.
#
# CRITICAL INVARIANT: the status file is only updated AFTER the alert is confirmed
# delivered. Recording "already alerted" on a send that actually failed would
# suppress every future alert for that job, a monitor that has gone quiet because
# it is broken looks exactly like one that has nothing to report. On send failure we
# leave the old status in place so the next run retries.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE="${HEARTBEAT_STATE_DIR:-$ROOT/state}"
NOTIFY="${NOTIFY_CMD:-$ROOT/examples/notify-stdout.sh}"
LOG="${HEARTBEAT_LOG:-$ROOT/wrap.log}"

name="${1:-}"
[[ -n "$name" && "${2:-}" == "--" ]] || { echo "usage: wrap.sh <name> -- <command...>" >&2; exit 2; }
shift 2

mkdir -p "$STATE"
hb="$STATE/$name.hb"
out="$STATE/$name.out"
status_file="$STATE/$name.status"
alerted_file="$STATE/$name.alerted"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $name: $*" >> "$LOG"; }

# The Telegram example notifier sends with parse_mode=Markdown (v1).
# So ANY unbalanced _ * [ or ` in interpolated text makes Telegram reject the whole
# message with HTTP 400 and the alert is never delivered. Job output is arbitrary text,
# so this must be escaped, not hoped about. Found the hard way: an alert containing the
# literal word "max_age" was silently dropped.
#
# TWO different sanitizers, because Markdown v1 has two different contexts:
#   md()  , plain text OUTSIDE any entity. Backslash escapes work here.
#   code(), text going INSIDE a `code span` or ``` fence. Content there is literal, so
#            backslash escapes do NOT work (they would render as a visible "max\_age");
#            only a stray backtick is dangerous, because it closes the span early.
# Using md() inside a code span is a real bug, not a nicety.
# shellcheck disable=SC2329
md() { sed -e 's/\\/\\\\/g' -e 's/[`*_[]/\\&/g' <<<"$1"; }
code() { tr '`' "'" <<<"$1"; }
# Telegram rejects sendMessage over 4096 chars, so an unbounded output block would make
# every retry permanently undeliverable. Cap bytes, then drop any partial UTF-8 sequence
# the byte-cut may have left behind.
fence_safe() { tr '`' "'" | head -c 1200 | iconv -f utf-8 -t utf-8 -c; }

start=$(date +%s)
rc=0
"$@" > "$out" 2>&1 || rc=$?
now=$(date +%s)
dur=$(( now - start ))

echo "$now $rc" > "$hb"

# Full output to stdout so existing cron log redirection keeps its usual content.
cat "$out"

status=$([[ $rc -eq 0 ]] && echo OK || echo FAIL)
prev="$(cat "$status_file" 2>/dev/null || echo NONE)"

# Returns 0 only when the notifier confirms delivery (its documented contract).
send() {
	if bash "$NOTIFY" "$1" >/dev/null 2>&1; then
		return 0
	fi
	log "ALERT SEND FAILED, status NOT committed, will retry next run"
	return 1
}

if [[ "$status" != "$prev" ]]; then
	if [[ "$status" == FAIL ]]; then
		if send "🔴 job \`$(code "$name")\` FAILED (exit $rc, ${dur}s)

\`\`\`
$(tail -n 15 "$out" | fence_safe)
\`\`\`"; then
			echo "$status" > "$status_file"
			# Tell the watchdog this exact heartbeat was already reported, so it
			# does not send a second alert for the same failure.
			echo "$now" > "$alerted_file"
			log "alerted: FAIL (exit $rc)"
		fi
	elif [[ "$prev" != NONE ]]; then
		if send "🟢 job \`$(code "$name")\` recovered (${dur}s)"; then
			echo "$status" > "$status_file"
			rm -f "$alerted_file"
			log "alerted: recovered"
		fi
	else
		# First ever run and it succeeded: nothing to announce, just record.
		echo "$status" > "$status_file"
	fi
fi

exit "$rc"
