#!/usr/bin/env python3
"""Drive the real Firstmate Slack bridge against a loopback Slack API and
record the owner-visible DM.

Nothing here reimplements product behaviour: bin/fm-slack-listen.py is loaded
as the module under test, bin/fm-slack-post.py runs as a real subprocess for
every post/react/ask/drain the listener asks for, and the only fakes are the
Slack HTTP endpoint (loopback, so the exact payloads Slack would receive are
recorded), the Socket Mode frames the owner's DMs arrive on, and the two local
helpers the bridge shells out to (fm-inbox.sh readiness, fm-procevent-slack.sh
wake), which is how the incident is reproduced.

Usage: slack_asks_mirror_demo.py <repo-root> <output-dir>
"""
import asyncio
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time
from decimal import Decimal
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread

ROOT, OUT = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
LISTENER = ROOT / "bin/fm-slack-listen.py"
POSTER = ROOT / "bin/fm-slack-post.py"
api = runpy.run_path(str(LISTENER))

home = Path(tempfile.mkdtemp(prefix="fm-slack-demo-"))
config, state = home / "config", home / "state"
config.mkdir()
state.mkdir()
inbox = api["Inbox"](home, config, state)
pairing = api["Pairing"]("T123", "A123", "U123", "D123")
inbox.pair_path.write_text("SLACK_WORKSPACE_ID=T123\nSLACK_APP_ID=A123\n"
                           "SLACK_OWNER_USER_ID=U123\nSLACK_DM_CHANNEL_ID=D123\n")
inbox.prepare()
inbox.generation.write_text("1\n")
inbox.marker.touch()
enabled_at = time.time() - 300
os.utime(inbox.marker, (enabled_at, enabled_at))
# No Bearings status check is due during the demo.
(inbox.root / "bearings.json").write_text(json.dumps({
    "pairing": {"SLACK_WORKSPACE_ID": "T123", "SLACK_APP_ID": "A123",
                "SLACK_OWNER_USER_ID": "U123", "SLACK_DM_CHANNEL_ID": "D123"},
    "next_check": time.time() + 3600, "next_event_check": time.time() + 3600,
}))

calls = []            # every Slack Web API request, in order
timeline = []         # owner-visible DM timeline


class LoopbackSlack(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        calls.append((self.path, payload))
        index = len(calls)
        if self.path.endswith("chat.postMessage"):
            ts = f"3000.{index:06d}"
            timeline.append(("bot", ts, payload.get("text", ""), payload.get("thread_ts")))
            result = {"ok": True, "ts": ts, "channel": "D123"}
        elif self.path.endswith("reactions.add"):
            timeline.append(("react+", payload["timestamp"], payload["name"], None))
            result = {"ok": True}
        elif self.path.endswith("reactions.remove"):
            timeline.append(("react-", payload["timestamp"], payload["name"], None))
            result = {"ok": True}
        else:
            result = {"ok": True, "ts": f"3000.{index:06d}", "channel": "D123"}
        raw = json.dumps(result).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


server = ThreadingHTTPServer(("127.0.0.1", 0), LoopbackSlack)
Thread(target=server.serve_forever, daemon=True).start()
penv = dict(os.environ, FM_HOME=str(home),
            FM_SLACK_TEST_API=f"http://127.0.0.1:{server.server_port}")

readiness = ("held", True)   # fm-inbox.sh ready: session running, free
wake_fails = False           # fm-procevent-slack.sh wake times out (the incident)
shell_log = []


async def call(script, *args, body=None):
    """The bridge's single seam onto local helpers and the outbound poster."""
    if script == "fm-inbox.sh":
        lock, can_receive = readiness
        return json.dumps({"schema": "fm-primary-ready.v1", "lock": {"state": lock},
                           "can_receive": can_receive}).encode()
    if script == "fm-procevent-slack.sh":
        if args[:1] == ("wake",) and wake_fails:
            raise asyncio.TimeoutError
        return b""
    if script in ("fm-slack.sh", "fm-slack-post.py"):
        shell_log.append((script, args))
        done = subprocess.run([sys.executable, "-sE", str(POSTER), *args],
                              input=body or "", text=True, capture_output=True,
                              env=penv, timeout=30)
        return None if done.returncode else done.stdout.encode()
    return b""


def poster(*args, body=""):
    done = subprocess.run([sys.executable, "-sE", str(POSTER), *args], input=body,
                          text=True, capture_output=True, env=penv, timeout=30)
    assert done.returncode == 0, (args, done.stderr)
    return done.stdout


def listener(*args):
    return subprocess.run([sys.executable, "-sE", str(LISTENER), *args],
                          text=True, capture_output=True, env=penv, timeout=30)


class QuietSlack(api["Slack"]):
    """No catch-up history: every DM in this demo arrives over Socket Mode."""

    def __init__(self):
        super().__init__("xapp-demo", "xoxb-demo")

    def request(self, method, arguments, *, app=False):
        return {"messages": []}


class Socket:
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


def dm(text, **fields):
    return {"type": "message", "user": "U123", "channel": "D123", "channel_type": "im",
            "text": text, "ts": f"{time.time():.6f}", **fields}


async def owner_sends(socket, name, text, **fields):
    envelope = {"type": "events_api", "envelope_id": name,
                "payload": {"type": "event_callback", "event_id": "Ev" + name,
                            "team_id": "T123", "api_app_id": "A123",
                            "event": dm(text, **fields)}}
    await socket.frames.put(envelope)
    ack, records = await asyncio.wait_for(socket.acks.get(), 5)
    assert ack == {"envelope_id": name}
    record = next(r for r in records if r["slack_event_id"] == "Ev" + name)
    timeline.append(("owner", record["slack_ts"], text, fields.get("thread_ts")))
    return record


async def until(assertion, seconds=20, note=""):
    deadline = time.monotonic() + seconds
    while not assertion():
        assert time.monotonic() < deadline, f"timed out: {note}"
        await asyncio.sleep(.02)


def reacted(timestamp):
    """The reaction state the owner sees on one message, adds minus removes."""
    worn = []
    for kind, ts, name, _ in timeline:
        if ts != timestamp:
            continue
        if kind == "react+" and name not in worn:
            worn.append(name)
        elif kind == "react-" and name in worn:
            worn.remove(name)
    return worn


async def start(bridge):
    socket = Socket()
    task = asyncio.create_task(bridge.run_socket(socket))
    await asyncio.wait_for(socket.received.wait(), 5)
    return socket, task


async def stop(task):
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)


