#!/usr/bin/env bash
# Built-in, primary-home-only Slack Socket Mode source. The process-event
# runner owns the machine-wide claim for the pinned app, including across
# home restarts. Lane A owns the routing of the numeric Slack wake.
# The socket needs the fm-slack-requirements.txt pins in a private venv at
# state/slack/venv. Both fm-slack.sh pair and fm-slack.sh enable provision it,
# and enable does so before arming. arm and listen only verify that interpreter
# and start the socket with it; nothing here installs anything or reaches the
# network.
# Usage: fm-procevent-slack.sh arm|retire
# Internal: listen <source-id> (only inside the owning runner)
#           wake <n> (from the listener)
#           skydive <event-id> <payload> <generation> (from fm-skydive.py)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
export FM_HOME

runner="$SCRIPT_DIR/fm-procevent.sh"
adapter="$SCRIPT_DIR/fm-procevent-slack.sh"
listener="$SCRIPT_DIR/fm-slack-listen.py"
requirements="$SCRIPT_DIR/fm-slack-requirements.txt"
state="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
venv="$state/slack/venv"
venv_python="$venv/bin/python"

# Read the pins, never execute them, and prove the import the socket needs.
venv_required() {
  [ -x "$venv_python" ] && "$venv_python" -I -c 'import sys
import importlib.metadata as metadata
from websockets.asyncio.client import connect
wanted = [line.split("==") for line in open(sys.argv[1]).read().splitlines()
          if line.strip() and not line.lstrip().startswith("#")]
sys.exit(not wanted or any(len(pin) != 2 or metadata.version(pin[0]) != pin[1]
                           for pin in wanted))' "$requirements" 2>/dev/null && return 0
  echo "fm-procevent-slack: Slack needs the $requirements pins in the private venv" \
    "at $venv. Run fm-slack.sh enable." >&2
  exit 1
}

case "${1-}:$#" in
  arm:1)
    source=$(python3 -I "$listener" source-id --enabled) || exit 1
    venv_required
    "$runner" register slack "$source" -- "$adapter" listen "$source" >/dev/null || exit 1
    exec "$runner" ensure-listening "$source"
    ;;
  retire:1)
    source=$(python3 -I "$listener" source-id) || exit 1
    exec "$runner" retire "$source" --if-matches slack -- "$adapter" listen "$source"
    ;;
  listen:2)
    [ "${FM_PROCEVENT_IN_RUNNER:-0}" = 1 ] || exit 75
    venv_required
    exec "$venv_python" -I "$listener" listen "$2"
    ;;
  skydive:4)
    # The watch saves its pending transition before publication. Keep the last
    # receipt under the queue lock so a restarted runner can finish that same
    # transition even after the supervisor has drained the row.
    [[ $2 =~ ^[a-f0-9]{32}$ && $4 =~ ^[1-9][0-9]*$ ]] || exit 2
    [[ $3 =~ ^check:\ skydive-(quit|stopped|unclear)\ dm=[0-9]+\ thread=[0-9]+\.[0-9]+\ start=[0-9]+\ stop=[0-9]+\ detected=[0-9]+(\ clicked=done)?$ ]] || exit 2
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
    receipt="$state/slack/skydive.receipt"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    result=0
    if [ ! -f "$FM_HOME/config/slack-bridge.enabled" ] || [ "$(cat "$state/slack/generation")" != "$4" ]; then
      result=3
    elif [ "$(cat "$receipt" 2>/dev/null)" != "$2" ]; then
      if ! fm_wake_queued_carries_locked check slack-push "$3"; then
        fm_wake_append_locked check slack-push "$3" || result=$?
      fi
      if [ "$result" -eq 0 ]; then
        printf '%s\n' "$2" > "$receipt" || result=$?
      fi
    fi
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    exit "$result"
    ;;
  wake:2)
    # The listener sends a numeric id only. Check the switch again after
    # waiting for the wake-queue lock. read independently checks generation.
    case "$2" in ''|0*|*[!0-9]*) exit 2 ;; esac
    slack_wakeable() { python3 -I "$listener" can-wake "$1"; }
    slack_wakeable "$2" || exit 1
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
    # A timed-out caller may already have published this turn. Reuse that
    # outstanding wake under the same lock that guards publication and ack.
    payload="check: slack-message $2"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    result=0
    if [ -f "$FM_WAKE_QUEUE" ] && awk -F '\t' -v payload="$payload" '
      $3 == "check" && $4 == "slack-push" && $5 == payload { present=1; exit }
      END { exit !present }
    ' "$FM_WAKE_QUEUE"; then
      slack_wakeable "$2" || result=3
    else
      fm_wake_append_locked check slack-push "$payload" slack_wakeable "$2" || result=$?
    fi
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    exit "$result"
    ;;
  *) exit 2 ;;
esac
