#!/usr/bin/env bash
# Owner-experience walkthrough of the Slack asks mirror and the busy-session
# queue, driving the real bin/fm-slack-listen.py bridge and the real
# bin/fm-slack-post.py helper against a loopback Slack API. No credentials.
# Usage: owner-dm-walkthrough.sh <worktree-root> <output-dir>
set -eu
ROOT=$1
OUT=$2
work=$(mktemp -d "${TMPDIR:-/tmp}/fm-slack-evidence.XXXXXX")
trap 'rm -rf "$work"' EXIT
export FM_HOME="$work"
export FM_STATE_OVERRIDE="$work/state" FM_CONFIG_OVERRIDE="$work/config"
export FM_PROCEVENT_CLAIM_ROOT="$work/claims"
export FM_WAKE_QUEUE="$work/state/.wake-queue" FM_WAKE_QUEUE_LOCK="$work/state/.wake-queue.lock"
exec python3 -I - "$ROOT" "$work" "$OUT" <<'PY'
import asyncio, json, os, runpy, subprocess, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread

root, home, out = map(Path, sys.argv[1:])
listener = root / "bin/fm-slack-listen.py"
poster = root / "bin/fm-slack-post.py"
api = runpy.run_path(str(listener))
config, state = home / "config", home / "state"
config.mkdir(); state.mkdir()
inbox = api["Inbox"](home, config, state)
pairing = api["Pairing"]("T123", "A123", "U123", "D123")
inbox.pair_path.write_text("SLACK_WORKSPACE_ID=T123\nSLACK_APP_ID=A123\n"
                           "SLACK_OWNER_USER_ID=U123\nSLACK_DM_CHANNEL_ID=D123\n")
inbox.prepare()
inbox.generation.write_text("1\n")
inbox.marker.touch()
enabled_at = time.time() - 300
os.utime(inbox.marker, (enabled_at, enabled_at))
(inbox.root / "bearings.json").write_text(json.dumps({
    "pairing": {"SLACK_WORKSPACE_ID": pairing.workspace, "SLACK_APP_ID": pairing.app,
                "SLACK_OWNER_USER_ID": pairing.owner, "SLACK_DM_CHANNEL_ID": pairing.dm},
    "next_check": time.time() + 3600, "next_event_check": time.time() + 3600}))

api_calls = []


class FakeSlackAPI(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        api_calls.append((self.path, payload))
        raw = json.dumps({"ok": True, "ts": f"2000.{len(api_calls):06d}",
                          "channel": pairing.dm}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlackAPI)
Thread(target=server.serve_forever, daemon=True).start()
loopback = {**os.environ, "FM_SLACK_TEST_API": f"http://127.0.0.1:{server.server_port}"}


class SimulatedSlack(api["Slack"]):
    def __init__(self):
        super().__init__("xapp-fixture", "xoxb-fixture")

    def request(self, method, arguments, *, app=False):
        if method == "conversations.history":
            return {"messages": []}
        return {"messages": []}


class SimulatedSocket:
    def __init__(self):
        self.frames = asyncio.Queue()
        self.acks = asyncio.Queue()
        self.received = asyncio.Event()
        self.frames.put_nowait({"type": "hello", "connection_info": {"app_id": "A123"}})

    async def recv(self):
        if self.frames.empty():
            self.received.set()
        return json.dumps(await self.frames.get())

    async def send(self, frame):
        await self.acks.put((json.loads(frame), list(inbox.records())))


def run(*args):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, check=False)


def owner_message(text, ts=None, **fields):
    return {"type": "message", "user": pairing.owner, "channel": pairing.dm,
            "channel_type": "im", "text": text, "ts": ts or f"{time.time():.6f}", **fields}


def envelope(name, payload):
    return {"type": "events_api", "envelope_id": name,
            "payload": {"type": "event_callback", "event_id": "Ev" + name,
                        "team_id": pairing.workspace, "api_app_id": pairing.app, "event": payload}}

readiness = ("held", True)
story = []          # narration lines for the transcript
thread_view = []    # owner-visible DM entries


def note(line):
    story.append(line)


