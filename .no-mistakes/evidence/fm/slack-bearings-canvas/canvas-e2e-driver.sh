#!/usr/bin/env bash
# End-to-end: a real Firstmate home -> real fm-bearings-snapshot.sh -> real
# fm_slack_bearings renderer -> Slack canvas API on a loopback recorder.
set -eu
ROOT=$1
EV=$2
WORK=/tmp/fm-canvas-evidence/work
rm -rf "$WORK"; mkdir -p "$WORK"
HOME_DIR=$WORK/firstmate-home
LOG=$WORK/slack-calls.jsonl
BEHAVIOR=$WORK/behavior.json
: > "$LOG"

# shellcheck disable=SC1091
. "$ROOT/tests/lib.sh"

coproc SLACK { python3 -u /tmp/fm-canvas-evidence/fakeslack.py "$LOG" "$BEHAVIOR"; }
read -r PORT <&"${SLACK[0]}"
echo "$SLACK_PID" > "$WORK/slack.pid"
echo "loopback Slack on 127.0.0.1:$PORT"

mkdir -p "$HOME_DIR/state/slack" "$HOME_DIR/data" "$HOME_DIR/projects" "$HOME_DIR/config"
: > "$HOME_DIR/data/secondmates.md"
mkdir -p "$HOME_DIR/projects/billing-wt" "$HOME_DIR/projects/reader-wt" "$HOME_DIR/projects/import-wt"

cat > "$HOME_DIR/data/backlog.md" <<'EOF'
## In flight
- [ ] billing-fix - Ship the billing reconciliation fix (repo: firstmate) (kind: ship) (since 2026-07-09)
- [ ] reader-docs - Land the reader documentation (repo: firstmate) (kind: ship) (since 2026-07-08)
- [ ] import-rework - Stabilize the import pipeline (repo: firstmate) (kind: ship) (since 2026-07-10)

## Queued
- [ ] data-migration - Migrate the historical data blocked-by: import-rework (repo: firstmate) (kind: ship) (since 2026-07-02)
- [ ] rollout-plan - Choose the staged rollout plan (repo: firstmate) (kind: captain) (hold: pick the canary cohort) (hold-kind: captain) (since 2026-07-01)

## Done
- [x] inbox-badge - Fixed the inbox badge count https://github.com/rub-a-dub-dub/firstmate/pull/812 (repo: firstmate) (kind: ship) (merged 2026-07-10)
EOF

PR_BILLING=https://github.com/rub-a-dub-dub/firstmate/pull/901
PR_READER=https://github.com/rub-a-dub-dub/firstmate/pull/902
PR_IMPORT=https://github.com/rub-a-dub-dub/firstmate/pull/903

fm_write_meta "$HOME_DIR/state/billing-fix.meta" \
  "window=firstmate:fm-billing-fix" "worktree=$HOME_DIR/projects/billing-wt" "project=firstmate" \
  "harness=claude" "kind=ship" "mode=no-mistakes" "pr=$PR_BILLING" "pr_head=deadbeefcafe"
fm_write_meta "$HOME_DIR/state/reader-docs.meta" \
  "window=firstmate:fm-reader-docs" "worktree=$HOME_DIR/projects/reader-wt" "project=firstmate" \
  "harness=claude" "kind=ship" "mode=no-mistakes" "pr=$PR_READER" "pr_head=deadbeefcaff"
fm_write_meta "$HOME_DIR/state/import-rework.meta" \
  "window=firstmate:fm-import-rework" "worktree=$HOME_DIR/projects/import-wt" "project=firstmate" \
  "harness=claude" "kind=ship" "mode=no-mistakes" "pr=$PR_IMPORT" "pr_head=deadbeefcb00"

