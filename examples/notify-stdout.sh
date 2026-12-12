#!/usr/bin/env bash
# Default notifier: prints the message. Contract for any notifier: take the message as $1,
# exit 0 only when the message was delivered, non-zero otherwise.
printf '%s\n---\n' "${1:-}" >> "${NOTIFY_OUT:-/dev/stdout}"
