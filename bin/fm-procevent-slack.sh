#!/usr/bin/env bash
# Built-in, primary-home-only Slack Socket Mode source. The process-event
# runner owns the machine-wide claim for the pinned app, including across
# home restarts. Lane A owns the routing of the numeric Slack wake.
# Usage: fm-procevent-slack.sh arm|retire
# Internal: listen <source-id> (only inside the owning runner)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
export FM_HOME

runner="$SCRIPT_DIR/fm-procevent.sh"
adapter="$SCRIPT_DIR/fm-procevent-slack.sh"
listener="$SCRIPT_DIR/fm-slack-listen.py"

case "${1-}:$#" in
  arm:1)
    source=$(python3 -I "$listener" source-id --enabled) || exit 1
    "$runner" register slack "$source" -- "$adapter" listen "$source" >/dev/null || exit 1
    exec "$runner" ensure-listening "$source"
    ;;
  retire:1)
    source=$(python3 -I "$listener" source-id) || exit 1
    exec "$runner" retire "$source" --if-matches slack -- "$adapter" listen "$source"
    ;;
  listen:2)
    [ "${FM_PROCEVENT_IN_RUNNER:-0}" = 1 ] || exit 75
    exec python3 -I "$listener" listen "$2"
    ;;
  wake:2)
    # The listener sends a numeric id only. Check the switch again after
    # waiting for the wake-queue lock. read independently checks generation.
    case "$2" in ''|0*|*[!0-9]*) exit 2 ;; esac
    slack_wakeable() { python3 -I "$listener" can-wake "$1"; }
    slack_wakeable "$2" || exit 1
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
    fm_wake_append_guarded slack_wakeable check slack-push "check: slack-message $2" "$2"
    ;;
  *) exit 2 ;;
esac
