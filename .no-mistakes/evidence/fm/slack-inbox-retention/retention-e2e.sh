#!/usr/bin/env bash
# End-to-end demonstration of Slack 30-day retention through the real
# bin/fm-slack.sh CLI in a throwaway fixture primary home. No Slack network.
set -euo pipefail
ROOT=${1:?repo root}
home=$(mktemp -d /tmp/fm-slack-retention.XXXXXX)
trap 'chmod -R u+rwX "$home" 2>/dev/null || true; rm -rf "$home"' EXIT
export FM_HOME="$home"

mkdir -p "$home/bin" "$home/config"
for f in fm-slack.sh fm-slack-control.py fm-slack-listen.py fm-primary-scope-lib.sh; do
  cp "$ROOT/bin/$f" "$home/bin/"
done
printf '# fixture primary home\n' > "$home/AGENTS.md"
cat > "$home/bin/fm-procevent-slack.sh" <<'ADAPTER'
#!/usr/bin/env bash
set -eu
case "$1" in retire) exit 0 ;; *) exit 1 ;; esac
ADAPTER
chmod 700 "$home/bin/fm-procevent-slack.sh"
git -C "$home" init -q -b main
git -C "$home" -c user.name=f -c user.email=f@x.invalid -c commit.gpgsign=false add AGENTS.md >/dev/null
git -C "$home" -c user.name=f -c user.email=f@x.invalid -c commit.gpgsign=false commit -qm init
printf 'SLACK_WORKSPACE_ID=T123\nSLACK_APP_ID=A123\nSLACK_OWNER_USER_ID=U123\nSLACK_DM_CHANNEL_ID=D123\n' \
  > "$home/config/slack-bridge.env"

# Seed the private inbox exactly as the live listener would: real Inbox.save,
# real image files in state/slack/images, real image notices.
python3 -I - "$ROOT" "$home" <<'PY'
import json, os, runpy, sys, time
from pathlib import Path
root, home = map(Path, sys.argv[1:])
api = runpy.run_path(str(root / "bin/fm-slack-listen.py"))
inbox = api["Inbox"](home, home / "config", home / "state")
pairing = api["Pairing"]("T123", "A123", "U123", "D123")
inbox.prepare()
inbox.generation.write_text("1\n")
inbox.marker.touch()
when = time.time() - 300
os.utime(inbox.marker, (when, when))
inbox.images.mkdir(mode=0o700, exist_ok=True)
png = bytes.fromhex("89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489"
                    "0000000b49444154789c6360000200000500017a5eab3f0000000049454e44ae426082")
def image(name):
    path = inbox.images / name
    path.write_bytes(png)
    path.chmod(0o600)
    return path
def dm(text, attachment=None):
    fields = pairing.message({"type": "message", "user": "U123", "channel": "D123",
                              "channel_type": "im", "text": text,
                              "ts": f"{time.time():.6f}"}, "Ev" + text.replace(" ", ""))[0]
    if attachment:
        fields["attachment_notices"] = [f"[Slack image: {attachment}]"]
    return inbox.save(fields, inbox.enabled(), None)["n"]
plan = {
    "old_read": dm("deploy the hotfix", image("FOLDREAD.png")),
    "recent_read": dm("ship the release", image("FSHARED.png")),
    "unread": dm("look at this when you can", image("FUNREAD.png")),
}
image("FORPHAN.png")
(home / "plan.json").write_text(json.dumps(plan))
PY

plan() { python3 -I -c "import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$home/plan.json" "$1"; }
OLD_READ=$(plan old_read); RECENT_READ=$(plan recent_read); UNREAD=$(plan unread)

echo "### 1. The owner reads two DMs through the bridge"
echo "\$ bin/fm-slack.sh read $OLD_READ"
"$home/bin/fm-slack.sh" read "$OLD_READ" | python3 -I -c 'import json,sys;r=json.load(sys.stdin);print(json.dumps({"n":r["n"],"state":r["state"],"text":r["text"]},indent=2))'
echo "\$ bin/fm-slack.sh read $RECENT_READ"
"$home/bin/fm-slack.sh" read "$RECENT_READ" | python3 -I -c 'import json,sys;r=json.load(sys.stdin);print(json.dumps({"n":r["n"],"state":r["state"],"text":r["text"]},indent=2))'

# Age the first read DM, its image, and one unreferenced image past 30 days.
# FSHARED.png is also 31 days old but is still named by the retained DM $RECENT_READ.
python3 -I - "$home" "$OLD_READ" <<'PY'
import os, sys, time
from pathlib import Path
home = Path(sys.argv[1]); old = time.time() - 31 * 86400
for target in (home / f"state/slack/inbox/{sys.argv[2]}.json",
               home / "state/slack/images/FOLDREAD.png",
               home / "state/slack/images/FORPHAN.png",
               home / "state/slack/images/FSHARED.png"):
    os.utime(target, (old, old))
