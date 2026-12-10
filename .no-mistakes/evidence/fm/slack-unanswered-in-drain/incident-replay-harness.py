"""Replay the owner's incident end to end against a given bin/ tree.

Part 1: owner DMs 45 and 46 arrive, the bridge saves them and rings the
doorbell, firstmate acknowledges the wakes without reading, and we watch what
every later `notification check` (bin/fm-wake-drain.sh) shows the agent.
Part 2: the two clearing rules the owner asked for - a check only clears a DM
the session actually collected, and a reply still waiting on a Slack retry is
marked instead of looking unanswered.
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from threading import Thread
import time

BIN = Path(sys.argv[1]).resolve()
PAIRING = "SLACK_WORKSPACE_ID=TTEST\nSLACK_APP_ID=ATEST\nSLACK_OWNER_USER_ID=UTEST\nSLACK_DM_CHANNEL_ID=DTEST\n"
calls = []
fail_next = []


class FakeSlack(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        calls.append((self.path, payload))
        code = 503 if fail_next and fail_next.pop() else 200
        raw = json.dumps({"ok": True, "ts": f"2000.{len(calls):06d}", "channel": "DTEST"}).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlack)
Thread(target=server.serve_forever, daemon=True).start()
temps = []


def new_home():
    """A firstmate main home with the Slack bridge enabled and paired."""
    temp = tempfile.TemporaryDirectory(prefix="fm-slack-evidence-")
    temps.append(temp)
    home = Path(temp.name)
    state = home / "state" / "slack"
    config = home / "config"
    (state / "inbox").mkdir(parents=True)
    config.mkdir()
    (config / "slack-bridge.env").write_text(PAIRING)
    (state / "generation").write_text("1\n")
    (config / "slack-bridge.enabled").touch()
    (state / "bearings.json").write_text(json.dumps({
        "pairing": dict(line.split("=") for line in PAIRING.splitlines()),
        "next_check": time.time() + 3600, "next_event_check": time.time() + 3600}))
    env = dict(os.environ, FM_HOME=str(home),
               FM_SLACK_TEST_BEARINGS_SNAPSHOT=str(home / "bearings-fixture.json"),
               FM_SLACK_TEST_API=f"http://127.0.0.1:{server.server_port}")
    subprocess.run(["git", "-C", str(home), "init", "-q"], check=True, env=env)
    (home / "AGENTS.md").touch()
    (home / "bin").symlink_to(BIN)
    (config / "supervision-host-off").touch()
    return home, env


def dm(home, n, text):
    """What the socket listener persists when the owner DMs the bridge."""
    (home / "state" / "slack" / "inbox" / f"{n}.json").write_text(json.dumps({
        "n": n, "generation": 1, "slack_event_id": f"Ev{n}",
        "slack_ts": f"{time.time() + n / 1e6:.6f}", "channel": "DTEST",
        "thread_ts": None, "user": "UTEST", "text": text, "saved_at": int(time.time()),
        "state": "saved", "refuse_reason": None, "bound_kind": None, "bound_id": None}))


def run(env, script, *args, stdin=""):
    return subprocess.run(["bash", str(BIN / script), *args], input=stdin, text=True,
                          capture_output=True, env=env, timeout=30)


def step(env, title, script, *args, stdin=""):
    proc = run(env, script, *args, stdin=stdin)
    print(f"\n$ bin/{script} {' '.join(args)}" + (f"   # {title}" if title else ""))
    print(proc.stdout.strip() or "(no stdout)")
    if proc.returncode:
        tail = proc.stderr.strip().splitlines()
        print(f"[exit {proc.returncode}] {tail[-1] if tail else ''}")
    return proc


print("################ PART 1: the dropped-DM incident ################")
home, env = new_home()
print("\n=== owner DMs the bridge; the listener saves 45 and 46 and rings the doorbell ===")
dm(home, 45, "Okay for the messages that get dropped - can we fix that?")
dm(home, 46, "The structural change gets me OK.")
run(env, "fm-procevent-slack.sh", "wake", "45")
run(env, "fm-procevent-slack.sh", "wake", "46")
first = step(env, "firstmate checks notifications", "fm-wake-drain.sh")
cutoff, generation = re.search(r"--ack-through (\d+) --recovery-generation (\S+)", first.stderr).groups()
print("\n=== the incident: firstmate acknowledges both wakes WITHOUT reading them ===")
step(env, "", "fm-wake-drain.sh", "--ack-through", cutoff, "--recovery-generation", generation)
step(env, "next notification check - the wake queue is empty now", "fm-wake-drain.sh")
print("\n=== it answers 45 for real: collect, then reply ===")
step(env, "", "fm-slack.sh", "read", "45")
step(env, "", "fm-slack.sh", "post", "reply", "45", stdin="Fixed - the bridge lists them every drain now.")
step(env, "45 is answered and gone; 46 is still owed", "fm-wake-drain.sh")
print("\n=== 46 needs no reply: collect it, then record the check ===")
step(env, "", "fm-slack.sh", "read", "46")
step(env, "", "fm-slack.sh", "react", "46", "check")
step(env, "nothing left unanswered", "fm-wake-drain.sh")

print("\n\n################ PART 2: what may and may not clear an entry ################")
home, env = new_home()
dm(home, 47, "Long one - please read it all before you answer.")
dm(home, 48, "And can you confirm the retry path?")
print("\n=== a check on a DM the session never collected must not clear it ===")
step(env, "", "fm-slack.sh", "react", "47", "check")
step(env, "47 still listed as saved despite the check", "fm-wake-drain.sh")
step(env, "firstmate actually collects it", "fm-slack.sh", "read", "47")
step(env, "now the check counts", "fm-wake-drain.sh")
print("\n=== a reply queued on a Slack retry is marked, not shown as unanswered ===")
step(env, "", "fm-slack.sh", "read", "48")
fail_next.append(True)
step(env, "Slack answers 503, so the reply is spooled", "fm-slack.sh", "post", "reply", "48",
     stdin="Confirmed.")
step(env, "48 is marked 'reply queued'", "fm-wake-drain.sh")
print("\n=== disabling the bridge removes the section entirely ===")
(home / "config" / "slack-bridge.enabled").unlink()
step(env, "", "fm-wake-drain.sh")
for temp in temps:
    temp.cleanup()
