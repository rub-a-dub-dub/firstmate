#!/usr/bin/env python3
"""Owner-visible transcript for the placement rules this branch adds.

Runs the real bin/fm-captain-hold.sh and bin/fm-slack-post.py against a
loopback Slack API in a throwaway paired home, with synthetic coordinates:

  1. a hold that states no placement is refused with a one-line remedy;
  2. --already-posted together with a future --until is refused;
  3. a hold bound to a thread question, then re-deferred, gets one
     postponement note naming the decision in that same thread, and the
     due date asks the question afresh in the same thread.

Usage: slack_placement_rules_demo.py <repo-tree> <out.json>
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

THREAD_ROOT = "1000.000001"
PAIRING = """SLACK_WORKSPACE_ID=TTEST
SLACK_APP_ID=ATEST
SLACK_OWNER_USER_ID=UTEST
SLACK_DM_CHANNEL_ID=DTEST
"""


def fake_slack(calls):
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
    return server


def make_home(root):
    for name in ("data", "state/slack/inbox", "config", "projects", "bin", "fakebin"):
        (root / name).mkdir(parents=True, exist_ok=True)
    (root / ".tasks.toml").write_text(
        'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\ndone_keep = 10\n')
    (root / "data/backlog.md").write_text("## In flight\n\n## Queued\n\n## Done\n")
    (root / "AGENTS.md").write_text("")
    for tool in ("tmux", "treehouse", "no-mistakes", "gh", "gh-axi"):
        shim = root / "fakebin" / tool
        shim.write_text("#!/usr/bin/env bash\nexit 0\n")
        shim.chmod(0o755)
    (root / "config/slack-bridge.enabled").touch()
    (root / "config/slack-bridge.env").write_text(PAIRING)
    (root / "state/slack/generation").write_text("1\n")
    (root / "state/slack/bearings.json").write_text(json.dumps({
        "pairing": dict(line.split("=") for line in PAIRING.splitlines()),
        "next_check": time.time() + 3600, "next_event_check": time.time() + 3600,
    }))
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)


def main():
    tree, out = Path(sys.argv[1]).resolve(), Path(sys.argv[2])
    calls, steps = [], []
    server = fake_slack(calls)
    with tempfile.TemporaryDirectory(prefix="fm-rules-demo-") as temp:
        home = Path(temp) / "home"
        home.mkdir()
        make_home(home)
        base_env = dict(
            os.environ,
            PATH=f"{home / 'fakebin'}:{os.environ['PATH']}",
            FM_HOME=str(home), FM_STATE_OVERRIDE=str(home / "state"),
            FM_DATA_OVERRIDE=str(home / "data"), FM_CONFIG_OVERRIDE=str(home / "config"),
            FM_SLACK_TEST_API=f"http://127.0.0.1:{server.server_port}",
        )

        def hold(*args, now=None):
            env = dict(base_env, FM_CAPTAIN_HOLD_NOW=now) if now else base_env
            done = subprocess.run([str(tree / "bin/fm-captain-hold.sh"), *args],
                                  env=env, capture_output=True, text=True)
            steps.append({"command": "fm-captain-hold.sh " + " ".join(args),
                          "now": now, "exit": done.returncode,
                          "stderr": done.stderr.strip(), "stdout": done.stdout.strip()})
            return done.returncode

        def drain():
            done = subprocess.run([str(tree / "bin/fm-slack-post.py"), "drain"],
                                  env=base_env, capture_output=True, text=True)
            steps.append({"command": "fm-slack-post.py drain", "exit": done.returncode,
                          "stderr": done.stderr.strip(), "stdout": done.stdout.strip()})

        def owner_messages():
            return [{"thread_ts": payload.get("thread_ts"), "text": payload["text"]}
                    for path, payload in calls if path.endswith("chat.postMessage")]

        # 1. No placement at all, in a home whose Slack bridge is on.
        hold("hold", "stow-the-spare-anchor", "--title", "Stow the spare anchor",
             "--repo", "sample", "--reason", "Stow it forward or aft?")
        # 2. A question already in the thread cannot also be deferred to a date.
        hold("hold", "stow-the-spare-anchor", "--title", "Stow the spare anchor",
             "--repo", "sample", "--reason", "Stow it forward or aft?",
             "--until", "2099-02-01", "--slack-thread", THREAD_ROOT, "--already-posted",
             now="2099-01-01T00:00:00Z")
        # 3. Bind the question Firstmate already wrote in the thread, re-defer it,
        #    and let the due date come around.
        hold("hold", "stow-the-spare-anchor", "--title", "Stow the spare anchor",
             "--repo", "sample", "--reason", "Stow it forward or aft?",
             "--slack-thread", THREAD_ROOT, "--already-posted", now="2099-01-01T00:00:00Z")
        drain()
        steps.append({"note": "bound without posting", "owner_messages": owner_messages()})
        hold("hold", "stow-the-spare-anchor", "--repo", "sample",
             "--reason", "Stow it after the refit survey", "--until", "2099-01-04",
             "--slack-thread", THREAD_ROOT, now="2099-01-02T00:00:00Z")
        drain()
        steps.append({"note": "re-deferred", "owner_messages": owner_messages()})
        hold("slack-due", "stow-the-spare-anchor", "2099-01-04")
        drain()
        steps.append({"note": "due date reached", "owner_messages": owner_messages()})
        asks = sorted(
            (json.loads(path.read_text())
             for path in (home / "state/slack/asks").glob("*.json")),
            key=lambda ask: ask.get("ask", ""))
    server.shutdown()
    out.write_text(json.dumps({
        "thread_root": THREAD_ROOT, "steps": steps,
        "owner_messages": [{"thread_ts": payload.get("thread_ts"), "text": payload["text"]}
                           for path, payload in calls if path.endswith("chat.postMessage")],
        "ask_records": [{k: v for k, v in ask.items()
                         if k in ("ask", "state", "thread_ts", "shared_thread", "parts")}
                        for ask in asks],
    }, indent=2) + "\n")
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
