#!/usr/bin/env bash
# watchdog.sh — catches the failure wrap.sh structurally cannot: a job that never ran.
#
# A job that dies inside its own script can report that. A job whose cron entry was
# deleted, whose interpreter vanished, or whose machine was off, reports nothing at all
# — and silence looks exactly like success. This checks heartbeat AGE instead.
#
# Reads jobs.conf:  <name>  <max_age_minutes>  <description>
#
# FOUR INVARIANTS, each guarding a way monitoring dies quietly:
#  1. Per-JOB alert state, not one global flag. With a global flag, once any job is BAD a
#     second job breaking is not a "transition" and never alerts.
#  2. State is committed only AFTER delivery is confirmed, so a failed send retries next
#     hour instead of permanently marking the alarm as already-raised.
#  3. A missing, empty or unparseable jobs.conf is an ERROR, never "0 jobs, all healthy".
#  4. Interpolated text is sanitised for Telegram Markdown v1 (see md/code below). One
#     stray special makes Telegram reject the message with HTTP 400 and the alert never
#     arrives. Found the hard way: an alert containing the literal word "max_age" was
#     silently dropped — the lone underscore opened an italic entity that never closed.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE="${HEARTBEAT_STATE_DIR:-$ROOT/state}"
CONF="${JOBS_CONF:-$ROOT/jobs.conf}"
NOTIFY="${NOTIFY_CMD:-$ROOT/examples/notify-stdout.sh}"
LOG="${WATCHDOG_LOG:-$ROOT/watchdog.log}"
LOG_KEEP=500
TAB=$'\t'

mkdir -p "$STATE"
now=$(date +%s)
ts_now="$(date '+%Y-%m-%d %H:%M:%S')"

log() { echo "[$ts_now] $*" >> "$LOG"; }
send() { bash "$NOTIFY" "$1" >/dev/null 2>&1 && return 0; log "ALERT SEND FAILED — state NOT committed, will retry"; return 1; }

# Markdown v1 has two contexts and they need DIFFERENT sanitising:
#   md()   — plain text OUTSIDE any entity. Backslash escapes work here.
#   code() — text going INSIDE a `code span`. Content there is literal, so backslash
#            escapes do NOT work and would render as a visible "max\_age"; only a stray
#            backtick is dangerous, because it closes the span early.
# Using md() inside a code span is a real bug, not a nicety.
md() { sed -e 's/\\/\\\\/g' -e 's/[`*_[]/\\&/g' <<<"$1"; }
code() { tr '`' "'" <<<"$1"; }

if [[ ! -r "$CONF" ]]; then
	log "FATAL: jobs.conf missing or unreadable at $CONF"
	send "🚨 *cron-heartbeat is broken* — jobs.conf is missing or unreadable. Nothing is being monitored."
	exit 2
fi

# Each entry is "<raw name><TAB><ready-to-send message>", so the job name never has to be
# parsed back out of a display string.
problems=()
healthy=()
parsed=0