async def dispatch(script, *args, body=None):
    """Lane D's dispatcher: real poster for Slack effects, fixture session state."""
    if script == "fm-slack-post.py" or (script == "fm-slack.sh" and args[:1] in (("post",), ("react",), ("ask",))):
        done = subprocess.run([sys.executable, "-sE", str(poster), *[str(a) for a in args]],
                              input=body or "", text=True, capture_output=True,
                              env=loopback, timeout=30)
        assert done.returncode == 0, done.stderr
        return b""
    if script == "fm-inbox.sh":
        lock, can_receive = readiness
        return json.dumps({"schema": "fm-primary-ready.v1", "lock": {"state": lock},
                           "can_receive": can_receive}).encode()
    if script == "fm-procevent-slack.sh":
        return await api["command"](script, *[str(a) for a in args])
    return b""


def owner_dm(text, ts):
    thread_view.append({"who": "owner", "text": text, "ts": ts, "reactions": [], "history": []})


folded = [0]


def record_bot_posts(_=None):
    """Fold every Slack API call not yet folded into the owner's DM view."""
    for index in range(folded[0], len(api_calls)):
        path, payload = api_calls[index]
        if path == "/api/chat.postMessage":
            thread_view.append({"who": "bot", "text": payload["text"],
                                "ts": f"2000.{index + 1:06d}",
                                "thread_ts": payload.get("thread_ts"),
                                "reactions": [], "history": []})
        elif path in ("/api/reactions.add", "/api/reactions.remove"):
            target = payload["timestamp"]
            for entry in thread_view:
                if entry["ts"] == target:
                    if path.endswith("add"):
                        entry["reactions"].append(payload["name"])
                        entry["history"].append(("add", payload["name"]))
                    else:
                        if payload["name"] in entry["reactions"]:
                            entry["reactions"].remove(payload["name"])
                        entry["history"].append(("remove", payload["name"]))
    folded[0] = len(api_calls)


