#!/usr/bin/env python3
"""Reproduce the fm-slack-listener failure outside the suite.

Sequence taken from tests/fm-slack-listener.test.sh lane C as the branch
extends it: two holds bind questions already present in a DM thread with
`ask open --already-posted`, one is closed, and then an unrelated
`/fm` slash command asks the poster for its one-shot root message.

Usage: repro_slash_root_after_already_posted.py <poster-path>
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread

PAIRING = """SLACK_WORKSPACE_ID=TTEST
SLACK_APP_ID=ATEST
SLACK_OWNER_USER_ID=UTEST
SLACK_DM_CHANNEL_ID=DTEST
"""


def main():
    poster = Path(sys.argv[1]).resolve()
    calls = []

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            calls.append((self.path, payload))
            body = json.dumps({"ok": True, "ts": f"2000.{len(calls):06d}", "channel": "DTEST"}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(prefix="fm-repro-") as temp:
        home = Path(temp)
        state = home / "state" / "slack"
        (state / "inbox").mkdir(parents=True)
        (home / "config").mkdir()
        (home / "config" / "slack-bridge.env").write_text(PAIRING)
        (home / "config" / "slack-bridge.enabled").touch()
        (state / "generation").write_text("1\n")
        (state / "bearings.json").write_text(json.dumps({
            "pairing": dict(line.split("=") for line in PAIRING.splitlines()),
            "next_check": time.time() + 3600, "next_event_check": time.time() + 3600,
        }))
        env = dict(os.environ, FM_HOME=str(home),
                   FM_SLACK_TEST_API=f"http://127.0.0.1:{server.server_port}")

        def run(*args):
            done = subprocess.run([sys.executable, "-sE", str(poster), *args],
                                  capture_output=True, text=True, env=env)
            print(f"$ fm-slack-post.py {' '.join(args)}\n  exit={done.returncode}"
                  f"{chr(10) + '  ' + done.stdout.strip() if done.stdout.strip() else ''}"
                  f"{chr(10) + '  ' + done.stderr.strip() if done.stderr.strip() else ''}")
            return done.returncode

        root = "1000.000001"
        for key in ("hold:route/1", "hold:date/1"):
            run("ask", "open", key, "--slack-thread", root, "--already-posted")
        run("ask", "close", "hold:route/1")
        for path in sorted((state / "asks").glob("*.json")):
            print("  ask record:", json.dumps(json.loads(path.read_text()), sort_keys=True))
        code = run("slash-root", "1", "DTEST")
    server.shutdown()
    print("\nslash-root exit:", code)
    return 0 if code == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