steps = []


def step(title, detail):
    # Remember how much of the DM existed at this point, so the render can
    # show the owner's view at each stage rather than only the end state.
    steps.append((title, detail, len(timeline)))
    print(f"[{len(steps)}] {title}\n    {detail}")


async def scenario():
    global readiness, wake_fails
    # ---------------------------------------------------------------- part 2
    # The reported incident: the session is running but the wake call times
    # out while it is deep in a long tool call.
    wake_fails = True
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), QuietSlack(), call)
    socket, task = await start(bridge)
    busy = await owner_sends(socket, "busy", "Rebase fm/slack-asks-mirror onto main and push, please")
    number = busy["n"]
    await until(lambda: inbox.get(number).get("wake_backoff", 0) >= 2,
                note="the queued DM is retried")
    record = inbox.get(number)
    assert record["state"] == "saved", record["state"]
    assert reacted(record["slack_ts"]) == ["eyes"], reacted(record["slack_ts"])
    assert not [p for p, _ in calls if p.endswith("chat.postMessage")], "nothing was refused"
    step(f"Owner DM {number} arrives while the wake call times out",
         f"state={record['state']} reaction={reacted(record['slack_ts'])} "
         f"retry_in={record['wake_backoff']}s replies_posted=0 "
         "(before this change: refused with \"The Firstmate session is unreachable.\")")

    # The Mac restarts before the session ever frees up, so the queued turn
    # outlives its delivery window and Firstmate has to own up to it.
    await stop(task)
    aged = inbox.get(number)
    aged["wake_due"] = 0
    aged["slack_ts"] = f"{time.time() - api['MAX_AGE'] - 10:.6f}"
    inbox.put(aged)
    sent_ts = aged["slack_ts"]
    # The aged record keeps its identity in the DM render: re-key every event
    # already recorded against its original timestamp.
    timeline[:] = [(k, sent_ts if ts == record["slack_ts"] else ts, t, p)
                   for k, ts, t, p in timeline]
    restarted = api["Bridge"](inbox, pairing, inbox.enabled(), QuietSlack(), call)
    socket, task = await start(restarted)
    await until(lambda: "warning" in reacted(sent_ts), note="the resend notice is reacted")
    notice = next(p["text"] for path, p in calls if path.endswith("chat.postMessage"))
    assert "Resend any you still need" in notice, notice
    assert reacted(sent_ts) == ["warning"], reacted(sent_ts)
    assert inbox.get(number)["state"] == "refused"
    step(f"The restart gives up on DM {number}: the notice goes out and the emoji follows it",
         f"reaction={reacted(sent_ts)} (eyes removed, warning added) "
         f"notice={notice.splitlines()[0]!r}")
    await stop(task)

    # The owner's reaction repair / a late answer clears the warning.
    poster("react", str(number), "check")
    assert reacted(sent_ts) == ["white_check_mark"], reacted(sent_ts)
    step(f"Answering or repairing DM {number} clears the warning",
         f"`fm-slack.sh react {number} check` -> reaction={reacted(sent_ts)}")

    # The owner resends with the session genuinely free: the DM runs.
    wake_fails = False
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), QuietSlack(), call)
    socket, task = await start(bridge)
    again = await owner_sends(socket, "resend", "Rebase fm/slack-asks-mirror onto main and push, please")
    await until(lambda: inbox.marked(again["n"], "waked"), note="the resent DM is waked")
    collected = json.loads(listener("read", str(again["n"])).stdout)
    assert collected["text"] == again["text"]
    poster("post", "reply", str(again["n"]), body="Rebased and pushed.")
    await until(lambda: "white_check_mark" in reacted(again["slack_ts"]))
    step(f"A free session runs DM {again['n']} and answers in its thread",
         f"collected text={collected['text']!r} reaction={reacted(again['slack_ts'])}")

    # ---------------------------------------------------------------- part 1
    # Firstmate needs something from the owner: it mirrors the ask to Slack.
    key = "review:firstmate/42"
    quiet_posts = len([p for p, _ in calls if p.endswith("chat.postMessage")])
    poster("drain")
    assert len([p for p, _ in calls if p.endswith("chat.postMessage")]) == quiet_posts, \
        "a drain with no ask open says nothing"
    poster("ask", "open", key,
           body="*Review needed* - fm/slack-asks-mirror is ready for you.\n\n"
                "https://github.com/firstmate/firstmate/pull/42")
    poster("ask", "open", key, body="*Review needed* - duplicate wake")
    poster("drain")
    asked = [p["text"] for path, p in calls if path.endswith("chat.postMessage")][quiet_posts:]
    assert len(asked) == 1, asked
    thread = inbox.bindings()["ask:" + key]
    step(f"Firstmate opens the owner ask {key} and the bot DMs it once",
         f"routine drain posted nothing; ask posted {asked[0].splitlines()[0]!r} "
         f"with the PR link, top-level (thread={thread})")

    # A reply in Slack counts the same as one in the terminal, in context.
    answer = await owner_sends(socket, "askAnswer", "Approved, merge it", thread_ts=thread)
    await until(lambda: inbox.marked(answer["n"], "waked"), note="the ask reply is waked")
    bound = json.loads(listener("read", str(answer["n"])).stdout)
    assert (bound["text"], bound["bound_kind"], bound["bound_id"]) == ("Approved, merge it", "ask", key)
    poster("ask", "close", key)
    poster("post", "reply", str(answer["n"]), body="Merged. Thanks!")
    await until(lambda: "white_check_mark" in reacted(answer["slack_ts"]))
    step("The owner's Slack reply reaches the session with the ask's context",
         f"`fm-slack.sh read {answer['n']}` -> text={bound['text']!r} "
         f"bound_kind={bound['bound_kind']!r} bound_id={bound['bound_id']!r}; "
         f"reaction={reacted(answer['slack_ts'])}")
    assert len([p for p, _ in calls if p.endswith("chat.postMessage")]) == quiet_posts + 2
    await stop(task)