async def walkthrough():
    global readiness
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), SimulatedSlack(), dispatch)

    # ---- Part 1: Firstmate needs something from the owner, so the bot DMs it.
    note("SCENE 1  Firstmate finishes a change and needs the owner to review the PR.")
    record_bot_posts()
    mark = len(api_calls)
    key = "review:firstmate/42"
    await dispatch("fm-slack.sh", "ask", "open", key, body=(
        "*Review needed* - the Slack bridge change is ready.\n"
        "PR: https://github.com/example/firstmate/pull/42"))
    note("         Firstmate ran: fm-slack.sh ask open review:firstmate/42")
    await dispatch("fm-slack-post.py", "drain")
    record_bot_posts(mark)
    ask_dm = [p for path, p in api_calls[mark:] if path == "/api/chat.postMessage"]
    assert ask_dm, "the ask was not mirrored to Slack"
    thread = f"2000.{len(api_calls):06d}"
    note(f"         -> the bot DMed the owner, with the PR link ({len(ask_dm)} message).")

    # ---- Part 1: a reply in Slack counts the same as one in the terminal.
    note("SCENE 2  The owner answers in Slack instead of the terminal.")
    socket = SimulatedSocket()
    live = api["Bridge"](inbox, pairing, inbox.enabled(), SimulatedSlack(), dispatch)
    task = asyncio.create_task(live.run_socket(socket))
    await asyncio.wait_for(socket.received.wait(), 5)
    reply_ts = f"{time.time():.6f}"
    await socket.frames.put(envelope("askAnswer", owner_message("Approved - merge it", ts=reply_ts,
                                                                thread_ts=thread)))
    ack, records = await asyncio.wait_for(socket.acks.get(), 5)
    answer = next(r for r in records if r["slack_event_id"] == "EvaskAnswer")
    owner_dm("Approved - merge it", reply_ts)
    deadline = time.monotonic() + 15
    while not inbox.marked(answer["n"], "waked"):
        assert time.monotonic() < deadline, "the answer was never handed to the session"
        await asyncio.sleep(.02)
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)
    collected = json.loads(run(listener, "read", answer["n"]).stdout)
    note(f"         -> the session collected it: text={collected['text']!r} "
         f"bound to {collected['bound_kind']}:{collected['bound_id']}")
    assert (collected["text"], collected["bound_kind"], collected["bound_id"]) == \
        ("Approved - merge it", "ask", key)
    record_bot_posts()
    mark = len(api_calls)
    await dispatch("fm-slack.sh", "ask", "close", key)
    await dispatch("fm-slack.sh", "post", "reply", answer["n"], body="Approval recorded - merging.")
    record_bot_posts(mark)
    note("         -> Firstmate replied in the same Slack thread.")

    # ---- Part 2: busy is not unreachable.
    note("SCENE 3  The session is mid-step in a long tool call (the DM 80 incident).")
    readiness = ("held", False)          # lock held, cannot receive == busy
    record_bot_posts()
    mark = len(api_calls)
    busy_ts = f"{time.time():.6f}"
    queued = inbox.save(pairing.message(owner_message("merge it", ts=busy_ts), "Evbusy")[0],
                        inbox.enabled(), None)
    owner_dm("merge it", busy_ts)
    await bridge.deliver(inbox.get(queued["n"]))
    record_bot_posts(mark)
    state_now = inbox.get(queued["n"])
    note(f"         -> state={state_now['state']} refuse_reason={state_now['refuse_reason']}, "
         f"queued for retry in {state_now['wake_backoff']}s; "
         f"reactions so far: {[p['name'] for pa, p in api_calls[mark:] if pa.endswith('reactions.add')]}")
    assert state_now["state"] == "saved" and state_now["refuse_reason"] is None
    assert [p["name"] for pa, p in api_calls[mark:] if pa.endswith("reactions.add")] == ["eyes"]

    note("SCENE 4  The session reaches its next pause; the queued DM is delivered.")
    readiness = ("held", True)
    await bridge.deliver(inbox.get(queued["n"]))
    assert inbox.marked(queued["n"], "waked"), "the queued turn was never waked"
    wake_rows = [line.split("\t")[2:] for line in Path(os.environ["FM_WAKE_QUEUE"]).read_text().splitlines()]
    note(f"         -> wake published to the session: {wake_rows[-1]}")
    collected = json.loads(run(listener, "read", queued["n"]).stdout)
    note(f"         -> the session collected it: text={collected['text']!r}")
    assert collected["text"] == "merge it"
    record_bot_posts()
    mark = len(api_calls)
    await dispatch("fm-slack.sh", "post", "reply", queued["n"], body="Merging now.")
    record_bot_posts(mark)

    # ---- The follow-up fix: a turn taken but not run stops showing as accepted.
    note("SCENE 5  A second DM arrives while busy, then the laptop lid closes.")
    record_bot_posts()
    mark = len(api_calls)
    dropped_ts = f"{time.time():.6f}"
    readiness = ("held", False)
    dropped = inbox.save(pairing.message(owner_message("also tag the release", ts=dropped_ts),
                                         "Evdropped")[0], inbox.enabled(), None)
    owner_dm("also tag the release", dropped_ts)
    await bridge.deliver(inbox.get(dropped["n"]))
    accepted = [p["name"] for pa, p in api_calls[mark:] if pa.endswith("reactions.add")]
    note(f"         -> queued and acknowledged: {accepted}")
    assert accepted == ["eyes"]
    record_bot_posts(mark)

    record_bot_posts()
    mark = len(api_calls)
    from decimal import Decimal
    bridge.fence = Decimal(f"{time.time() + 5:.6f}")   # the sleep/restart fence
    await bridge.deliver(inbox.get(dropped["n"]))
    refused = inbox.get(dropped["n"])
    note(f"         -> after the sleep fence: state={refused['state']} "
         f"refuse_reason={refused['refuse_reason']}")
    assert (refused["state"], refused["refuse_reason"]) == ("refused", "offline-unreported")
    await bridge.report_missed()
    record_bot_posts(mark)
    added = [p["name"] for pa, p in api_calls[mark:] if pa.endswith("reactions.add")]
    removed = [p["name"] for pa, p in api_calls[mark:] if pa.endswith("reactions.remove")]
    note(f"         -> the bot said it did not run the message, added {added} and removed {removed}")
    assert added == ["warning"] and "eyes" in removed, (added, removed)
    final = next(e for e in thread_view if e["ts"] == dropped_ts)
    note(f"         -> the owner's DM now carries {final['reactions'] or ['nothing']} "
         f"(no stale acceptance mark)")
    assert final["reactions"] == ["warning"], final["reactions"]


try:
    asyncio.run(walkthrough())
finally:
    server.shutdown(); server.server_close()

REACTION_LABEL = {"eyes": "\N{EYES}", "warning": "\N{WARNING SIGN}",
                  "white_check_mark": "\N{WHITE HEAVY CHECK MARK}"}