FB=$(fm_fakebin "$WORK")
cat > "$FB/tmux" <<'TM'
#!/usr/bin/env bash
case "${1:-}" in
  display-message) printf '%%1\n' ;;
  list-windows) sed -n 's/^window=[^:]*://p' "${FM_HOME:?}"/state/*.meta 2>/dev/null || true ;;
  capture-pane) printf 'all quiet\n> \n' ;;
esac
exit 0
TM
cat > "$FB/gh" <<'GH'
#!/usr/bin/env bash
echo "gh $*" >> "${NET_LOG:-/dev/null}"
exit 1
GH
cat > "$FB/no-mistakes" <<'NM'
#!/usr/bin/env bash
exit 0
NM
chmod +x "$FB/tmux" "$FB/gh" "$FB/no-mistakes"

arm_state() { "$ROOT/bin/fm-busy-event.sh" apply "$HOME_DIR/state" "$1" "$2" \
    --gen "$("$ROOT/bin/fm-busy-event.sh" arm "$HOME_DIR/state" "$1")" \
    --source claude-hook --event "$([ "$2" = busy ] && echo user-prompt-submit || echo stop)" >/dev/null; }

arm_state billing-fix idle
arm_state reader-docs idle
arm_state import-rework busy
printf 'done: PR %s checks green\n' "$PR_BILLING" > "$HOME_DIR/state/billing-fix.status"
printf 'done: run passed: PR merged\n' > "$HOME_DIR/state/reader-docs.status"
printf 'working: validating the import rewrite\n' > "$HOME_DIR/state/import-rework.status"

# Enable the Slack bridge with a paired owner DM.
cat > "$HOME_DIR/config/slack-bridge.env" <<'EOF'
SLACK_WORKSPACE_ID=T0OWNERWS
SLACK_APP_ID=A0FIRSTMATE
SLACK_OWNER_USER_ID=U0CAPTAIN
SLACK_DM_CHANNEL_ID=D0FIRSTMATEDM
EOF
printf '1\n' > "$HOME_DIR/state/slack/generation"
touch "$HOME_DIR/config/slack-bridge.enabled"

bearings() {
  PATH="$FB:$PATH" FM_HOME="$HOME_DIR" NET_LOG="$WORK/net.log" \
    FM_SLACK_TEST_API="http://127.0.0.1:$PORT" \
    python3 "$ROOT/bin/fm-slack-post.py" bearings
}
calls() { wc -l < "$LOG" | tr -d ' '; }
elapse() { python3 - "$HOME_DIR/state/slack/bearings.json" "$1" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1]); r = json.loads(p.read_text())
r["next_event_check"] = 0
if sys.argv[2] == "periodic":
    r["next_check"] = 0
p.write_text(json.dumps(r))
PY
}

echo "=== step 1: first check creates the Bearings tab on the paired DM ==="
bearings
echo "slack calls: $(calls)"

echo "=== step 2: nothing moved, a check is not even due (debounce + backstop pending) ==="
before=$(calls); bearings; echo "slack calls: $before -> $(calls)"

echo "=== step 3: a task moves state; the debounce floor holds the rewrite back ==="
printf 'done: PR %s checks green\n' "$PR_IMPORT" > "$HOME_DIR/state/import-rework.status"
arm_state import-rework idle
touch "$HOME_DIR/state/slack/bearings-changed"
before=$(calls); bearings; echo "slack calls: $before -> $(calls)"

echo "=== step 4: the 5-minute floor passes; the canvas is rewritten ==="
elapse event
before=$(calls); bearings; echo "slack calls: $before -> $(calls)"

echo "=== step 5: the 30-minute backstop fires with nothing changed; body is not rewritten ==="
elapse periodic
before=$(calls); bearings; echo "slack calls: $before -> $(calls)"

cp "$LOG" "$EV/slack-api-calls.jsonl"
python3 - "$LOG" "$EV" <<'PY'
import json, sys
from pathlib import Path
log, ev = Path(sys.argv[1]), Path(sys.argv[2])
rows = [json.loads(l) for l in log.read_text().splitlines() if l.strip()]
body = None
for row in rows:
    if row["endpoint"] == "canvases.edit":
        body = row["payload"]["changes"][0]["document_content"]["markdown"]
(ev / "bearings-canvas.md").write_text(body or "")
print("\n==== canvas markdown written to the Bearings tab ====\n")
print(body)
PY
kill "$(cat "$WORK/slack.pid")" 2>/dev/null || true
exec 3<&-
