"""End-to-end walkthrough of a suggested-reply offer in the Slack bridge.

Drives the real bin/fm-slack.sh posting path and the real listener bridge
against a loopback fake of the Slack Web API, so every payload captured here
is the payload the owner's Slack client would have rendered. No credentials.

Usage: python3 -I suggested_reply_walkthrough.py <repo-root> <work-dir> <out-dir>
"""
import asyncio
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread

root, work, out = map(Path, sys.argv[1:4])
out.mkdir(parents=True, exist_ok=True)
transcript = []


def say(line=""):
    print(line)
    transcript.append(line)


listener_path = root / "bin/fm-slack-listen.py"
switch = root / "bin/fm-slack.sh"
api = runpy.run_path(str(listener_path))

home = work / "home"
config, state = home / "config", home / "state"
for path in (home, config, state):
    path.mkdir(parents=True, exist_ok=True)
    path.chmod(0o700)

# fm-slack.sh serves only a primary home: a non-worktree checkout with bin/
# and AGENTS.md. Give the fixture home that shape so the real switch runs.
(home / "AGENTS.md").touch()
(home / "bin").mkdir(exist_ok=True)
subprocess.run(["git", "init", "-q"], cwd=home, check=True, capture_output=True)

inbox = api["Inbox"](home, config, state)
pairing = api["Pairing"]("T0SHIPYARD", "A0FIRSTMATE", "U0OWNER", "D0DIRECT")
inbox.pair_path.write_text(
    "SLACK_WORKSPACE_ID=T0SHIPYARD\nSLACK_APP_ID=A0FIRSTMATE\n"
    "SLACK_OWNER_USER_ID=U0OWNER\nSLACK_DM_CHANNEL_ID=D0DIRECT\n"
)
inbox.prepare()
inbox.generation.write_text("1\n")
inbox.marker.touch()
enabled_at = time.time() - 300
os.utime(inbox.marker, (enabled_at, enabled_at))
enable = inbox.enabled()

calls = []
posts = []


class FakeSlack(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        calls.append((self.path, payload))
        body = {"ok": True, "ts": f"{time.time():.6f}", "channel": pairing.dm,
                "message_ts": f"{time.time():.6f}"}
        if self.path == "/api/chat.postMessage":
            posts.append((payload, body["ts"]))
        raw = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlack)
Thread(target=server.serve_forever, daemon=True).start()
env = {**os.environ, "FM_HOME": str(home), "FM_STATE_OVERRIDE": str(state),
       "FM_CONFIG_OVERRIDE": str(config),
       "FM_SLACK_TEST_API": f"http://127.0.0.1:{server.server_port}"}
(inbox.root / "bearings.json").write_text(json.dumps({
    "pairing": pairing.fields(), "next_check": time.time() + 3600,
    "next_event_check": time.time() + 3600,
}))


def shell(*args, body=""):
    done = subprocess.run([str(switch), *[str(arg) for arg in args]], input=body, text=True,
                          capture_output=True, env=env, timeout=30)
    return done


def session(*args, body="", expect=0):
    done = shell(*args, body=body)
    assert done.returncode == expect, (args, done.returncode, done.stderr)
    return done


wakes = []
drains = []


async def dispatch(script, *args, body=None):
    if script == "fm-inbox.sh" and args == ("ready",):
        return json.dumps({"schema": "fm-primary-ready.v1", "lock": {"state": "held"},
                           "can_receive": True}).encode()
    if script == "fm-procevent-slack.sh":
        wakes.append(args)
        return b""
    if script == "fm-slack-post.py":
        # The listener drains the posting queue on its own heartbeat.
        done = subprocess.run([sys.executable, "-sE", str(root / "bin/fm-slack-post.py"), *args],
                              text=True, capture_output=True, env=env, timeout=30)
        drains.append((args, done.returncode, done.stderr.strip()))
        return b""
    if script == "fm-slack.sh":
        done = shell(*args, body=body or "")
        assert done.returncode == 0, done.stderr
        return b""
    return b""


class Socket:
    def __init__(self):
        self.acks = []

    async def send(self, frame):
        self.acks.append(json.loads(frame))


def dm(text, **fields):
    return {"type": "message", "user": pairing.owner, "channel": pairing.dm,
            "channel_type": "im", "text": text, "ts": f"{time.time():.6f}", **fields}


def envelope(name, event):
    return {"type": "events_api", "envelope_id": name,
            "payload": {"type": "event_callback", "event_id": "Ev" + name,
                        "team_id": pairing.workspace, "api_app_id": pairing.app, "event": event}}


