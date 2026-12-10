#!/usr/bin/env bash
# The owner's follow-up complaint, reproduced before the fix and verified after:
# a queued DM the bridge accepted (eyes) and then refused (warning) must stop
# wearing the acceptance mark. Drives the real bin/fm-slack-post.py from the
# base commit and from this branch against a loopback Slack API.
# Usage: reaction-swap-before-after.sh <worktree-root> <base-commit>
set -eu
ROOT=$1
BASE=$2
stage=$(mktemp -d "${TMPDIR:-/tmp}/fm-slack-react.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/base"
git -C "$ROOT" show "$BASE:bin/fm-slack-post.py" > "$stage/base/fm-slack-post.py"
cp "$ROOT/bin/fm_slack_format.py" "$ROOT/bin/fm_slack_bearings.py" "$stage/base/"
exec python3 -I - "$ROOT/bin/fm-slack-post.py" "$stage/base/fm-slack-post.py" <<'PY'
import json, os, subprocess, sys, tempfile, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread

target, base = map(Path, sys.argv[1:])
PAIRING = ("SLACK_WORKSPACE_ID='TTEST'\nSLACK_APP_ID='ATEST'\n"
           "SLACK_OWNER_USER_ID='UTEST'\nSLACK_DM_CHANNEL_ID='DTEST'\n")


def trial(helper):
    calls = []

    class FakeSlack(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            calls.append((self.path.rsplit("/", 1)[-1], payload.get("name")))
            raw = json.dumps({"ok": True, "ts": f"2000.{len(calls):06d}", "channel": "DTEST"}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

    server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlack)
    worker = Thread(target=server.serve_forever, daemon=True)
    worker.start()
    with tempfile.TemporaryDirectory(prefix="fm-slack-react-") as temp:
        home = Path(temp)
        state, config = home / "state/slack", home / "config"
        (state / "inbox").mkdir(parents=True)
        config.mkdir()
        (config / "slack-bridge.env").write_text(PAIRING)
        (state / "generation").write_text("1\n")
        (config / "slack-bridge.enabled").touch()
        (state / "bearings.json").write_text(json.dumps({
            "pairing": dict(line.replace("'", "").split("=") for line in PAIRING.splitlines()),
            "next_check": time.time() + 3600, "next_event_check": time.time() + 3600}))
        # DM 80: the bridge queued it while the session was busy, then never ran it.
        (state / "inbox" / "80.json").write_text(json.dumps({
            "n": 80, "generation": 1, "slack_event_id": "Ev80", "slack_ts": "1000.000080",
            "channel": "DTEST", "thread_ts": None, "user": "UTEST", "text": "merge it",
            "saved_at": 1000, "state": "refused", "refuse_reason": "offline-unreported",
            "bound_kind": None, "bound_id": None}))
        env = dict(os.environ, FM_HOME=str(home),
                   FM_SLACK_TEST_API=f"http://127.0.0.1:{server.server_port}")
        for action in ("eyes", "warning"):
            done = subprocess.run([sys.executable, "-sE", str(helper), "react", "80", action],
                                  text=True, capture_output=True, env=env, timeout=30)
            assert done.returncode == 0, done.stderr
    server.shutdown(); server.server_close(); worker.join()
    return calls


def report(label, calls):
    shown = ", ".join(f"{method}({name})" for method, name in calls)
    wearing = []
    for method, name in calls:
        if method == "reactions.add":
            wearing.append(name)
        elif method == "reactions.remove" and name in wearing:
            wearing.remove(name)
    marks = " ".join({"eyes": "\N{EYES}", "warning": "\N{WARNING SIGN}"}.get(n, n) for n in wearing)
    print(f"{label}")
    print(f"  Slack calls : {shown}")
    print(f"  DM 80 ends up wearing: {marks or 'nothing'}")
    return wearing


print("Owner: \"that unreachable thing was fixed, but the emoji reaction wasn't updated\"")
print("Scenario: the bridge accepts a busy-session DM (eyes), then refuses it (warning).\n")
before = report("BEFORE (base commit bin/fm-slack-post.py)", trial(base))
print()
after = report("AFTER  (this branch's bin/fm-slack-post.py)", trial(target))
print()
assert before == ["eyes", "warning"], before
assert after == ["warning"], after
print("Result: before the fix the refused DM still showed the acceptance mark alongside the")
print("        warning; after the fix the warning replaces it, so the DM reads as not run.")
PY