# `|| [[ -n "$name" ]]` so a final line without a trailing newline is still processed —
# otherwise a stray editor save silently drops the last job from monitoring.
while read -r name max_age desc || [[ -n "${name:-}" ]]; do
	[[ -z "${name// }" || "$name" == \#* ]] && continue
	desc="${desc:-}"
	c_name="$(code "$name")"       # goes inside `backticks`
	e_desc="$(md "$desc")"         # plain text

	if ! [[ "${max_age:-}" =~ ^[0-9]+$ ]]; then
		problems+=("$name$TAB⚠️ \`$c_name\` — bad max-age \"$(md "${max_age:-}")\" in jobs.conf (want integer minutes)")
		parsed=$((parsed + 1))
		continue
	fi
	parsed=$((parsed + 1))

	hb="$STATE/$name.hb"
	if [[ ! -f "$hb" ]]; then
		problems+=("$name$TAB❓ \`$c_name\` — never ran (no heartbeat). $e_desc")
		continue
	fi

	read -r ts rc _rest < "$hb" 2>/dev/null || true
	if ! [[ "${ts:-}" =~ ^[0-9]+$ && "${rc:-}" =~ ^[0-9]+$ ]]; then
		problems+=("$name$TAB⚠️ \`$c_name\` — corrupt heartbeat file (\"$(md "$(head -c 60 "$hb" 2>/dev/null)")\"). $e_desc")
		continue
	fi

	age_min=$(( (now - ts) / 60 ))
	if [[ "$rc" != "0" ]]; then
		# wrap.sh already alerted for this exact heartbeat -> still a problem (keeps the
		# job BAD and enables the recovery message) but do not send a duplicate.
		if [[ "$(cat "$STATE/$name.alerted" 2>/dev/null || echo)" == "$ts" ]]; then
			problems+=("$name${TAB}ALREADY🔴 \`$c_name\` — failing (exit $rc, ${age_min}m ago)")
		else
			problems+=("$name$TAB🔴 \`$c_name\` — last run FAILED (exit $rc, ${age_min}m ago). $e_desc")
		fi
	elif (( age_min > max_age )); then
		problems+=("$name$TAB⏰ \`$c_name\` — stale: last success ${age_min}m ago, expected within ${max_age}m. $e_desc")
	else
		healthy+=("$name$TAB${age_min}m")
	fi
done < "$CONF"

if (( parsed == 0 )); then
	log "FATAL: jobs.conf parsed 0 jobs"
	send "🚨 *cron-heartbeat is broken* — jobs.conf defines no jobs. Nothing is being monitored."
	exit 2
fi

# --- per-job alerting, transition-only, commit-after-delivery ---------------------
for entry in ${problems[@]+"${problems[@]}"}; do
	jname="${entry%%$TAB*}"
	jmsg="${entry#*$TAB}"
	sfile="$STATE/.wd-$jname.status"
	[[ "$(cat "$sfile" 2>/dev/null || echo OK)" == BAD ]] && continue   # already reported
	if [[ "$jmsg" == ALREADY* ]]; then echo BAD > "$sfile"; continue; fi
	if send "🚨 *Scheduled job problem*

$jmsg

Log: $LOG"; then
		echo BAD > "$sfile"
	fi
done

for entry in ${healthy[@]+"${healthy[@]}"}; do
	jname="${entry%%$TAB*}"
	jage="${entry#*$TAB}"
	sfile="$STATE/.wd-$jname.status"
	if [[ "$(cat "$sfile" 2>/dev/null || echo OK)" == BAD ]]; then
		if send "✅ job \`$(code "$jname")\` is healthy again (last success $jage ago)"; then
			echo OK > "$sfile"
		fi
	fi
done

# --- notifier health -----------------------------------------------------------------
# The alert channel is itself a thing that breaks, and when it does nothing else can tell
# you. A notifier that logs rejected sends has a log nobody reads: one Markdown 400 or a
# 401 after a token rotation is an alert that never arrived, unnoticed for months.
#
# LIMIT, stated plainly: if the channel is FULLY dead, this alert cannot get through either.
# It catches the common partial case (one malformed message, a transient 5xx) while the
# channel still works. Total channel death is covered only by the weekly digest's absence.
# Set NOTIFY_LOG to the notifier's own log to enable this check; unset skips it.
NOTIFY_LOG="${NOTIFY_LOG:-}"
notifier_state="$STATE/.notifier-failcount"
notifier_issue=""
FAIL_RE='FAIL:|TRANSPORT FAIL|ERROR:'

if [[ -n "$NOTIFY_LOG" && -r "$NOTIFY_LOG" ]]; then
	# Count failures rather than comparing the newest line. Two failures in the same second
	# with identical text (very likely for repeated "401 Unauthorized") are indistinguishable
	# by line, and a count cannot miss them. A count going DOWN means the log was rotated or
	# edited, which is a reseed, not an alert.
	fail_count=$(grep -cE "$FAIL_RE" "$NOTIFY_LOG" 2>/dev/null); fail_count=${fail_count:-0}
	prev_count="$(cat "$notifier_state" 2>/dev/null || true)"
	[[ "$prev_count" =~ ^[0-9]+$ ]] || prev_count=""

	if [[ -z "$prev_count" ]]; then
		echo "$fail_count" > "$notifier_state"
		log "notifier-health: seeded at $fail_count historical failure(s), not alerting about them"
	elif (( fail_count < prev_count )); then
		echo "$fail_count" > "$notifier_state"
		log "notifier-health: failure count dropped ($prev_count -> $fail_count), log rotated or edited; reseeded"
	elif (( fail_count > prev_count )); then
		newest_fail="$(grep -E "$FAIL_RE" "$NOTIFY_LOG" 2>/dev/null | tail -1)"
		notifier_issue="alert channel dropped $(( fail_count - prev_count )) message(s)"
		log "notifier-health: NEW delivery failure — $newest_fail"
		send "⚠️ *Alert channel had a delivery failure*

$(md "$(cut -c1-160 <<<"$newest_fail")")

$(( fail_count - prev_count )) alert(s) were rejected and did NOT arrive. Check $NOTIFY_LOG." || true

		# Deliberately advance the count REGARDLESS of whether that send succeeded — the
		# opposite of the commit-after-delivery rule used for job alerts, and for a reason.
		# If this meta-alert cannot be delivered, the channel is dead; retrying cannot help,
		# and each failed attempt appends another FAIL line, which would look like a fresh
		# failure next hour. That is a self-sustaining loop that buries the original cause.
		# Re-read AFTER the send so our own failure line, if any, is already counted.
		fail_count=$(grep -cE "$FAIL_RE" "$NOTIFY_LOG" 2>/dev/null); fail_count=${fail_count:-0}
		echo "$fail_count" > "$notifier_state"
	fi
fi

# Log lines use raw names; only Telegram needs the sanitising.
prob_names=(); for e in ${problems[@]+"${problems[@]}"}; do prob_names+=("${e%%$TAB*}"); done
ok_names=();   for e in ${healthy[@]+"${healthy[@]}"};  do ok_names+=("${e%%$TAB*}"); done

if (( ${#problems[@]} > 0 )); then
	status=BAD
	log "BAD — ${#problems[@]} problem(s): ${prob_names[*]}${notifier_issue:+ | $notifier_issue}"
elif [[ -n "$notifier_issue" ]]; then
	# Jobs are fine but the channel dropped something: still not a clean bill of health,
	# or the log, exit status and weekly digest would all say OK while alerts went missing.
	status=BAD
	log "BAD — jobs healthy but $notifier_issue"
else
	status=OK
	log "OK — ${#healthy[@]} job(s) healthy: ${ok_names[*]}"
fi
tail -n "$LOG_KEEP" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"

# --- weekly dead-man's-switch ------------------------------------------------------
# Sunday, any hour from 09:00 on — not exactly 09, so a timer that misses the 09:00
# window (downtime, Persistent=true catch-up) still delivers the digest that day.
# Stamp only after confirmed delivery, so a failed send retries later the same day.
if [[ "$(date +%u)" == "7" ]] && (( 10#$(date +%H) >= 9 )); then
	stamp="$STATE/.digest-$(date +%G-%V)"
	if [[ ! -f "$stamp" ]]; then
		if send "📋 *Weekly heartbeat digest* — status: $status
Healthy: $(md "${ok_names[*]:-none}")
Problems: $(md "${prob_names[*]:-none}")
Alert channel: $(md "${notifier_issue:-no dropped messages since last check}")

(This arrives every Sunday. Its absence means monitoring itself is down.)"; then
			touch "$stamp"
		fi
	fi
fi

[[ "$status" == OK ]]
