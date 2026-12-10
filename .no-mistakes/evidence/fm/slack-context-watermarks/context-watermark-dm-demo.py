#!/usr/bin/env python3
"""End-to-end demo of the Slack context-watermark DMs.

Drives the REAL bin/fm-claude-context.sh status-line wrapper (under a fake
"claude" harness process that owns the Firstmate session lock, exactly as the
installed statusLine command runs) with the status-line JSON Claude Code emits,
then runs the REAL listener drain against a loopback Slack API and prints every
chat.postMessage the owner's DM would receive.

usage: context-watermark-dm-demo.py <firstmate-repo-root>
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
HELPER = ROOT / "bin" / "fm-slack-post.py"
WRAPPER = ROOT / "bin" / "fm-claude-context.sh"
PAIRING = """SLACK_WORKSPACE_ID='TTEST'
SLACK_APP_ID='ATEST'
SLACK_OWNER_USER_ID='UOWNER'
SLACK_DM_CHANNEL_ID='DOWNER'
"""
posts = []


class FakeSlack(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/api/chat.postMessage":
            posts.append(payload)
        raw = json.dumps({"ok": True, "ts": f"2000.{len(posts):06d}",
                          "channel": payload.get("channel", "DOWNER")}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


temp = tempfile.mkdtemp(prefix="fm-context-dm-demo-")
home = Path(temp) / "firstmate"
state = home / "state" / "slack"
(home / "bin").mkdir(parents=True)
(home / "config").mkdir()
(state / "inbox").mkdir(parents=True)
(home / "AGENTS.md").touch()
subprocess.run(["git", "init", "-q", str(home)], check=True)
(home / "claude").symlink_to(shutil.which("bash"))
(home / "config" / "slack-bridge.env").write_text(PAIRING)
(home / "config" / "slack-bridge.enabled").touch()
(state / "generation").write_text("1\n")
(state / "bearings.json").write_text(json.dumps({
    "pairing": dict(l.replace("'", "").split("=") for l in PAIRING.splitlines()),
    "next_check": time.time() + 3600, "next_event_check": time.time() + 3600}))

server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlack)
Thread(target=server.serve_forever, daemon=True).start()
env = dict(os.environ, FM_HOME=str(home),
           FM_SLACK_TEST_API=f"http://127.0.0.1:{server.server_port}")

SESSION = "01998d40-ctx-demo-session-a"


def status_line_plain(percent, label=""):
    sample = json.dumps({
        "hook_event_name": "Status", "session_id": SESSION,
        "model": {"id": "claude-opus-5", "display_name": "Opus 5"},
        "workspace": {"current_dir": str(home), "project_dir": str(home)},
        "context_window": {"used_percentage": percent},
    })
    chain = ("jq -r '\"\\(.model.display_name) | ctx \\(.context_window.used_percentage)%\"'")
    result = subprocess.run(
        [str(home / "claude"), "-c",
         'printf "%s\\n" "$$" > "$FM_HOME/state/.lock"; "$@"; exit $?', "claude",
         str(WRAPPER), "--", "sh", "-c", chain],
        env=env, input=sample, text=True, capture_output=True, timeout=20)
    print(f"  Claude Code status line @ {str(percent)+'%':>7} {label:<24}"
          f"-> TUI shows: {result.stdout.strip()!r}")
    assert result.returncode == 0, result.stderr


def post_compact():
    """The PostCompact hook .claude/settings.json installs."""
    payload = json.dumps({"hook_event_name": "PostCompact", "session_id": SESSION,
                          "trigger": "auto", "compact_summary": "<summary text>"})
    result = subprocess.run(
        [str(home / "claude"), "-c",
         'printf "%s\\n" "$$" > "$FM_HOME/state/.lock"; "$@"; exit $?', "claude",
         str(WRAPPER), "--reset"],
        env=env, input=payload, text=True, capture_output=True, timeout=20)
    assert result.returncode == 0, result.stderr
    print("  /compact completed -> PostCompact hook ran fm-claude-context.sh --reset")


def drain(label):
    before = len(posts)
    r = subprocess.run([sys.executable, str(HELPER), "drain"], env=env,
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    new = posts[before:]
    if not new:
        print(f"  listener drain ({label}): no DM sent")
    for p in new:
        print(f"  listener drain ({label}): DM -> channel {p['channel']} "
              f"(thread_ts={p.get('thread_ts', 'none')}): {p['text']!r}")


print("=" * 78)
print("Slack bridge context watermarks - end-to-end owner-visible behaviour")
print("=" * 78)
print(f"configured watermarks: default (no config file) = 90, 95, 98, 99")
print(f"owner DM channel     : DOWNER")
print()
print("-- the session fills up ------------------------------------------------")
for percent, note in [(42.0, ""), (88.4, "below first watermark"),
                      (90.0, "crosses 90"), (92.7, "no new watermark"),
                      (95.2, "crosses 95"), (97.9, "no new watermark"),
                      (98.0, "crosses 98"), (99.6, "crosses 99"),
                      (99.9, "already fired")]:
    status_line_plain(percent, note)
    drain("owner's Slack DM")
print()
print("-- the session compacts ------------------------------------------------")
post_compact()
drain("after compaction")
print()
print("-- it fills up again, watermarks re-arm --------------------------------")
for percent, note in [(18.3, "fresh context"), (91.0, "crosses 90 again"),
                      (95.5, "crosses 95 again")]:
    status_line_plain(percent, note)
    drain("owner's Slack DM")
print()
print("-- a single sample that jumps past several watermarks ------------------")
post_compact()
status_line_plain(12.0, "fresh context")
drain("owner's Slack DM")
status_line_plain(99.4, "jumps 90, 95, 98 and 99 at once")
drain("owner's Slack DM")
status_line_plain(99.8, "nothing left armed")
drain("owner's Slack DM")
print()
print("-- what the owner received --------------------------------------------")
for i, p in enumerate(posts, 1):
    print(f"  {i}. {p['text']}")
print()
print(f"total DMs: {len(posts)}  (one per watermark crossing, re-armed by /compact)")
print("durable record:", json.dumps(json.loads((state / "claude-context.json").read_text())))
server.shutdown()
shutil.rmtree(temp, ignore_errors=True)
