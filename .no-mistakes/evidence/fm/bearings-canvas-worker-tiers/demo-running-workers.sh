#!/usr/bin/env bash
# Manual end-to-end demo: build a Firstmate home with live ships/scouts across
# tiers, run the real Bearings snapshot, and render the real Slack canvas body.
set -eu
ROOT=$1            # firstmate checkout
OUT=$2             # output directory for artifacts
HOME_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-workers-demo.XXXXXX")
mkdir -p "$HOME_DIR"/{state,data,projects/work,config} "$HOME_DIR/fakebin"

cat > "$HOME_DIR/data/backlog.md" <<'MD'
## In flight
- [ ] slack-canvas - Show running worker tiers in the Slack Bearings canvas (repo: firstmate) (kind: ship) (since 2026-12-12)
- [ ] queue-audit - Inspect the dispatch queue for stalled lanes (repo: firstmate) (kind: scout) (since 2026-12-12)
- [ ] reader-fix - Fix the status reader (repo: firstmate) (kind: ship)
- [ ] import-work - Stabilize the nightly import (repo: firstmate) (kind: ship)
- [ ] ledger-backfill - Backfill the reporting ledger (repo: firstmate) (kind: ship)
- [ ] parked-review - Wait on review for the parked lane (repo: firstmate) (kind: ship)
- [ ] codex-done - Finished codex lane (repo: firstmate) (kind: ship)

## Queued
- [ ] next-up - Rotate the signing keys (repo: firstmate) (kind: ship)

## Done
- [x] landed-one - Land the earlier canvas fix (repo: firstmate) (kind: ship) (done 2026-12-11)
MD

meta() {  # <id> <extra lines...>
  local id=$1; shift
  { printf 'window=firstmate:fm-%s\nworktree=%s/projects/work\nproject=firstmate\nmode=local-only\n' \
      "$id" "$HOME_DIR"
    printf '%s\n' "$@"; } > "$HOME_DIR/state/$id.meta"
}
meta slack-canvas    kind=ship  harness=claude tier=3a model=opus   effort=high
meta queue-audit     kind=scout harness=codex  tier=3a model=gpt-6  effort=xhigh
meta reader-fix      kind=ship  harness=codex  tier=3a model=gpt-6  effort=medium
meta import-work     kind=ship  harness=codex
meta ledger-backfill kind=ship  harness=claude tier=4  model=sonnet effort=medium
meta parked-review   kind=ship  harness=claude tier=4  model=opus   effort=high
meta codex-done      kind=ship  harness=codex  tier=3a model=gpt-6  effort=high

printf 'working: wiring the canvas section\n' > "$HOME_DIR/state/slack-canvas.status"
printf 'working: reading the queue\n'          > "$HOME_DIR/state/queue-audit.status"
printf 'working: still editing\n'              > "$HOME_DIR/state/reader-fix.status"
printf 'working: importing\n'                  > "$HOME_DIR/state/import-work.status"
printf 'working: backfilling\n'                > "$HOME_DIR/state/ledger-backfill.status"
printf 'done: shipped PR 42\n'                 > "$HOME_DIR/state/codex-done.status"
# parked-review is parked awaiting review, not running
printf 'pr=42\nhead=deadbeef\nparked_at=%s\n' "$(date +%s)" > "$HOME_DIR/state/parked-review.review-park"

cat > "$HOME_DIR/fakebin/tmux" <<'SH'
#!/bin/sh
case "${1:-}" in
  display-message) printf '%%1\n' ;;
  list-windows) sed -n 's/^window=[^:]*://p' "$FM_HOME"/state/*.meta 2>/dev/null ;;
  capture-pane) printf 'esc to interrupt\n' ;;
esac
exit 0
SH
printf '#!/bin/sh\nexit 0\n' > "$HOME_DIR/fakebin/no-mistakes"
chmod +x "$HOME_DIR/fakebin/tmux" "$HOME_DIR/fakebin/no-mistakes"

# Claude lanes report liveness through the busy-event seam, as the hook does.
for id in slack-canvas ledger-backfill parked-review; do
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$HOME_DIR/state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$HOME_DIR/state" "$id" busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit >/dev/null
done

export PATH="$HOME_DIR/fakebin:$PATH" FM_HOME="$HOME_DIR"
"$ROOT/bin/fm-bearings-snapshot.sh" --json --full-titles --fields workers > "$OUT/bearings-snapshot.json"
python3 -I -c '
import json, sys
sys.path.insert(0, sys.argv[2])
from fm_slack_bearings import render
print(render(json.load(open(sys.argv[1]))))' "$OUT/bearings-snapshot.json" "$ROOT/bin" > "$OUT/bearings-canvas.md"
printf 'home: %s\n' "$HOME_DIR"