PY

show() {
  echo "\$ ls -l state/slack/inbox state/slack/images   # age in days"
  python3 -I - "$home" <<'PY'
import os, sys, time
from pathlib import Path
home = Path(sys.argv[1])
for name in ("inbox", "images"):
    directory = home / "state/slack" / name
    print(f"  state/slack/{name}/")
    rows = sorted(directory.iterdir()) if directory.is_dir() else []
    if not rows:
        print("    (empty)")
    for path in rows:
        age = (time.time() - path.stat().st_mtime) / 86400
        print(f"    {path.name:<24} {path.stat().st_size:>5} bytes   {age:5.1f} days old")
PY
}

echo
echo "### 2. State on disk before any cleanup (DM $OLD_READ + 3 images are 31 days old)"
show
echo
echo "### 3. The owner switches the bridge off"
echo "\$ bin/fm-slack.sh disable"
"$home/bin/fm-slack.sh" disable
echo
echo "### 4. State on disk after the switch cleanup"
show
echo "  state/slack/sweep.json: $(cat "$home/state/slack/sweep.json")"
echo
echo "### 5. Status after a clean cleanup (no retention line)"
echo "\$ bin/fm-slack.sh status"
"$home/bin/fm-slack.sh" status
echo
echo "### 6. A cleanup that cannot run is reported, never silent"
echo "\$ chmod 0707 state/slack   # storage the sweep must refuse"
chmod 0707 "$home/state/slack"
echo "\$ bin/fm-slack.sh disable"
"$home/bin/fm-slack.sh" disable
echo "\$ bin/fm-slack.sh status"
"$home/bin/fm-slack.sh" status
chmod 0700 "$home/state/slack"
echo
echo "### 7. The next clean switch clears that warning"
echo "\$ bin/fm-slack.sh disable && bin/fm-slack.sh status"
"$home/bin/fm-slack.sh" disable
"$home/bin/fm-slack.sh" status

echo
echo "### 8. The same cleanup runs hourly while the bridge is on (no switch needed)"
python3 -I - "$ROOT" "$home" <<'PY'
import asyncio, json, os, runpy, subprocess, sys, time
from pathlib import Path
from unittest.mock import patch
root, home = map(Path, sys.argv[1:])
api = runpy.run_path(str(root / "bin/fm-slack-listen.py"))
inbox = api["Inbox"](home, home / "config", home / "state")
pairing = api["Pairing"]("T123", "A123", "U123", "D123")
inbox.marker.touch()                      # the owner switches the bridge back on
when = time.time() - 300
os.utime(inbox.marker, (when, when))
inbox.generation.write_text("2\n")
png = (home / "state/slack/images/FUNREAD.png").read_bytes()
image = home / "state/slack/images/FHOURLY.png"
image.write_bytes(png)
image.chmod(0o600)
fields = pairing.message({"type": "message", "user": "U123", "channel": "D123",
                          "channel_type": "im", "text": "hourly sweep demo",
                          "ts": f"{time.time():.6f}"}, "Evhourly")[0]
fields["attachment_notices"] = [f"[Slack image: {image}]"]
number = inbox.save(fields, inbox.enabled(), None)["n"]
subprocess.run([str(home / "bin/fm-slack.sh"), "read", str(number)],
               stdout=subprocess.DEVNULL, check=True)
record = home / f"state/slack/inbox/{number}.json"
old = time.time() - 31 * 86400
for target in (record, image):
    os.utime(target, (old, old))
print(f"  before: DM {number} read and 31 days old, image FHOURLY.png present"
      f" -> {record.exists()} / {image.exists()}")

async def drive():
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), None, beat=.05)
    bridge.connected = False
    with patch.dict(api["Bridge"].heartbeat.__globals__, RETENTION_SWEEP_INTERVAL=.05):
        beat = asyncio.create_task(bridge.heartbeat())
        try:
            deadline = time.monotonic() + 5
            while (record.exists() or image.exists()) and time.monotonic() < deadline:
                await asyncio.sleep(.05)
            print(f"  after one hourly tick: DM {number} / FHOURLY.png"
                  f" -> {record.exists()} / {image.exists()}")
            print("  state/slack/status.json: " + inbox.status_path.read_text().strip())
            print("$ bin/fm-slack.sh status   # while this listener is alive")
            sys.stdout.flush()
            subprocess.run([str(home / "bin/fm-slack.sh"), "status"], check=True)
        finally:
            beat.cancel()
            await asyncio.gather(beat, return_exceptions=True)

asyncio.run(drive())
PY
