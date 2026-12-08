#!/usr/bin/env bash
# Built-in, primary-home-only Slack Socket Mode source. The process-event
# runner owns the machine-wide claim for the pinned app, including across
# home restarts. Lane A owns the routing of the numeric Slack wake.
# The socket needs the pinned websockets package, which lives in a private
# venv at state/slack/venv. arm provisions or refreshes that venv and is the
# only step that installs anything; listen checks that venv and runs it, so a
# relaunch never reaches the network. Delete the venv to force a refresh.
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
pin="15.0.1"
state="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
venv="$state/slack/venv"
venv_python="$venv/bin/python"

venv_ready() {
  [ -x "$venv_python" ] || return 1
  "$venv_python" -I -c 'import sys
import importlib.metadata as metadata
from websockets.asyncio.client import connect
sys.exit(metadata.version("websockets") != sys.argv[1])' "$pin" 2>/dev/null
}

venv_provision() {
  venv_ready && return 0
  (umask 077 && mkdir -p "$state/slack") || return 1
  python3 -m venv --clear "$venv" >/dev/null || return 1
  "$venv_python" -I -m pip install --quiet --no-input --disable-pip-version-check \
    "websockets==$pin" || return 1
  venv_ready
}

case "${1-}:$#" in
  arm:1)
    source=$(python3 -I "$listener" source-id --enabled) || exit 1
    venv_provision || {
      echo "fm-procevent-slack: could not provision websockets==$pin in $venv." >&2
      exit 1
    }
    "$runner" register slack "$source" -- "$adapter" listen "$source" >/dev/null || exit 1
    exec "$runner" ensure-listening "$source"
    ;;
  retire:1)
    source=$(python3 -I "$listener" source-id) || exit 1
    exec "$runner" retire "$source" --if-matches slack -- "$adapter" listen "$source"
    ;;
  listen:2)
    [ "${FM_PROCEVENT_IN_RUNNER:-0}" = 1 ] || exit 75
    venv_ready || {
      echo "fm-procevent-slack: Slack needs websockets==$pin in $venv. Run fm-slack.sh enable." >&2
      exit 1
    }
    exec "$venv_python" -I "$listener" listen "$2"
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