try:
    asyncio.run(scenario())
except BaseException as error:  # noqa: BLE001 - the failing run is itself evidence
    print(f"\nFAILED at step {len(steps) + 1}: {type(error).__name__}: {error}")
    print("\nWhat the bot actually did in the owner's DM:")
    for path, payload in calls:
        print(f"    {path} {json.dumps(payload, ensure_ascii=False)[:220]}")
    raise SystemExit(1) from None

OUT.mkdir(parents=True, exist_ok=True)
(OUT / "slack-bridge-steps.txt").write_text(
    "Firstmate Slack bridge, driven end to end against a loopback Slack API\n"
    "=" * 72 + "\n\n"
    + "\n\n".join(f"[{i}] {title}\n    {detail}" for i, (title, detail, _) in enumerate(steps, 1))
    + "\n")

# The owner's DM, rebuilt from the Slack API calls the bot actually made.
EMOJI = {"eyes": "\N{EYES}", "warning": "\N{WARNING SIGN}",
         "white_check_mark": "\N{WHITE HEAVY CHECK MARK}"}


def dm_state(cut):
    """The owner's view of the DM after the first `cut` recorded events."""
    messages = []
    for kind, ts, text, parent in timeline[:cut]:
        if kind in ("owner", "bot"):
            messages.append({"who": kind, "ts": ts, "text": text, "parent": parent, "worn": []})
            continue
        for item in messages:
            if item["ts"] == ts:
                if kind == "react+" and text not in item["worn"]:
                    item["worn"].append(text)
                elif kind == "react-" and text in item["worn"]:
                    item["worn"].remove(text)
    return messages


