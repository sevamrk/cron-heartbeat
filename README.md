# cron-heartbeat

[![tests](https://github.com/sevamrk/cron-heartbeat/actions/workflows/ci.yml/badge.svg)](https://github.com/sevamrk/cron-heartbeat/actions/workflows/ci.yml)

Two bash scripts that tell you when a scheduled job breaks, and when it never ran.

A cron job that fails writes to a log file nobody reads. A cron job whose entry was deleted, or whose machine was off, writes nothing, and silence looks like success. This repository covers both cases.

| Failure | Caught by | Why the other script cannot catch it |
|---|---|---|
| The job ran and exited non-zero | `wrap.sh` | The watchdog only sees a heartbeat, and a job that fails fast still leaves a fresh one |
| The job never ran | `watchdog.sh` | A script that never starts cannot report on itself |

## Usage

Put the job behind the wrapper in your crontab, and add one line to `jobs.conf`:

```
40 3 * * *  /path/to/wrap.sh nightly-backup -- /path/to/backup.sh >> backup.log 2>&1
```

```
# jobs.conf: <name> <max_age_minutes> <description>
nightly-backup	2880	Nightly backup at 03:40
```

Run `watchdog.sh` hourly from cron or a systemd timer. Use about twice the job's interval for `max_age_minutes`, so one skipped run does not page you.

`wrap.sh` writes `state/<name>.hb` after every run (`<epoch> <exit_code>`), passes the job's output and exit code through, and alerts when the job starts failing and once when it recovers.

## Notifier

Alerts go through any command that takes the message as `$1` and exits 0 only when the message was delivered. Set it with `NOTIFY_CMD`.

- `examples/notify-stdout.sh` prints the message. It is the default.
- `examples/notify-telegram.sh` sends to Telegram. Set `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID`.

The message text is escaped for Telegram Markdown v1. With another channel you will want to change the `md()` and `code()` helpers at the top of both scripts.

## Make it yours

1. Write your own `jobs.conf` from `jobs.conf.example`.
2. Point `NOTIFY_CMD` at your notifier, or set the two Telegram variables and use `examples/notify-telegram.sh`.
3. Put each crontab line behind `wrap.sh`, then schedule `watchdog.sh` hourly.
4. Optional: set `HEARTBEAT_STATE_DIR` to keep heartbeats outside the checkout.

## Rules the scripts keep

1. The alert state is saved only after delivery is confirmed. If the send fails, the old state stays and the next run retries. Saving "already alerted" after a failed send would silence that alarm for good.
2. Alert state is kept per job. With one global flag, a second job breaking is not a transition and never alerts.
3. A missing, empty or unparseable `jobs.conf` is an error with exit code 2. It never reads as "zero jobs, all healthy".
4. Alerts fire on state change only, so a failing job does not repeat itself every hour.
5. Job output is arbitrary text. Telegram rejects a message with an unbalanced `_`, `*`, `[` or backtick, so the output goes inside a fence with backticks replaced, and any other interpolated text is escaped. An alert containing the word `max_age` was dropped in testing before this was added.
6. Output in the alert is capped at 1200 bytes and cut on a character boundary, because Telegram refuses messages over 4096 characters and an oversized alert would fail on every retry.

## Alert channel health

Set `NOTIFY_LOG` to the notifier's own log and the watchdog counts lines matching `FAIL:`, `TRANSPORT FAIL` or `ERROR:`. A new one raises an alert. The first run records the existing count without alerting.

A weekly digest goes out on Sunday from 09:00. If it stops arriving, the monitor is down.

## Limits

- If the alert channel is fully dead, the channel-health alert cannot get through either. The weekly digest's absence is the only signal then.
- The weekly digest is not covered by the tests, because it depends on the day of the week.
- Bash only, and the Markdown escaping is Telegram-specific.
- It does not retry the job, rotate logs beyond a 500-line cap on its own log, or keep history.

## Tests

```
make test
```

19 checks in `tests/run.sh`. They use a mock notifier that records messages and can be switched to failing, so they need no network and no credentials.

## Provenance

The first version ran on a server of mine whose cron jobs reported none of their failures; I built it with AI coding agents. This repository is a rewrite of that for general use: the notifier is a plug-in, the paths are configurable, and the tests are new.

## Licence

MIT.