def click_envelope(name, post, posted, button):
    block = post["blocks"][-1]
    return {"type": "interactive", "envelope_id": name,
            "payload": {"type": "block_actions", "api_app_id": pairing.app,
                         "team": {"id": pairing.workspace},
                         "user": {"id": pairing.owner, "team_id": pairing.workspace},
                         "channel": {"id": pairing.dm},
                         "container": {"type": "message", "message_ts": posted,
                                       "channel_id": pairing.dm},
                         "message": {"ts": posted, "text": post["text"]},
                         "actions": [{**button, "block_id": block["block_id"],
                                      "action_ts": f"{time.time():.6f}"}]}}


def written(name, payload):
    path = out / name
    path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n")
    return path


async def walkthrough():
    socket = Socket()
    queue = asyncio.Queue()
    bridge = api["Bridge"](inbox, pairing, enable, None, dispatch)

    say("# 1. Owner DMs the bot")
    await bridge.admit(socket, envelope("ask", dm("should I merge 66?")), queue)
    asked = await queue.get()
    await bridge.deliver(inbox.get(asked["n"]))
    collected = json.loads(session("read", asked["n"]).stdout)
    say(f"   session collected Slack DM {asked['n']}: {collected['text']!r}")

    say()
    say("# 2. Firstmate answers and attaches the exact replies it proposes")
    command = ["post", "reply", str(asked["n"]),
               "--suggest-reply", "merge 66",
               "--suggest-reply", "hold off until Monday",
               "--confirm-reply", "pay invoice 7"]
    body = ("Yes - 66 is green and reviewed, so I would merge it.\n"
            'Reply "merge 66" and I will do it; "hold off until Monday" if you would rather wait. '
            'Paying invoice 7 is the other thing waiting on you.')
    say("   $ bin/fm-slack.sh " + " ".join(f'"{arg}"' if " " in arg else arg for arg in command))
    session(*command, body=body)
    offer_post, posted_ts = posts[-1]
    say(f"   Slack chat.postMessage -> {written('01-offer-chat.postMessage.json', offer_post).name}")
    buttons = offer_post["blocks"][-1]["elements"]
    say("   buttons rendered under the message text: "
        + ", ".join(f"[{item['text']['text']}]" + ("(confirm)" if "confirm" in item else "")
                    for item in buttons))
    say(f"   thread_ts {offer_post['thread_ts']} - the offer lands in the owner's own thread")

    say()
    say("# 3. Owner clicks [merge 66]; the click arrives over Socket Mode")
    await bridge.admit(socket, click_envelope("click", offer_post, posted_ts, buttons[0]), queue)
    say(f"   bridge acked the interaction envelope: {socket.acks[-1]}")
    clicked = await queue.get()
    say("   queued turn: " + json.dumps({key: clicked[key] for key in
                                         ("n", "text", "source", "thread_ts", "state")}))
    await bridge.deliver(inbox.get(clicked["n"]))
    say(f"   wake published to the session: {wakes[-1]}")
    read = json.loads(session("read", clicked["n"]).stdout)
    written("02-collected-turn.json", read)
    say(f"   session collected Slack DM {clicked['n']}: {read['text']!r} "
        f"(source {read.get('source')!r}) - identical to typing it")

    say()
    say("# 4. The collected click spends the offer: the button is replaced in place")
    mark = len(calls)
    staged = sorted(path.name for path in (inbox.root / "pending-posts").glob("*.json"))
    say(f"   collection staged {staged} - the bookkeeping job that retires the buttons")
    session("post", "reply", str(clicked["n"]), body="Merging 66 now.")
    await dispatch("fm-slack-post.py", "drain")
    say("   Slack calls: " + ", ".join(path for path, _ in calls[mark:]))
    update = [payload for path, payload in calls[mark:] if path == "/api/chat.update"][-1]
    written("03-spent-chat.update.json", update)
    say("   Slack chat.update on the offer message replaces the actions block with: "
        + update["blocks"][-1]["elements"][0]["text"])
    reply = [payload for path, payload in calls[mark:] if path == "/api/chat.postMessage"][-1]
    say(f"   answer posted in the same thread ({reply['thread_ts']}): {reply['text']!r}")

    say()
    say("# 5. A second click on the spent offer runs nothing and says why")
    mark = len(calls)
    await bridge.admit(socket, click_envelope("late", offer_post, posted_ts, buttons[1]), queue)
    assert queue.empty(), "a spent offer must not start a turn"
    await dispatch("fm-slack-post.py", "drain")
    private = [payload for path, payload in calls[mark:] if path == "/api/chat.postEphemeral"][-1]
    written("04-already-used-chat.postEphemeral.json", private)
    say(f"   no turn queued; private note only to {private['user']}: {private['text']!r}")

    return offer_post, update, buttons


try:
    offer_post, update, buttons = asyncio.run(walkthrough())
finally:
    server.shutdown()
    server.server_close()

(out / "walkthrough.txt").write_text("\n".join(transcript) + "\n")
written("render-input.json", {"offer": offer_post, "spent": update,
                             "confirm": buttons[2]["confirm"]})
print("\nwalkthrough complete")
