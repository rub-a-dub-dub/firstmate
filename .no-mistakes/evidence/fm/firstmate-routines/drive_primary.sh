#!/usr/bin/env bash
# Start a real Claude firstmate in a lab home whose routine came due while no session was open.
set -eu
EV=$1; LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); echo "$LAB" > /tmp/fm-routines-lab.path
bin/fm-lab-home.sh create "$LAB" >/dev/null; mkdir -p "$LAB/tmux" "$LAB/slackapi" "$LAB/state/slack/inbox"
nohup python3 "$EV/loopback_slack.py" "$LAB/slackapi" >/dev/null 2>&1 & echo $! > "$LAB/slackapi/pid"
until [ -s "$LAB/slackapi/port" ]; do sleep 0.1; done
API=http://127.0.0.1:$(cat "$LAB/slackapi/port")
printf 'SLACK_WORKSPACE_ID=TTEST\nSLACK_APP_ID=ATEST\nSLACK_OWNER_USER_ID=UTEST\nSLACK_DM_CHANNEL_ID=DTEST\n' > "$LAB/config/slack-bridge.env"
echo 1 > "$LAB/state/slack/generation"; : > "$LAB/config/slack-bridge.enabled"
printf 'apples: 3\npears: 0\nplums: 7\n' > "$LAB/data/stock.txt"
python3 - "$LAB" <<'PY'
import json, os, sys, time
from datetime import datetime
lab = sys.argv[1]; due = datetime.fromtimestamp(time.time() - 120).strftime("%H:%M")
p = f"{lab}/config/routines.json"
json.dump([{"id": "stock-check", "title": "Fruit stock check", "what": f"Read {lab}/data/stock.txt and report which fruit has run out.",
  "every": "daily", "at": due, "minutes": 15, "kind": "working"}], open(p, "w"))
os.utime(p, (time.time() - 3600,) * 2)
PY
# The Stop hook arms the watcher only from a plain checkout, so run this revision's files from one in the lab.
mkdir "$LAB/firstmate"; git ls-files -z | tar --null -cf - -T - | tar -xf - -C "$LAB/firstmate"
git -C "$LAB/firstmate" init -q -b main; git -C "$LAB/firstmate" add -A
git -C "$LAB/firstmate" -c user.name=lab -c user.email=lab@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -qm lab
cat > "$LAB/run-primary.sh" <<SH
mkfifo "$LAB/in"; exec 3<>"$LAB/in"
echo '{"type":"user","message":{"role":"user","content":"Good afternoon. Start your session as usual and keep watch."}}' >&3
claude -p --input-format stream-json --output-format stream-json --verbose --allowedTools Bash Read <&3 > "$LAB/stream.jsonl" 2> "$LAB/stream.err"
echo "exit \$?" >> "$LAB/stream.err"; sleep 600
SH
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
 TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab new-session -d -s primary -x 180 -y 50 -c "$LAB/firstmate" -e FM_HOME="$LAB" -e FM_SLACK_TEST_API="$API" -e FM_CHECK_INTERVAL=10 "bash $LAB/run-primary.sh"
echo "$LAB $API"
