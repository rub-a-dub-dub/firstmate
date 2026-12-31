#!/usr/bin/env bash
# macOS only. Watch one paired owner DM thread for four hours, plus any running job.
# Internal: watch <dm-number> --sent (from the Slack listener) watches the job that
# a !skydive message started, and ends when that job's stop has been reported.
# A !skydive-continue press, or a message sent into a running job, carries on an
# unreported job's watch instead.
# The Slack bridge owns the home, generation and pairing checks.
set -eu
dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
case "${1-}" in
  -h|--help)
    echo 'Usage: fm-skydive.sh watch <dm-number> | stop | status'
    exit 0 ;;
esac
if [ "$(uname -s)" != Darwin ]; then
  echo 'fm-skydive: requires macOS' >&2
  exit 1
fi
exec "$dir/fm-slack.sh" skydive "$@"
