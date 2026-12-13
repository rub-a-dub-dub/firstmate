#!/usr/bin/env bash
# End-to-end reproduction of the reported duplication, run against the real
# bin/ binaries and a loopback Slack API, before and after the fix.
#
#   usage: slack_thread_placement_e2e.sh <repo-root> <label> <out-dir>
#
# Scenario (the owner's own): Firstmate answered the owner in DM thread
# 1797131686.646359 with three decisions and registers two of them as captain
# holds. Every chat.postMessage the Slack bridge would send is captured.
set -u
ROOT=$1 LABEL=$2 OUT=$3
THREAD=1797131686.646359
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-evidence-$LABEL-XXXXXX")
trap 'rm -rf "$WORK"' EXIT

CALLS="$WORK/calls.jsonl"
: > "$CALLS"
python3 -I - "$CALLS" "$WORK/port" <<'PY' &
import json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
calls, portfile = sys.argv[1], sys.argv[2]
n = 0
class Fake(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        global n
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        n += 1
        with open(calls, "a") as fh:
            fh.write(json.dumps({"path": self.path, "payload": payload}) + "\n")
        body = json.dumps({"ok": True, "ts": f"2000.{n:06d}", "channel": "DTEST"}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
server = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
with open(portfile, "w") as fh:
    fh.write(str(server.server_port))
server.serve_forever()
PY
API_PID=$!
trap 'kill $API_PID 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 1 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
API="http://127.0.0.1:$(cat "$WORK/port")"

HOME_DIR="$WORK/home"
mkdir -p "$HOME_DIR"/{data,state/slack,config,projects,fakebin,bin}
printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\ndone_keep = 10\n' > "$HOME_DIR/.tasks.toml"
printf '## In flight\n\n## Queued\n\n## Done\n' > "$HOME_DIR/data/backlog.md"
for tool in tmux treehouse no-mistakes gh gh-axi; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$HOME_DIR/fakebin/$tool"; chmod +x "$HOME_DIR/fakebin/$tool"
done
git -C "$HOME_DIR" init -q
: > "$HOME_DIR/AGENTS.md"
: > "$HOME_DIR/config/slack-bridge.enabled"
printf '1\n' > "$HOME_DIR/state/slack/generation"
cat > "$HOME_DIR/config/slack-bridge.env" <<'ENV'
SLACK_WORKSPACE_ID=TTEST
SLACK_APP_ID=ATEST
SLACK_OWNER_USER_ID=UTEST
SLACK_DM_CHANNEL_ID=D0CQCKRL2JJ
ENV
mkdir -p "$HOME_DIR/state/slack/inbox"
# No Bearings check is due during the run.
python3 -I -c 'import json,sys,time; p=sys.argv[1]; pairing=dict(l.split("=") for l in open(sys.argv[2]).read().splitlines()); open(p,"w").write(json.dumps({"pairing":pairing,"next_check":time.time()+3600,"next_event_check":time.time()+3600}))' \
  "$HOME_DIR/state/slack/bearings.json" "$HOME_DIR/config/slack-bridge.env"

hold() {  # <args...>  -> prints the captain-hold CLI result
  PATH="$HOME_DIR/fakebin:$PATH" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SLACK_TEST_API="$API" "$ROOT/bin/fm-captain-hold.sh" hold "$@" 2>&1
}
drain() {
  FM_HOME="$HOME_DIR" FM_SLACK_TEST_API="$API" python3 "$ROOT/bin/fm-slack-post.py" drain >/dev/null 2>&1
}

say() { printf '%s\n' "$*" >> "$OUT/transcript.txt"; }
mkdir -p "$OUT"
: > "$OUT/transcript.txt"
say "=============================================================="
say " $LABEL"
say " Slack DM channel D0CQCKRL2JJ, owner thread root $THREAD"
say " Firstmate already answered the owner IN THAT THREAD with three"
say " decisions, and now registers two of them as captain holds."
say "=============================================================="
say ""

if [ "$LABEL" = BEFORE ]; then
  say '$ fm-captain-hold.sh hold sri-682-home-mail-table --reason "Which table for the home mail?"'
  say "$(hold sri-682-home-mail-table --title "Home mail table" --repo sample \
      --reason "Which table should the home mail land on?")"
  say '$ fm-captain-hold.sh hold refine-build-batch-dec12 --reason "Refine or batch the Dec 12 build?"'
  say "$(hold refine-build-batch-dec12 --title "Dec 12 build" --repo sample \
      --reason "Refine the build or batch it?")"
else
  say "# 1. A question that is ALREADY in the thread binds, it is not restated."
  say "\$ fm-captain-hold.sh hold sri-682-home-mail-table --reason ... --slack-thread $THREAD --already-posted"
  say "$(hold sri-682-home-mail-table --title "Home mail table" --repo sample \
      --reason "Which table should the home mail land on?" --slack-thread "$THREAD" --already-posted)"
  say "\$ fm-captain-hold.sh hold refine-build-batch-dec12 --reason ... --slack-thread $THREAD --already-posted"
  say "$(hold refine-build-batch-dec12 --title "Dec 12 build" --repo sample \
      --reason "Refine the build or batch it?" --slack-thread "$THREAD" --already-posted)"
  say ""
  say "# 2. A NEW question from that conversation is asked as a reply in the thread."
  say "\$ fm-captain-hold.sh hold berth-choice-dec12 --reason ... --slack-thread $THREAD"
  say "$(hold berth-choice-dec12 --title "Berth choice" --repo sample \
      --reason "East or west berth?" --slack-thread "$THREAD")"
  say ""
  say "# 3. Placement is never inferred: a hold that states none is refused."
  say '$ fm-captain-hold.sh hold unplaced-decision --reason "East or west?"'
  out=$(hold unplaced-decision --title "Unplaced" --repo sample --reason "East or west?"); rc=$?
  say "$out"
  say "  (exit status $rc)"
  say ""
  say "# 4. A deferred hold cannot adopt a question the owner is never asked again."
  say '$ FM_CAPTAIN_HOLD_NOW=2099-01-01... hold deferred-posted --until 2099-02-01 --slack-thread ... --already-posted'
  say "$(FM_CAPTAIN_HOLD_NOW=2099-01-01T00:00:00Z hold deferred-posted --title "Deferred" --repo sample \
      --reason "Later?" --until 2099-02-01 --slack-thread "$THREAD" --already-posted)"
fi

drain
say ""
say "--------------------------------------------------------------"
say " What Slack actually received (every chat.postMessage sent):"
say "--------------------------------------------------------------"
python3 -I - "$CALLS" >> "$OUT/transcript.txt" <<'PY'
import json, sys
posts = []
for line in open(sys.argv[1]):
    call = json.loads(line)
    if call["path"].endswith("chat.postMessage"):
        posts.append(call["payload"])
if not posts:
    print("  (no DM posted - nothing was duplicated)")
for i, post in enumerate(posts, 1):
    where = f"REPLY in thread {post['thread_ts']}" if post.get("thread_ts") else "NEW TOP-LEVEL DM"
    print(f"  [{i}] {where}")
    print(f"      channel: {post['channel']}")
    for row in post["text"].splitlines():
        print(f"      | {row}")
print()
print(f"  top-level DMs: {sum(1 for p in posts if not p.get('thread_ts'))}"
      f"   thread replies: {sum(1 for p in posts if p.get('thread_ts'))}")
PY
cat "$OUT/transcript.txt"
