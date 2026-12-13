#!/usr/bin/env bash
# Tests for wrap.sh and watchdog.sh. No network, no credentials: the notifier is a mock
# that records messages and can be told to fail.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; failn=0
ok()   { pass=$((pass+1)); echo "ok   $1"; }
bad()  { failn=$((failn+1)); echo "FAIL $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

new_env() {
  T="$(mktemp -d)"
  export HEARTBEAT_STATE_DIR="$T/state" HEARTBEAT_LOG="$T/wrap.log" WATCHDOG_LOG="$T/wd.log"
  export JOBS_CONF="$T/jobs.conf" NOTIFY_CMD="$T/notify.sh" SENT="$T/sent" FLAG="$T/notifier-down"
  unset NOTIFY_LOG
  # Mark this week's digest as sent, so a Sunday run does not add a message to the counts.
  mkdir -p "$HEARTBEAT_STATE_DIR"; : > "$HEARTBEAT_STATE_DIR/.digest-$(date +%G-%V)"
  cat > "$NOTIFY_CMD" <<'M'
#!/usr/bin/env bash
[[ -e "$FLAG" ]] && exit 1
printf '%s\n====\n' "$1" >> "$SENT"
M
  : > "$SENT"
}
sent_count() { grep -c '^====$' "$SENT"; }
wrap()  { bash "$HERE/wrap.sh" "$@" >/dev/null 2>&1; }
dog()   { bash "$HERE/watchdog.sh" >/dev/null 2>&1; }

new_env
wrap good -- true
check "first successful run is silent"            '[[ $(sent_count) -eq 0 ]]'
check "heartbeat records epoch and exit code"     '[[ "$(cut -d" " -f2 "$HEARTBEAT_STATE_DIR/good.hb")" == 0 ]]'

new_env
bash "$HERE/wrap.sh" bad -- bash -c 'echo boom; exit 3' >/dev/null 2>&1; rc=$?
check "wrapper passes the job exit code through"  '[[ $rc -eq 3 ]]'
check "first failure sends one alert"             '[[ $(sent_count) -eq 1 ]]'
check "alert carries the job output"              'grep -q boom "$SENT"'
wrap bad -- bash -c 'exit 3'
check "repeated failure does not repeat the alert" '[[ $(sent_count) -eq 1 ]]'
wrap bad -- true
check "recovery sends one message"                '[[ $(sent_count) -eq 2 ]] && grep -q recovered "$SENT"'

new_env
touch "$FLAG"
wrap flaky -- false
check "failed delivery leaves status uncommitted" '[[ ! -f "$HEARTBEAT_STATE_DIR/flaky.status" ]]'
rm "$FLAG"
wrap flaky -- false
check "next run retries the alert"               '[[ $(sent_count) -eq 1 ]]'

new_env
wrap tricky -- bash -c 'echo "max_age `rm -rf` *bold* [x]"; exit 1'
check "backticks in job output cannot close the fence" '[[ $(grep -o "\`" "$SENT" | wc -l) -eq 8 ]]'

new_env
printf 'a\t60\tfirst job\nb\t60\tsecond job' > "$JOBS_CONF"      # no trailing newline on purpose
dog
check "never-ran jobs are reported, last line included" '[[ $(sent_count) -eq 2 ]]'
dog
check "watchdog does not repeat an alert it already sent" '[[ $(sent_count) -eq 2 ]]'
wrap a -- true; wrap b -- true
dog
check "healthy-again message per job"            '[[ $(sent_count) -eq 4 ]]'

new_env
printf 'old\t10\tstale job\n' > "$JOBS_CONF"
mkdir -p "$HEARTBEAT_STATE_DIR"; echo "$(( $(date +%s) - 7200 )) 0" > "$HEARTBEAT_STATE_DIR/old.hb"
dog
check "stale heartbeat is reported"              'grep -q stale "$SENT"'

new_env
printf 'x\t10\tjob\n' > "$JOBS_CONF"
mkdir -p "$HEARTBEAT_STATE_DIR"; echo "garbage" > "$HEARTBEAT_STATE_DIR/x.hb"
dog
check "corrupt heartbeat is reported"            'grep -q corrupt "$SENT"'

new_env
: > "$JOBS_CONF"
bash "$HERE/watchdog.sh" >/dev/null 2>&1; rc=$?
check "empty jobs.conf is an error, not all-clear" '[[ $rc -eq 2 ]] && grep -q "defines no jobs" "$SENT"'

new_env
printf 'x\tsoon\tjob\n' > "$JOBS_CONF"
dog
check "non-numeric max age is reported"          'grep -q "bad max-age" "$SENT"'

new_env
printf 'x\t60\tjob\n' > "$JOBS_CONF"; wrap x -- true
export NOTIFY_LOG="$T/notifier.log"; echo "[t] FAIL: HTTP 401" > "$NOTIFY_LOG"
dog
check "first run seeds the notifier failure count silently" '[[ $(sent_count) -eq 0 ]]'
echo "[t] FAIL: HTTP 400" >> "$NOTIFY_LOG"
dog
check "a new rejected send raises an alert"      'grep -q "Alert channel had a delivery failure" "$SENT"'

echo; echo "$pass passed, $failn failed"
[[ $failn -eq 0 ]]