def as_text(messages):
    lines = []
    for item in messages:
        who = "Owner" if item["who"] == "owner" else "Firstmate (bot)"
        indent = "    " if item["parent"] else ""
        worn = "   " + " ".join(EMOJI[name] for name in item["worn"]) if item["worn"] else ""
        body = item["text"].replace("\n", "\n" + indent + " " * 18)
        lines.append(f"{indent}{who:<16}{body}{worn}")
    return "\n\n".join(lines)


(OUT / "slack-dm-transcript.txt").write_text(
    "The paired Slack DM as the owner sees it, stage by stage\n"
    "(rebuilt from the chat.postMessage / reactions.add / reactions.remove\n"
    " calls bin/fm-slack-post.py made against the loopback Slack API while\n"
    " bin/fm-slack-listen.py ran the bridge; indented lines are thread replies,\n"
    " trailing emoji are the reactions the message is wearing at that stage)\n"
    + "=" * 72 + "\n\n"
    + "\n\n".join(f"[{i}] {title}\n{'-' * 72}\n{as_text(dm_state(cut))}\n\n    {detail}"
                  for i, (title, detail, cut) in enumerate(steps, 1))
    + "\n")


def as_html(messages):
    rows = []
    for item in messages:
        who = "Owner" if item["who"] == "owner" else "Firstmate"
        cls = "owner" if item["who"] == "owner" else "bot"
        thread = " thread" if item["parent"] else ""
        text = (item["text"].replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
                .replace("\n", "<br>"))
        chips = "".join(f'<span class="chip">{EMOJI[name]}</span>' for name in item["worn"])
        rows.append(f'<div class="msg {cls}{thread}"><div class="avatar {cls}">'
                    f'{"O" if cls == "owner" else "F"}</div><div class="bubble">'
                    f'<div class="who">{who}</div><div class="text">{text}</div>'
                    f'<div class="chips">{chips}</div></div></div>')
    return "".join(rows)


panels = "".join(
    f'<section><h2><span class="num">{i}</span>{title}</h2>'
    f'<div class="dm">{as_html(dm_state(cut))}</div>'
    f'<p class="detail">{detail.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")}</p>'
    "</section>"
    for i, (title, detail, cut) in enumerate(steps, 1))
(OUT / "slack-dm-transcript.html").write_text(f"""<!doctype html>
<html><head><meta charset="utf-8"><title>Firstmate Slack DM</title><style>
body {{ background:#0e0f11; color:#d1d2d3; font:15px/1.45 -apple-system,"Helvetica Neue",sans-serif;
        margin:0; padding:26px 26px 40px; }}
h1 {{ font-size:19px; margin:0 0 4px; color:#fff; }}
p.sub {{ color:#8e9297; font-size:12px; margin:0 0 22px; max-width:900px; }}
section {{ margin:0 0 22px; max-width:900px; }}
h2 {{ font-size:14px; color:#fff; margin:0 0 8px; font-weight:600; }}
.num {{ display:inline-block; background:#4a154b; color:#fff; border-radius:11px; width:22px;
        height:22px; line-height:22px; text-align:center; margin-right:9px; font-size:12px; }}
.dm {{ background:#1a1d21; border:1px solid #2c2f34; border-radius:8px; padding:6px 14px; }}
.msg {{ display:flex; gap:10px; padding:9px 0; }}
.msg.thread {{ margin-left:44px; border-left:2px solid #35373b; padding-left:14px; }}
.avatar {{ width:32px; height:32px; border-radius:6px; flex:0 0 32px; color:#fff;
           font-weight:700; display:flex; align-items:center; justify-content:center; }}
.avatar.owner {{ background:#3f7a3f; }} .avatar.bot {{ background:#4a154b; }}
.who {{ font-weight:700; color:#fff; font-size:13px; margin-bottom:2px; }}
.chips {{ margin-top:6px; }}
.chip {{ display:inline-block; background:#22252a; border:1px solid #3a3d42; border-radius:12px;
         padding:1px 8px; margin-right:6px; font-size:14px; }}
p.detail {{ color:#9aa0a6; font-size:12px; margin:8px 0 0; }}
</style></head><body>
<h1>Firstmate &middot; paired Slack DM, stage by stage</h1>
<p class="sub">Rebuilt from the Slack Web API calls bin/fm-slack-post.py made against a loopback
Slack endpoint while bin/fm-slack-listen.py ran the bridge. Emoji chips are the reactions each
message is wearing at that stage.</p>
{panels}
</body></html>
""")
print(f"\nwrote {OUT}/slack-bridge-steps.txt, slack-dm-transcript.txt, slack-dm-transcript.html")
