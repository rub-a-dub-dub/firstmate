#!/usr/bin/env bash
# Exercise the installed Claude TUI's status-line JSON and process ancestry
# against a synthetic loopback Messages API, with a separate tmux server.
# The chain under test is bin/fm-claude-context.sh into bin/fm-slack-post.py.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_live_gate default-on FM_CLAUDE_CONTEXT_LIVE claude python3 tmux jq

LAB=$(fm_test_tmproot fm-claude-context-live)
HOME_DIR="$LAB/firstmate"
SAMPLE="$HOME_DIR/state/slack/claude-context.json"
SOCKET="$LAB/tmux"
VERSION=$(claude --version)
API_KEY=sk-ant-synthetic-capture-only
CAPTURE_PID=''
# shellcheck disable=SC2329 # Invoked by the EXIT trap below.
cleanup() {
  tmux -S "$SOCKET" kill-server 2>/dev/null || true
  [ -z "$CAPTURE_PID" ] || kill "$CAPTURE_PID" 2>/dev/null || true
  fm_test_cleanup
}
trap cleanup EXIT

mkdir -p "$HOME_DIR"/{bin,config,state/slack,.claude} "$LAB"/{user,claude-config}
HOME_DIR=$(cd "$HOME_DIR" && pwd -P)
touch "$HOME_DIR/AGENTS.md" "$HOME_DIR/config/slack-bridge.enabled"
printf '1\n' >"$HOME_DIR/state/slack/generation"
printf '[1]\n' >"$HOME_DIR/config/slack-context-watermarks.json"
git -C "$HOME_DIR" init -q
jq -n --arg project "$HOME_DIR" --arg key_suffix "${API_KEY: -20}" '{
  hasCompletedOnboarding: true,
  customApiKeyResponses: {approved: [$key_suffix]},
  projects: {($project): {hasTrustDialogAccepted: true}}
}' >"$LAB/claude-config/.claude.json"

python3 "$ROOT/tests/fixtures/fm-claude-request-capture.py" "$LAB/port" "$LAB/requests.jsonl" --answer &
CAPTURE_PID=$!
for _ in $(seq 1 50); do
  [ ! -s "$LAB/port" ] || break
  sleep 0.1
done
[ -s "$LAB/port" ] || fail "$VERSION: synthetic Messages API did not start"

# The existing status-line command confirms that the vendor JSON reaches it
# through the real wrapper and still renders on the original TUI surface.
jq -n --arg install "$ROOT" --arg filter '"CHAINED \(.context_window.used_percentage)"' '{
  statusLine: {type: "command", command: (
    ($install + "/bin/fm-claude-context.sh" | @sh)
    + " -- jq -r " + ($filter | @sh)
  )},
  hooks: {
    SessionStart: [{hooks: [{type: "command", command: ($install + "/bin/fm-lock.sh" | @sh)}]}],
    PostCompact: [{hooks: [{type: "command",
      command: ($install + "/bin/fm-claude-context.sh" | @sh) + " --reset"}]}]
  }
}' >"$HOME_DIR/.claude/settings.json"

port=$(cat "$LAB/port")
tmux -f /dev/null -S "$SOCKET" new-session -d -x 150 -y 38 -c "$HOME_DIR" \
  env -i PATH="$PATH" HOME="$LAB/user" TERM=xterm-256color FM_HOME="$HOME_DIR" \
    CLAUDE_CONFIG_DIR="$LAB/claude-config" ANTHROPIC_API_KEY="$API_KEY" \
    ANTHROPIC_BASE_URL="http://127.0.0.1:$port" DISABLE_AUTOUPDATER=1 \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false \
    claude --setting-sources project --permission-mode plan --tools '' --model haiku "Give a short answer"

CROSSED='(.session_id | length > 0) and (.fired == [1]) and ((.pending | length) == 1)'
for _ in $(seq 1 250); do
  if jq -e "$CROSSED" "$SAMPLE" >/dev/null 2>&1 \
    && tmux -S "$SOCKET" capture-pane -p | grep -Eq 'CHAINED [0-9]'; then
    break
  fi
  sleep 0.1
done
if [ ! -s "$SAMPLE" ]; then
  tmux -S "$SOCKET" capture-pane -p >&2 || true
  fail "$VERSION: no numeric context sample from the lock-holding TUI"
fi
percent=$(tmux -S "$SOCKET" capture-pane -p | sed -nE 's/.*CHAINED ([0-9][0-9.]*).*/\1/p' | head -n 1)
[ -n "$percent" ] \
  || fail "$VERSION: existing status line did not render a numeric context percentage"
jq -e "$CROSSED" "$SAMPLE" >/dev/null \
  || fail "$VERSION: the real status line did not capture the configured crossing"
session=$(jq -er '.session_id' "$SAMPLE")
crossing=$(jq -er '.pending | keys | first' "$SAMPLE")
pass "$VERSION: lock-holding TUI sampled ${percent}% context and preserved the chained status line"

tmux -S "$SOCKET" send-keys -l /compact
tmux -S "$SOCKET" send-keys Enter
for _ in $(seq 1 250); do
  if jq -e --arg crossing "$crossing" --arg session "$session" \
    '(.session_id == $session) and ((.pending | has($crossing)) | not)' \
    "$SAMPLE" >/dev/null 2>&1; then
    pass "$VERSION: successful /compact expired the undelivered crossing in the same session"
    exit 0
  fi
  sleep 0.1
done
tmux -S "$SOCKET" capture-pane -p >&2 || true
fail "$VERSION: /compact did not expire the crossing in the same session"