out.mkdir(parents=True, exist_ok=True)
lines = ["Owner's Slack DM with Firstmate - end-to-end walkthrough", "=" * 62, ""]
lines += story
lines += ["", "What the owner sees in the DM", "-" * 62]
for entry in thread_view:
    who = "owner" if entry["who"] == "owner" else "Firstmate bot"
    marks = " ".join(REACTION_LABEL.get(name, name) for name in entry["reactions"])
    indent = "    " if entry.get("thread_ts") else ""
    for index, text_line in enumerate(entry["text"].splitlines() or [""]):
        lines.append(f"{indent}{who + ':' if index == 0 else ' ' * (len(who) + 1)} {text_line}")
    if marks:
        lines.append(f"{indent}{' ' * (len(who) + 1)} [{marks}]")
    if entry["history"]:
        trail = ", ".join(f"{verb} {REACTION_LABEL.get(name, name)}" for verb, name in entry["history"])
        lines.append(f"{indent}{' ' * (len(who) + 1)} (bot reactions over time: {trail})")
    lines.append("")
(out / "owner-dm-transcript.txt").write_text("\n".join(lines) + "\n")

def html_escape(text):
    return (text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;"))


def mrkdwn(text):
    """Render the Slack markup the bot sends the way Slack shows it."""
    import re as _re
    body = html_escape(text)
    body = _re.sub(r"`([^`]+)`", r"<code>\1</code>", body)
    body = _re.sub(r"\*([^*]+)\*", r"<b>\1</b>", body)
    body = _re.sub(r"_([^_]+)_", r"<i>\1</i>", body)
    return body

bubbles = []
for entry in thread_view:
    who = "You" if entry["who"] == "owner" else "Firstmate"
    css = "owner" if entry["who"] == "owner" else "bot"
    chips = "".join(
        f'<span class="chip">{html_escape(REACTION_LABEL.get(n, n))}<b>1</b></span>'
        for n in entry["reactions"])
    body = mrkdwn(entry["text"]).replace("\n", "<br>")
    trail = ", ".join(f"{verb} {REACTION_LABEL.get(name, name)}" for verb, name in entry["history"])
    trail_html = f'<div class="trail">bot reactions over time: {html_escape(trail)}</div>' if trail else ""
    bubbles.append(f'<div class="msg {css}{" threaded" if entry.get("thread_ts") else ""}">'
                   f'<div class="avatar">{"P" if css == "owner" else "FM"}</div>'
                   f'<div class="body"><div class="name">{who}</div>'
                   f'<div class="text">{body}</div>'
                   f'{f"<div class=chips>{chips}</div>" if chips else ""}{trail_html}</div></div>')
(out / "owner-dm.html").write_text(f"""<!doctype html>
<meta charset="utf-8"><title>Owner's Slack DM with Firstmate</title>
<style>
body{{background:#1a1d21;color:#d1d2d3;font:15px/1.46 -apple-system,Segoe UI,Helvetica,sans-serif;margin:0;padding:28px}}
h1{{font-size:17px;color:#fff;margin:0 0 4px}}
p.sub{{color:#9a9ea4;margin:0 0 20px;font-size:13px}}
.dm{{max-width:720px;border:1px solid #35373b;border-radius:10px;overflow:hidden}}
.hdr{{background:#222529;padding:10px 16px;border-bottom:1px solid #35373b;font-weight:700;color:#fff}}
.msg{{display:flex;gap:10px;padding:10px 16px}}
.msg.threaded{{padding-left:52px;border-left:3px solid #35373b;margin-left:16px}}
.avatar{{width:32px;height:32px;border-radius:6px;background:#4a90d9;color:#fff;display:flex;
align-items:center;justify-content:center;font-size:11px;font-weight:700;flex:0 0 32px}}
.msg.bot .avatar{{background:#2eb67d}}
.name{{font-weight:700;color:#fff;font-size:13px}}
.text{{white-space:normal}}
.chips{{margin-top:6px}}
.chip{{display:inline-flex;gap:5px;align-items:center;background:#232629;border:1px solid #4a90d9;
border-radius:12px;padding:1px 9px;margin-right:6px;font-size:13px}}
.chip b{{color:#9a9ea4;font-weight:600;font-size:12px}}
.trail{{margin-top:5px;color:#8b8f94;font-size:12px;font-style:italic}}
</style>
<h1>Owner's Slack DM with Firstmate</h1>
<p class="sub">Rendered from the Slack API calls the real bridge and poster made in
tests/evidence walkthrough - asks mirrored to Slack, a busy session queueing a DM with
\N{EYES}, and a turn the bridge took but did not run swapped to \N{WARNING SIGN}.</p>
<div class="dm"><div class="hdr"># Firstmate (DM)</div>
{"".join(bubbles)}
</div>
""")
print((out / "owner-dm-transcript.txt").read_text())
print("wrote", out / "owner-dm.html")
PY
