#!/usr/bin/env python3
"""Drive the real captain-hold -> Slack ask path against a loopback Slack API.

The scenario is the one the branch exists to fix, with synthetic coordinates:
Firstmate has already answered the owner inside a paired-DM thread
(root 1000.000001) and now registers two of the decisions from that reply as
captain holds. The script records every chat.postMessage the product actually
emits for those holds, so the owner-visible placement is observable.

Usage: slack_thread_placement_demo.py <repo-tree> <label> <out.json>
  <repo-tree>  a checkout to run bin/ from (branch tree, or the base tree)
  <label>      "base" (no placement flags exist yet) or "branch"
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
# The two decisions Firstmate's thread reply raised. The first one's question is
# already written in that thread; the second still has to be asked.
HOLDS = [
    ("pick-crew-roster", "Pick the crew roster", "Keep the current roster or swap in the relief crew?"),
    ("refine-route-plan", "Refine the route plan", "Refine the route plan now or after the survey?"),
]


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
    """The paired primary home the Slack hold fixtures use."""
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
    tree, label, out = Path(sys.argv[1]).resolve(), sys.argv[2], Path(sys.argv[3])
    calls = []
    server = fake_slack(calls)
    port = server.server_port
    with tempfile.TemporaryDirectory(prefix="fm-slack-demo-") as temp:
        home = Path(temp) / "home"
        home.mkdir()
        make_home(home)
        env = dict(
            os.environ,
            PATH=f"{home / 'fakebin'}:{os.environ['PATH']}",
            FM_HOME=str(home), FM_STATE_OVERRIDE=str(home / "state"),
            FM_DATA_OVERRIDE=str(home / "data"), FM_CONFIG_OVERRIDE=str(home / "config"),
            FM_SLACK_TEST_API=f"http://127.0.0.1:{port}",
        )
        transcript = []
        for task, title, reason in HOLDS:
            command = [str(tree / "bin/fm-captain-hold.sh"), "hold", task,
                       "--title", title, "--repo", "sample", "--reason", reason]
            if label == "branch":
                command += ["--slack-thread", THREAD_ROOT]
                # The first decision's question is already in that thread.
                if task == HOLDS[0][0]:
                    command += ["--already-posted"]
            done = subprocess.run(command, env=env, capture_output=True, text=True)
            transcript.append({"command": " ".join(command[1:]), "exit": done.returncode,
                               "stderr": done.stderr.strip()})
        drain = subprocess.run([str(tree / "bin/fm-slack-post.py"), "drain"],
                               env=env, capture_output=True, text=True)
        transcript.append({"command": "fm-slack-post.py drain", "exit": drain.returncode,
                           "stderr": drain.stderr.strip()})
        asks = sorted(
            (json.loads(path.read_text())
             for path in (home / "state/slack/asks").glob("*.json")),
            key=lambda ask: ask.get("ask", ""),
        ) if (home / "state/slack/asks").is_dir() else []
    server.shutdown()
    posts = [payload for path, payload in calls if path.endswith("chat.postMessage")]
    out.write_text(json.dumps({
        "label": label, "thread_root": THREAD_ROOT, "transcript": transcript,
        "owner_messages": [
            {"channel": post["channel"], "thread_ts": post.get("thread_ts"), "text": post["text"]}
            for post in posts
        ],
        "ask_records": [{k: v for k, v in ask.items() if k in
                         ("ask", "state", "thread_ts", "shared_thread")} for ask in asks],
    }, indent=2) + "\n")
    print(f"{label}: {len(posts)} owner message(s) -> {out}")


if __name__ == "__main__":
    main()
