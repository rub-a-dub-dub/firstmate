#!/usr/bin/env python3
"""Manual end-to-end walkthrough: Claude Code status-line JSON -> owner Slack DM.

Drives the real bin/fm-claude-context.sh status-line wrapper (ancestry-gated,
session-lock-gated) with the vendor status-line payload shape, then runs the
real listener drain against a loopback Slack API, and prints every
chat.postMessage body the owner's DM channel would receive.
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from threading import Thread
import time

ROOT = Path(sys.argv[1]).resolve()
WRAPPER = ROOT / "bin" / "fm-claude-context.sh"
PAIRING = """SLACK_WORKSPACE_ID=TTEST
SLACK_APP_ID=ATEST
SLACK_OWNER_USER_ID=UTEST
SLACK_DM_CHANNEL_ID=DTEST
"""
posts = []


class FakeSlack(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/api/chat.postMessage":
            posts.append(payload)
        raw = json.dumps({"ok": True, "ts": f"2000.{len(posts):06d}",
                          "channel": "DTEST"}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlack)
Thread(target=server.serve_forever, daemon=True).start()

temp = tempfile.TemporaryDirectory(prefix="fm-context-evidence-")
home = Path(temp.name)
state = home / "state" / "slack"
(home / "config").mkdir()
(state / "inbox").mkdir(parents=True)
(home / "bin").mkdir()
(home / "AGENTS.md").touch()
(home / "config" / "slack-bridge.env").write_text(PAIRING)
(home / "config" / "slack-bridge.enabled").touch()
(state / "generation").write_text("1\n")
(state / "bearings.json").write_text(json.dumps({
    "pairing": dict(line.split("=") for line in PAIRING.splitlines()),
    "next_check": time.time() + 3600, "next_event_check": time.time() + 3600,
}))
(home / "claude").symlink_to(shutil.which("bash"))
subprocess.run(["git", "init", "-q", str(home)], check=True)
env = dict(os.environ, FM_HOME=str(home),
           FM_SLACK_TEST_API=f"http://127.0.0.1:{server.server_port}")


def status_line(percent, session="fm-session-1"):
    """One Claude Code status-line render, as the owner's own TUI issues it."""
    epoch_path = state / "claude-context.epoch"
    epoch = epoch_path.read_text().strip() if epoch_path.exists() else ""
    body = json.dumps({
        "hook_event_name": "Status", "session_id": session,
        "model": {"display_name": "Opus"},
        "context_window": {"used_percentage": percent},
    })
    # Named "claude" so the wrapper's harness-ancestry check passes, holding the
    # Firstmate session lock the way the owner's primary session does.
    rendered = subprocess.run(
        [str(home / "claude"), "-c",
         'printf "%s\\n" "$$" > "$FM_HOME/state/.lock"; "$@"; exit $?', "fixture",
         "bash", str(WRAPPER), "--", "jq", "-r",
         '"ctx \\(.context_window.used_percentage)%"'],
        input=body, text=True, capture_output=True, env=env, check=True)
    print(f"  status line renders: {rendered.stdout.strip()}")
    _ = epoch


def post_compact(session="fm-session-1"):
    """The PostCompact hook entry, run as a child of the same TUI process."""
    subprocess.run(
        [str(home / "claude"), "-c",
         'printf "%s\\n" "$$" > "$FM_HOME/state/.lock"; "$@"; exit $?', "fixture",
         "bash", str(WRAPPER), "--reset"],
        check=True, env=env, text=True, capture_output=True,
        input=json.dumps({"hook_event_name": "PostCompact", "session_id": session,
                          "compact_summary": "..."}))


def drain(label):
    before = len(posts)
    subprocess.run([sys.executable, str(ROOT / "bin" / "fm-slack-post.py"), "drain"],
                   check=True, env=env, capture_output=True, text=True)
    new = posts[before:]
    if not new:
        print(f"  [{label}] listener drain: no DM")
    for payload in new:
        print(f"  [{label}] Slack chat.postMessage -> {json.dumps(payload)}")


print("configured watermarks: default (90, 95, 98, 99)")
print()
print("== context fills up during a session ==")
for percent in (42.0, 85.4, 89.9, 90.2, 93.0, 95.0, 97.4, 98.1, 99.3):
    print(f"- context_window.used_percentage = {percent}")
    status_line(percent)
    drain(f"{percent}%")

print()
print("== /compact runs: PostCompact hook resets the watermarks ==")
post_compact()
print("- context_window.used_percentage = 14.5 (post-compaction)")
status_line(14.5)
drain("14.5%")
print("- context fills again to 90.4")
status_line(90.4)
drain("90.4%")

print()
print("== a status-line sample still in flight when /compact lands ==")
print("   (the owner must not get a '99%' DM moments after the context dropped)")
stale_epoch = (state / "claude-context.epoch").read_text().strip()
status_line(99.1)
drain("99.1%")
post_compact()
print("- the pre-compaction 99.1% sample finally reaches the recorder")
subprocess.run([sys.executable, str(ROOT / "bin" / "fm-slack-post.py"), "context-sample",
                "--epoch", stale_epoch, str(home)], check=True, env=env, text=True,
               input=json.dumps({"hook_event_name": "Status", "session_id": "fm-session-1",
                                 "context_window": {"used_percentage": 99.1}}))
drain("stale 99.1%")
print("- an honest post-compaction sample at 91.2%")
status_line(91.2)
drain("91.2%")

print()
print("== every DM the owner received, in order ==")
for payload in posts:
    print(f"  DM to {payload['channel']}: {payload['text']!r}"
          f"  (thread_ts={payload.get('thread_ts', '<none: standalone>')})")
server.shutdown()
temp.cleanup()
