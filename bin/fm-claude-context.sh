#!/usr/bin/env bash
# Claude Code statusLine command: fm-claude-context.sh [-- command [args...]]
# Observes stdin and passes the same bytes to the optional status line command,
# whose output and exit status are preserved. Never contacts Slack directly.
# --reset is the silent PostCompact hook for the same home.
set -u

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
HOME_DIR="${FM_HOME:-${FM_ROOT_OVERRIDE:-${SCRIPT_DIR%/bin}}}"
mode=context-sample
case "${1:-}" in
  --reset) [ "$#" -eq 1 ] || exit 2; mode=context-reset; shift ;;
  --) shift ;;
  '') ;;
  *) exit 2 ;;
esac

passthrough() {
  if [ "$#" -gt 0 ]; then exec "$@"; fi
  exit 0
}

[ -f "$HOME_DIR/config/slack-bridge.enabled" ] || passthrough "$@"
for identity in "$HOME_DIR/.fm-secondmate-home" "$HOME_DIR/.fm-secondmate-parent"; do
  if [ -e "$identity" ] || [ -L "$identity" ]; then passthrough "$@"; fi
done
command -v python3 >/dev/null 2>&1 || passthrough "$@"

# Read before the ancestry walk: a compaction landing after this point must
# invalidate the sample this process is already carrying.
epoch=''
if [ "$mode" = context-sample ] && [ -r "$HOME_DIR/state/slack/claude-context.epoch" ]; then
  read -r epoch < "$HOME_DIR/state/slack/claude-context.epoch" || epoch=''
fi

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
fm_primary_scope_matches "$HOME_DIR" "$HOME_DIR/state" || passthrough "$@"
fm_session_lock_owned_by_self "$HOME_DIR/state" || passthrough "$@"
session_pid=$(fm_harness_ancestry_pid) || passthrough "$@"
fm_proc_info "$session_pid" || passthrough "$@"
fm_harness_process_matches "$FM_PROC_COMM" "$FM_PROC_ARGS" || passthrough "$@"
[ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || passthrough "$@"

exec python3 -sEB "$SCRIPT_DIR/fm-slack-post.py" "$mode" --epoch "$epoch" "$HOME_DIR" -- "$@"
