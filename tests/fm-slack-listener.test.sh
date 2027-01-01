#!/usr/bin/env bash
# Exercise the listener on simulated Socket Mode and history, and run the real
# wake and collection commands against a fixture home. No Slack credentials.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
work=$(fm_test_tmproot fm-slack-listener)
export FM_HOME="$work"
export FM_STATE_OVERRIDE="$work/state" FM_CONFIG_OVERRIDE="$work/config"
export FM_PROCEVENT_CLAIM_ROOT="$work/claims"
export FM_WAKE_QUEUE="$work/state/.wake-queue" FM_WAKE_QUEUE_LOCK="$work/state/.wake-queue.lock"
python3 -I - "$ROOT" "$work" <<'PY'
import asyncio
from copy import deepcopy
from email.message import Message
import fcntl
from html import escape
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
from threading import Event, Thread
import time
from unittest.mock import patch
from urllib.request import build_opener, HTTPSHandler, ProxyHandler
from urllib.response import addinfourl

root, home = map(Path, sys.argv[1:])
listener = root / "bin/fm-slack-listen.py"
adapter = root / "bin/fm-procevent-slack.sh"
api = runpy.run_path(str(listener))
config, state = home / "config", home / "state"
config.mkdir()
state.mkdir()
inbox = api["Inbox"](home, config, state)
pairing = api["Pairing"]("T123", "A123", "U123", "D123")
inbox.pair_path.write_text(
    "SLACK_WORKSPACE_ID=T123\nSLACK_APP_ID=A123\nSLACK_OWNER_USER_ID=U123\nSLACK_DM_CHANNEL_ID=D123\n"
)

def run(*args):
    return subprocess.run([str(arg) for arg in args], capture_output=True, text=True, check=False)

assert run(adapter, "arm").returncode != 0
assert not list(state.iterdir())
assert run(adapter, "wake", 1).returncode != 0
assert not (state / ".wake-queue").exists()
assert run(listener, "source-id").stdout.strip() == "slack-A123"
secondmate = home / ".fm-secondmate-home"
secondmate.touch()
assert "primary home" in run(listener, "source-id").stderr
secondmate.unlink()

inbox.prepare()
inbox.generation.write_text("1\n")
inbox.marker.touch()
enabled_at = time.time() - 300
os.utime(inbox.marker, (enabled_at, enabled_at))
inbox.binding.write_text(json.dumps({"task:example": f"{enabled_at + 10:.6f}"}))
assert run(adapter, "listen", "slack-A123").returncode == 75
# Lane D provisions the private venv; this lane only verifies and uses it.
requirements = root / "bin/fm-slack-requirements.txt"
in_runner = {**os.environ, "FM_PROCEVENT_IN_RUNNER": "1"}

def relaunch():
    return subprocess.run([str(adapter), "listen", "slack-A123"], capture_output=True,
                          text=True, env=in_runner, timeout=30)

missing = relaunch()
assert missing.returncode != 0 and "venv" in missing.stderr
assert not (state / "slack/venv").exists(), "verification must not provision anything"

interpreter = state / "slack/venv/bin/python"
interpreter.parent.mkdir(parents=True)
probe = home / "interpreter.log"

def pre_provision(exit_code):
    interpreter.write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >> {probe}\nexit {exit_code}\n')
    interpreter.chmod(0o755)
    probe.write_text("")

pre_provision(1)
invalid = relaunch()
assert invalid.returncode != 0 and "venv" in invalid.stderr
assert str(requirements) in probe.read_text(), "the private interpreter reads the pins"

pre_provision(0)
started = relaunch()
assert started.returncode == 0, started.stderr
consumed = probe.read_text()
assert str(requirements) in consumed
assert f"-I {listener} listen slack-A123" in consumed, "the socket starts on the private interpreter"
assert "pip" not in consumed and "install" not in consumed
assert not (state / "slack/venv/lib").exists()

# arm verifies the same interpreter before it hands the source to the runner,
# which this fixture does not start.
pre_provision(1)
armed = run(adapter, "arm")
assert armed.returncode != 0 and "venv" in armed.stderr
verified = probe.read_text()
assert str(requirements) in verified, "arm verifies through the private interpreter"
assert "pip" not in verified and "install" not in verified
assert not (state / "slack/venv/lib").exists()
shutil.rmtree(state / "slack/venv")

quoted = home / "quoted.env"
quoted.write_text("SLACK_WORKSPACE_ID=\"T123\"\nSLACK_APP_ID=A123\n"
                  "SLACK_OWNER_USER_ID=U123\nSLACK_DM_CHANNEL_ID=D123\n")
try:
    api["Pairing"].load(quoted)
except api["Refused"]:
    pass
else:
    raise AssertionError("quoted pairing value accepted")

class SimulatedSlack(api["Slack"]):
    def __init__(self):
        super().__init__("xapp-fixture", "xoxb-fixture")
        self.history = []
        self.replies = {}
        self.queries = []
        self.limit_next_page = True

    def request(self, method, arguments, *, app=False):
        self.queries.append((method, arguments))
        assert arguments["channel"] == pairing.dm
        if method == "conversations.history":
            if arguments["cursor"]:
                assert arguments["cursor"] == "next-page"
                if self.limit_next_page:
                    self.limit_next_page = False
                    raise api["RateLimited"](0)
                return {"messages": self.history[1:]}
            return {"messages": self.history[:1], "response_metadata": {"next_cursor": "next-page"}}
        assert method == "conversations.replies"
        if arguments["ts"] not in self.replies:
            raise api["SlackError"]("Slack conversations.replies failed.")
        return {"messages": self.replies[arguments["ts"]]}


download_requests = []
release_download = Event()
image_bytes = bytes.fromhex(
    "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489"
    "0000000b49444154789c6360000200000500017a5eab3f0000000049454e44ae426082"
)


class FileTransport(HTTPSHandler):
    def https_open(self, request):
        assert request.get_method() == "GET"
        assert request.get_header("Authorization") == "Bearer xoxb-fixture"
        assert request.host == "files.slack.com", request.full_url
        download_requests.append(request.selector)
        headers = Message()
        headers["Content-Type"] = "image/png"
        body, code = image_bytes, 200
        if request.selector == "/denied":
            code = 403
        elif request.selector == "/redirect":
            code = 302
            headers["Location"] = "https://files.slack.com.example.test/secret-redirect"
        elif request.selector == "/large":
            body = b"\0" * 20_000_001
        elif request.selector == "/stall":
            assert release_download.wait(10), "the text did not arrive while the transfer was stalled"
            code = 403
        else:
            assert request.selector == "/good", request.full_url
        response = addinfourl(BytesIO(body), headers, request.full_url, code)
        response.msg = "Fixture response"
        return response


def image(file_id, route, **metadata):
    return {"id": file_id, "mimetype": "image/png", "name": "../unsafe-name.svg",
            "url_private_download": f"https://files.slack.com/{route}", **metadata}

class SimulatedSocket:
    def __init__(self, app="A123"):
        self.frames = asyncio.Queue()
        self.acks = asyncio.Queue()
        self.received = asyncio.Event()
        self.frames.put_nowait({"type": "hello", "connection_info": {"app_id": app}})

    async def recv(self):
        if self.frames.empty():
            self.received.set()
        return json.dumps(await self.frames.get())

    async def send(self, frame):
        await self.acks.put((json.loads(frame), list(inbox.records())))

def message(text, ts=None, **fields):
    return {
        "type": "message", "user": pairing.owner, "channel": pairing.dm, "channel_type": "im",
        "text": text, "ts": ts or f"{time.time():.6f}", **fields,
    }

def event(name, payload):
    return {
        "type": "events_api", "envelope_id": name,
        "payload": {"type": "event_callback", "event_id": "Ev" + name, "team_id": pairing.workspace,
                    "api_app_id": pairing.app, "event": payload},
    }

async def send(socket, envelope):
    await socket.frames.put(envelope)
    ack, records = await asyncio.wait_for(socket.acks.get(), 3)
    assert ack == {"envelope_id": envelope["envelope_id"]}
    return records

async def until(assertion, seconds=10):
    deadline = time.monotonic() + seconds
    while not assertion():
        assert time.monotonic() < deadline, "simulated Slack operation timed out"
        await asyncio.sleep(.015)

slack = SimulatedSlack()
effects = []
readiness = ("held", True)

async def call(script, *args, body=None):
    global readiness
    effects.append((script, args, body))
    if script == "fm-inbox.sh":
        lock, can_receive = readiness
        return json.dumps({"schema": "fm-primary-ready.v1", "lock": {"state": lock},
                           "can_receive": can_receive}).encode()
    if script == "fm-procevent-slack.sh":
        return await api["command"](script, *args)
    if args[:1] == ("mirror",):
        (inbox.root / "mirror").touch()
    return b""

def posts():
    return [body for _, args, body in effects if args[:2] == ("post", "reply")]

def reactions():
    return [args[1:3] for _, args, _ in effects if args[:1] == ("react",)]

def windows(method):
    return [arguments for name, arguments in slack.queries if name == method]

def wakes():
    wake = state / ".wake-queue"
    return [line.split("\t")[2:] for line in wake.read_text().splitlines()] if wake.exists() else []

async def scenario():
    global readiness
    old_root = f"{enabled_at + 10:.6f}"
    missed_reply = message("missed in old thread", f"{enabled_at + 210:.6f}",
                           thread_ts=old_root, files=[image("FOFF", "never-offline")])
    missed_top = message("missed root", f"{enabled_at + 211:.6f}")
    before_enable = message("sent while off", f"{enabled_at - 1:.6f}")
    thread = message("bot root", old_root, bot_id="B123", latest_reply=missed_reply["ts"], reply_count=1)
    slack.history = [thread, missed_top, before_enable]
    slack.replies[old_root] = [thread, missed_reply]
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, call)
    try:
        await bridge.run_socket(SimulatedSocket("A999"))
    except api["SlackError"]:
        pass
    else:
        raise AssertionError("wrong app hello accepted")

    socket = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(socket))
    await asyncio.wait_for(socket.received.wait(), 3)
    await until(lambda: len(posts()) == 1)
    assert "missed in old thread" in posts()[0] and "missed root" in posts()[0]
    assert "sent while off" not in posts()[0] and "Resend" in posts()[0]
    assert all(record["state"] == "refused" for record in inbox.records())
    assert not wakes()
    assert {method for method, _ in slack.queries} == {"conversations.history", "conversations.replies"}
    assert windows("conversations.history")
    for arguments in windows("conversations.history") + windows("conversations.replies"):
        assert float(arguments["oldest"]) >= enabled_at - 1
        assert 0 < float(arguments["latest"]) - float(arguments["oldest"]) <= 24 * 60 * 60

    rejected = [
        ("wrongApp", "payload", "api_app_id", "A999"),
        ("wrongWorkspace", "payload", "team_id", "T999"),
        ("wrongOwner", "event", "user", "U999"),
        ("wrongDM", "event", "channel", "D999"),
        ("group", "event", "channel_type", "mpim"),
        ("byBot", "event", "bot_id", "B999"),
        ("appPost", "event", "app_id", "A123"),
        ("edited", "event", "edited", {}),
        ("deleted", "event", "previous_message", {}),
    ]
    for name, section, key, value in rejected:
        envelope = event(name, message("must not be admitted", files=[image("FREJECT", "never-rejected")]))
        target = envelope["payload"]
        if section == "event":
            target = target["event"]
        target[key] = value
        assert len(await send(socket, envelope)) == 2
    for name, old in (("prior", before_enable), ("historyReplay", missed_reply)):
        assert len(await send(socket, event(name, old))) == 3
    stale = next(record for record in inbox.records() if record["slack_event_id"] == "Evprior")
    assert stale["refuse_reason"] == "previous-enable" and stale["text"] == ""
    await until(lambda: (str(stale["n"]), "warning") in reactions())
    assert not wakes() and not download_requests

    live = event("live", message("--flag &amp; <https://example.test|docs> &lt;word&gt;", thread_ts=old_root))
    records = await send(socket, live)
    saved = next(record for record in records if record["slack_event_id"] == "Evlive")
    assert saved["state"] == "saved", "ack must follow the durable save"
    assert saved["text"] == "--flag & https://example.test <word>"
    assert (saved["bound_kind"], saved["bound_id"]) == ("task", "example")
    record_path = inbox.messages / f"{saved['n']}.json"
    assert record_path.stat().st_mode & 0o777 == 0o600
    assert inbox.messages.stat().st_mode & 0o777 == 0o700
    await until(lambda: len(wakes()) == 1)
    assert wakes() == [["check", "slack-push", f"check: slack-message {saved['n']}"]]

    duplicate = deepcopy(live)
    duplicate["envelope_id"] = "duplicate"
    assert len(await send(socket, duplicate)) == 4
    duplicate["payload"]["event_id"] = "Evother"
    assert len(await send(socket, duplicate)) == 4
    duplicate["payload"]["event_id"] = "Evlive"
    duplicate["payload"]["event"]["ts"] = f"{time.time():.6f}"
    assert len(await send(socket, duplicate)) == 4

    handles = [subprocess.Popen([str(listener), "read", str(saved["n"])],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) for _ in range(2)]
    out = [handle.communicate(timeout=3)[0] for handle in handles]
    assert sorted(handle.returncode for handle in handles) == [0, 1]
    claimed = json.loads(next(value for value in out if value))
    assert claimed["state"] == "read" and claimed["text"] == saved["text"]

    readiness = ("free", False)
    await send(socket, event("noSession", message("status?")))
    await until(lambda: any(body.startswith("No Firstmate session is running.") for body in posts()))
    await until(lambda: any(args[-1:] == ("warning",) for _, args, _ in effects))
    await send(socket, event("status", message("!status")))
    await send(socket, event("help", message("!help")))
    await send(socket, event("mirror", message("!mirror on")))
    await send(socket, event("clear", message("!clear")))
    await until(lambda: any("Firstmate session: not running." in body for body in posts()))
    await until(lambda: sum(body.startswith("No Firstmate session is running.") for body in posts()) == 2)
    cleared = next(record for record in inbox.records() if record["slack_event_id"] == "Evclear")
    assert cleared["refuse_reason"] == "no-session", "harness commands take the forwarding path"
    assert any("use ! in place of /" in body for body in posts())
    assert "Mirror is on." in posts() and (inbox.root / "mirror").exists()
    assert len(wakes()) == 1

    # A command typed with an image takes the forwarding path; the image is the turn.
    pending = await send(socket, event("statusImage", message("!status", subtype="file_share",
                                                              files=[image("FCMD", "denied")])))
    forwarded = next(record for record in pending if record["slack_event_id"] == "EvstatusImage")
    await until(lambda: inbox.get(forwarded["n"])["refuse_reason"] == "no-session")
    await until(lambda: download_requests.count("/denied") == 1)
    assert inbox.get(forwarded["n"])["attachment_images"] is True, \
        "the route follows what admission planned, not how the transfer ended"
    await until(lambda: sum(body.startswith("No Firstmate session is running.") for body in posts()) == 3)
    refused = await send(socket, event("statusText", message("!status", subtype="file_share",
                                                             files=[{"id": "FTXT", "mimetype": "text/plain"}])))
    noted = next(record for record in refused if record["slack_event_id"] == "EvstatusText")
    await until(lambda: inbox.get(noted["n"])["state"] == "read")
    assert sum(body.startswith("No Firstmate session is running.") for body in posts()) == 3, \
        "an attachment refused outright leaves a listener command on the local path"
    assert len(wakes()) == 1

    readiness = ("held", True)
    queued_image = state / "slack/images/FQUEUED.png"
    queued = await send(socket, event("queued", message("still waiting when disconnected",
                                                         files=[image("FQUEUED", "good")])))
    old = next(record for record in queued if record["slack_event_id"] == "Evqueued")
    await until(lambda: len(wakes()) == 2)

    # A shared file and a thread broadcast are ordinary owner turns.
    shared = message("look at this", subtype="file_share", files=[
        image("F1", "good", preview="secret caption text"),
        {"id": "F2", "mimetype": "text/plain", "url_private_download": "https://files.slack.com/never-text"},
        image("F3", "never-oversize", size=20_000_001),
        image("F4", "denied"),
        image("F5", "large"),
        image("F6", "stall"),
        image("F7", "redirect"),
        {**image("F8", "never-lookalike"), "url_private_download": "https://files.slack.com.example.test/good"},
        image("F9", "never-external", is_external=True),
        image("F10", "never-heic", mimetype="image/heic"),
    ])
    records = await send(socket, event("fileShare", shared))
    attached = next(record for record in records if record["slack_event_id"] == "EvfileShare")
    assert attached["state"] == "saved"
    assert attached["text"] == "look at this"
    assert "files" not in attached, "the attachment itself never enters the record"
    assert "secret" not in json.dumps(attached) and "https://" not in json.dumps(attached)
    bare = await send(socket, event("bareFile", message("", subtype="file_share",
                                                        files=[{"id": "FBARE", "mimetype": "text/plain"}])))
    only = next(record for record in bare if record["slack_event_id"] == "EvbareFile")
    assert only["state"] == "saved" and only["text"] == ""
    assert run(listener, "can-wake", only["n"]).returncode == 0
    # Slack can withhold details, and only the first ten attachments are eligible.
    limited = {"id": "F4", "file_access": "check_file_info"}
    records = await send(socket, event("limited", message("fix this", subtype="file_share",
                                                          files=[limited] * 10 + [image("F11", "never-eleventh")])))
    opaque = next(record for record in records if record["slack_event_id"] == "Evlimited")
    assert opaque["state"] == "saved"
    assert opaque["text"] == "fix this"
    assert "F4" not in json.dumps(opaque) and "F11" not in json.dumps(opaque)
    assert run(listener, "can-wake", opaque["n"]).returncode == 0
    broadcast = message("also to the DM", subtype="thread_broadcast", thread_ts=old_root)
    records = await send(socket, event("broadcast", broadcast))
    cast = next(record for record in records if record["slack_event_id"] == "Evbroadcast")
    assert cast["state"] == "saved" and cast["thread_ts"] == old_root
    try:
        await until(lambda: len(wakes()) == 6, seconds=8)
    except AssertionError:
        if task.done():
            task.result()
        raise AssertionError((wakes(), inbox.get(cast["n"]), effects[-16:])) from None
    path = state / "slack/images/F1.png"
    expected = [
        "look at this",
        f"[Slack image: {path}]",
        "[Slack attachment not delivered: non-image file]",
        "[Slack attachment not delivered: image exceeds 20 MB]",
        "[Slack attachment not delivered: download denied (check files:read)]",
        "[Slack attachment not delivered: image exceeds 20 MB]",
        "[Slack attachment not delivered: download incomplete at collection]",
        "[Slack attachment not delivered: download failed]",
        "[Slack attachment not delivered: Slack download URL unavailable]",
        "[Slack attachment not delivered: external file]",
        "[Slack attachment not delivered: image/heic is not a viewable image]",
    ]
    try:
        await until(lambda: inbox.get(attached["n"])["attachment_notices"] == expected[1:])
        await until(lambda: inbox.get(old["n"])["attachment_notices"] == [f"[Slack image: {queued_image}]"])
        collected = json.loads(run(listener, "read", attached["n"]).stdout)
        assert collected["text"].splitlines() == expected, collected
        assert "attachment_notices" not in collected
        reprinted = json.loads(run(listener, "show", attached["n"]).stdout)
        assert reprinted["text"] == collected["text"], \
            "show reprints the attachment notices the session was handed"
        assert not release_download.is_set(), "collection happened before the stalled request returned"
        assert path.is_absolute() and path.read_bytes() == image_bytes
        assert path.stat().st_mode & 0o777 == 0o600
        assert path.parent.stat().st_mode & 0o777 == 0o700
        assert set(path.parent.iterdir()) == {path, queued_image}
        assert sorted(download_requests) == ["/denied", "/denied", "/good", "/good",
                                            "/large", "/redirect", "/stall"]
    finally:
        release_download.set()
    collected = json.loads(run(listener, "read", only["n"]).stdout)
    assert collected["text"] == "[Slack attachment not delivered: non-image file]", \
        "the session collects the attachment notice as the turn it was handed"
    collected = json.loads(run(listener, "read", opaque["n"]).stdout)
    assert collected["text"].splitlines() == ["fix this"] + [
        "[Slack attachment not delivered: file details unavailable]"] * 10 + [
        "[Slack attachment not delivered: 1 over the 10-file limit]"]

    # Clock skew inside the tolerance is a live turn, not a silent drop.
    ahead = await send(socket, event("ahead", message("slightly ahead", f"{time.time() + 30:.6f}")))
    early = next(record for record in ahead if record["slack_event_id"] == "Evahead")
    assert early["state"] == "saved"
    await until(lambda: len(wakes()) == 7)
    assert run(listener, "can-wake", early["n"]).returncode == 0

    # Lane C's thread bindings may hold any JSON; an owner DM still lands.
    inbox.binding.write_text(json.dumps(["not", "an", "object"]))
    records = await send(socket, event("unbound", message("still a turn")))
    unbound = next(record for record in records if record["slack_event_id"] == "Evunbound")
    assert unbound["state"] == "saved" and unbound["bound_kind"] is None
    assert run(listener, "can-wake", unbound["n"]).returncode == 0
    inbox.binding.write_text('{"task:example": ')
    records = await send(socket, event("halfWritten", message("a turn mid-write")))
    half = next(record for record in records if record["slack_event_id"] == "EvhalfWritten")
    assert half["state"] == "saved" and half["bound_kind"] is None
    assert run(listener, "can-wake", half["n"]).returncode == 0
    await until(lambda: len(wakes()) == 9)
    inbox.binding.write_text(json.dumps({"task:example": old_root}))

    # A reply in a routine's thread names the run it answers.
    routine_root = message("a routine's first message")["ts"]
    inbox.binding.write_text(json.dumps({"task:example": old_root, "routine:board:2026-12-31": routine_root}))
    records = await send(socket, event("routineReply", message("take the second one", thread_ts=routine_root)))
    answer = next(record for record in records if record["slack_event_id"] == "EvroutineReply")
    assert (answer["bound_kind"], answer["bound_id"]) == ("routine", "board:2026-12-31")
    await until(lambda: len(wakes()) == 10)

    # Any other refused owner DM is answered with the warning reaction.
    refusals = (("joined", "refuse me", {"subtype": "channel_join"}),
                ("blank", "   ", {}),
                ("skewed", "too far ahead", {"ts": f"{time.time() + 2 * api['SKEW']:.6f}"}))
    for name, text, fields in refusals:
        records = await send(socket, event(name, message(text, **fields)))
        refused = next(record for record in records if record["slack_event_id"] == "Ev" + name)
        assert refused["state"] == "refused" and refused["text"] == ""
        await until(lambda number=str(refused["n"]): (number, "warning") in reactions())
    assert len(wakes()) == 10
    assert {method for method, _ in slack.queries} <= {"conversations.history", "conversations.replies"}

    await socket.frames.put({"type": "disconnect"})
    try:
        await asyncio.wait_for(task, 3)
    except api["Disconnected"]:
        pass
    else:
        raise AssertionError("disconnect did not end the socket")

    # The inbox outlives one socket: the same listener reconnects warm.
    waves = len(wakes())
    scans = len(windows("conversations.history"))
    # A root the catch-up window can no longer reach is not worth a reply query;
    # one whose thread saw a recent turn still is.
    stale_root = f"{time.time() - 26 * 3600:.6f}"
    inbox.save(pairing.message(message("spoken for long ago", stale_root), "Evstale")[0],
               inbox.enabled(), "offline")
    revived_root = f"{time.time() - 27 * 3600:.6f}"
    inbox.save(pairing.message(message("old thread, new turn", f"{time.time() - 90:.6f}",
                                       thread_ts=revived_root), "Evrevived")[0],
               inbox.enabled(), "offline")
    second = inbox.save(pairing.message(message("actually, Y instead"), "Evsecond")[0],
                        inbox.enabled(), None)
    first = inbox.save(pairing.message(message("do X", f"{time.time() - 2:.6f}"), "Evfirst")[0],
                       inbox.enabled(), None)
    assert first["n"] > second["n"], "the earlier message holds the higher local number"
    for record in (second, first):
        bridge.remember(record)
    enumerated = inbox.numbers
    # The later message holds the lower number, so plain enumeration order
    # hands the correction to the session before the instruction.
    inbox.numbers = lambda: sorted(enumerated())
    bridge.checkpoint = api["now"]() - 5
    warm_socket = SimulatedSocket()
    warm_task = asyncio.create_task(bridge.run_socket(warm_socket))
    await until(lambda: len(wakes()) == waves + 2)
    del inbox.numbers
    assert [row[-1] for row in wakes()[-2:]] == [f"check: slack-message {first['n']}",
                                                 f"check: slack-message {second['n']}"], \
        "a re-queued turn reaches the session in the order it was sent"
    assert inbox.get(old["n"])["state"] == "saved", "a warm reconnect must not refuse a saved turn"
    assert run(listener, "can-wake", old["n"]).returncode == 0
    collected = json.loads(run(listener, "read", first["n"]).stdout)
    assert collected["text"] == "do X"
    shown = json.loads(run(listener, "show", first["n"]).stdout)
    assert shown["text"] == "do X" and shown["state"] == "read", shown
    assert inbox.get(first["n"])["state"] == "read", "show must not change a collected record"
    assert run(listener, "show", old["n"]).returncode != 0, \
        "a saved turn is collected with read, never reprinted unread"
    assert inbox.get(old["n"])["state"] == "saved", "a refused show must not touch the record"
    assert len(wakes()) == waves + 2, "an already published doorbell is not rung again"

    # The catch-up window starts exactly at the last seen time.
    await until(lambda: len(windows("conversations.history")) > scans)
    scan = windows("conversations.history")[scans]
    assert scan["oldest"] == str(bridge.checkpoint)
    await until(lambda: any(arguments["oldest"] == scan["oldest"] and arguments["ts"] == old_root
                            for arguments in windows("conversations.replies")))
    await until(lambda: bridge.recovered)
    queried = {arguments["ts"] for arguments in windows("conversations.replies")}
    assert revived_root in queried, "a root with a recent turn is still swept"
    assert stale_root not in queried, "a root older than the catch-up window is not swept"
    assert not any("still waiting when disconnected" in body for body in posts()), \
        "a warm reconnect does not ask the owner to resend a turn it still holds"

    await warm_socket.frames.put({"type": "disconnect"})
    try:
        await asyncio.wait_for(warm_task, 3)
    except api["Disconnected"]:
        pass
    else:
        raise AssertionError("warm reconnect did not end the socket")
    future = inbox.save(pairing.message(message("sent while the clock ran fast",
                                                 f"{time.time() + api['SKEW'] - 30:.6f}"),
                                        "Evfuture")[0], inbox.enabled(), None)
    new_socket = SimulatedSocket()
    new_bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, call)
    new_task = asyncio.create_task(new_bridge.run_socket(new_socket))
    await until(lambda: any("sent while the clock ran fast" in body for body in posts()))
    assert inbox.get(old["n"])["state"] == "saved", "a cold start keeps a turn the session already owns"
    collected = json.loads(run(listener, "read", old["n"]).stdout)
    assert collected["text"].splitlines() == ["still waiting when disconnected", f"[Slack image: {queued_image}]"]
    notice = next(body for body in posts() if "sent while the clock ran fast" in body)
    assert "still waiting when disconnected" not in notice and str(queued_image) not in notice
    assert inbox.get(future["n"])["state"] == "refused"
    assert run(listener, "read", future["n"]).returncode != 0

    # A frame already buffered as Off lands cannot be saved or enqueued.
    count = len(list(inbox.records()))
    inbox.marker.unlink()
    await new_socket.frames.put(event("off", message("discard me")))
    await asyncio.wait_for(new_task, 3)
    assert len(list(inbox.records())) == count
    assert run(listener, "read", old["n"]).returncode != 0

    # A laptop sleep can leave a live-looking socket and a buffered message.
    inbox.marker.touch()
    inbox.generation.write_text("2\n")
    clock_offset = 0
    sleep_socket = SimulatedSocket()
    sleep_bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, call,
                                clock=lambda: api["now"]() + clock_offset)
    sleep_task = asyncio.create_task(sleep_bridge.run_socket(sleep_socket))
    await asyncio.wait_for(sleep_socket.received.wait(), 3)
    clock_offset = 30
    await sleep_socket.frames.put(event("asleep", message("sent while asleep")))
    try:
        await asyncio.wait_for(sleep_task, 3)
    except api["Disconnected"]:
        pass
    else:
        raise AssertionError("buffered message crossed the sleep boundary")
    assert sleep_socket.acks.empty()
    assert not any(row["slack_event_id"] == "Evasleep" for row in inbox.records())

def file_opener(*handlers):
    return build_opener(ProxyHandler({}), FileTransport(), *handlers)


with patch.dict(api["Slack"].download_image.__globals__, build_opener=file_opener):
    asyncio.run(scenario())


async def busy_delivery_retries_in_process_and_a_restart_refuses_it():
    global readiness
    readiness = ("held", True)
    os.utime(inbox.marker, (enabled_at, enabled_at))
    checks = []

    async def busy(script, *args, body=None):
        if script == "fm-inbox.sh":
            checks.append(script)
            if len(checks) == 1:
                raise asyncio.TimeoutError
            if len(checks) == 2:
                return b'{"schema":"fm-primary-ready.v1","lock":{"state":"held"},"can_receive":false}'
        if script == "fm-procevent-slack.sh":
            # The wake was published, but the listener did not get its receipt.
            result = await call(script, *args)
            assert result is not None
            raise asyncio.TimeoutError
        return await call(script, *args, body=body)

    socket = SimulatedSocket()
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, busy)
    task = asyncio.create_task(bridge.run_socket(socket))
    await asyncio.wait_for(socket.received.wait(), 3)
    posts_before, wakes_before, reactions_before = len(posts()), len(wakes()), len(reactions())
    records = await send(socket, event("busy", message("continue when free")))
    queued = next(record for record in records if record["slack_event_id"] == "Evbusy")
    number = queued["n"]
    await until(lambda: inbox.get(number).get("wake_backoff") == 2)
    await until(lambda: inbox.get(number).get("wake_backoff") == 4)
    assert inbox.get(number)["state"] == "saved" and len(wakes()) == wakes_before
    assert reactions()[reactions_before:] == [(str(number), "eyes")]
    assert len(posts()) == posts_before
    await until(lambda: inbox.get(number).get("wake_backoff") == 8, seconds=12)
    assert len(wakes()) == wakes_before + 1
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)

    aged = inbox.get(number)
    aged["wake_due"] = 0
    aged["slack_ts"] = f"{time.time() - api['MAX_AGE'] - 10:.6f}"
    assert float(aged["slack_ts"]) > enabled_at, "the aged turn is still in the current enable"
    inbox.put(aged)
    restarted = SimulatedSocket()
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, call)
    task = asyncio.create_task(bridge.run_socket(restarted))
    await until(lambda: inbox.get(number)["state"] == "refused")
    assert not inbox.marked(number, "waked"), "a restart must not run an unclaimed turn late"
    assert len(wakes()) == wakes_before + 1, "the queued turn is never waked after the restart"
    assert run(listener, "read", number).returncode != 0
    await until(lambda: any("continue when free" in body for body in posts()))
    notice = next(body for body in posts() if "continue when free" in body)
    assert "Resend any you still need" in notice, notice
    await until(lambda: (str(number), "warning") in reactions())
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)


asyncio.run(busy_delivery_retries_in_process_and_a_restart_refuses_it())


# A turn waiting out its backoff keeps its place: the session must not receive
# a correction before the instruction it corrects. A bridge command is answered
# by the listener itself, so it is not held behind that queue.
async def a_queued_turn_is_waked_before_the_turns_behind_it():
    global readiness
    readiness = ("held", False)
    inbox.marker.touch()
    os.utime(inbox.marker, (enabled_at, enabled_at))
    socket = SimulatedSocket()
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), SimulatedSlack(), call)
    task = asyncio.create_task(bridge.run_socket(socket))
    await asyncio.wait_for(socket.received.wait(), 3)
    waves, answered = len(wakes()), len(posts())
    first = next(record for record in await send(socket, event("doX", message("do X")))
                 if record["slack_event_id"] == "EvdoX")
    await until(lambda: inbox.get(first["n"]).get("wake_backoff") == 4)
    second = next(record for record in await send(socket, event("doY", message("actually, do Y")))
                  if record["slack_event_id"] == "EvdoY")
    await until(lambda: (str(second["n"]), "eyes") in reactions())
    await send(socket, event("askStatus", message("!status")))
    await until(lambda: len(posts()) > answered)
    assert "busy or starting" in posts()[-1], posts()[-1]
    assert inbox.get(second["n"])["state"] == "saved" and len(wakes()) == waves
    readiness = ("held", True)
    rung = [f"check: slack-message {first['n']}", f"check: slack-message {second['n']}"]
    await until(lambda: all(ring in [row[-1] for row in wakes()] for ring in rung), seconds=20)
    rows = [row[-1] for row in wakes()]
    assert rows.index(rung[0]) < rows.index(rung[1]), \
        "a turn waiting out its backoff is waked before the correction behind it"
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)


asyncio.run(a_queued_turn_is_waked_before_the_turns_behind_it())

# A routine socket refresh is not a sleep: a DM typed in the gap still runs,
# whether Slack redelivers it or the bounded catch-up finds it.
async def refresh_gap_runs_the_turn():
    global readiness
    readiness = ("held", True)
    inbox.marker.touch()
    os.utime(inbox.marker, (enabled_at, enabled_at))
    gap_slack = SimulatedSlack()
    gap_slack.history = []
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), gap_slack, call)
    first = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(first))
    await asyncio.wait_for(first.received.wait(), 3)
    await until(lambda: bridge.recovered)
    waves, notices = len(wakes()), len(posts())
    await first.frames.put({"type": "disconnect"})
    try:
        await asyncio.wait_for(task, 3)
    except api["Disconnected"]:
        pass
    else:
        raise AssertionError("disconnect did not end the socket")

    # The owner types while the listener is between sockets and the Mac awake.
    redelivered = message("deploy it")
    history_only = message("and tag the release")
    gap_slack.history = [history_only, redelivered]
    gap_slack.limit_next_page = False
    bridge.checkpoint = api["now"]() - 10
    second = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(second))
    await asyncio.wait_for(second.received.wait(), 3)
    # Slack buffers and redelivers the gap frame; the catch-up sees it too.
    await send(second, event("gap", redelivered))
    await until(lambda: bridge.recovered and len(wakes()) == waves + 2)

    def saved(sent):
        found = [record for record in inbox.records() if record["slack_ts"] == sent["ts"]]
        assert len(found) == 1, found
        return found[0]

    for sent, text in ((redelivered, "deploy it"), (history_only, "and tag the release")):
        record = saved(sent)
        assert record["state"] == "saved", record
        assert run(listener, "can-wake", record["n"]).returncode == 0
        assert json.loads(run(listener, "read", record["n"]).stdout)["text"] == text
    assert len(wakes()) == waves + 2, "a socket and history duplicate wakes the session once"
    assert not any(text in body for body in posts()[notices:]
                   for text in ("deploy it", "and tag the release")), \
        "a turn that ran is never named in a resend notice"

    await second.frames.put({"type": "disconnect"})
    try:
        await asyncio.wait_for(task, 3)
    except api["Disconnected"]:
        pass
    else:
        raise AssertionError("the second socket did not end")

asyncio.run(refresh_gap_runs_the_turn())

# Seed a fixture record directly to test a stale wake and the re-enable race
# without waiting 90 seconds or holding a connection.
inbox.marker.touch()
os.utime(inbox.marker, (enabled_at, enabled_at))
prior = pairing.message(message("old generation"), "Evprior")[0]
record = inbox.save(prior, inbox.enabled(), None)
inbox.generation.write_text("3\n")
assert run(adapter, "wake", record["n"]).returncode != 0
assert run(listener, "read", record["n"]).returncode != 0
assert inbox.get(record["n"])["refuse_reason"] == "previous-enable"
assert not inbox.marked(record["n"], "unreported"), \
    "a turn the owner switched off is not reported back to Slack"
expired = pairing.message(message("expired", f"{time.time() - 100:.6f}"), "Evexpired")[0]
record = inbox.save(expired, inbox.enabled(), None)
assert run(listener, "read", record["n"]).returncode != 0
assert inbox.get(record["n"])["refuse_reason"] == "expired"
assert inbox.marked(record["n"], "unreported"), \
    "a refusal the collector surfaced is owed the warning and the notice"
assert run(listener, "read", record["n"]).returncode != 0
assert inbox.marked(record["n"], "unreported"), "a re-read is not a new refused turn"

# A lost sequence counter must not collide with the records that survived.
inbox.sequence.unlink()
highest = max(int(path.stem) for path in inbox.messages.glob("*.json"))
kept = inbox.get(highest)
fresh = inbox.save(pairing.message(message("after counter loss"), "Evcounter")[0],
                   inbox.enabled(), None)
assert fresh["n"] == highest + 1
assert inbox.get(highest) == kept
# An interrupted reconnect notice must still be sent on the next pass.
async def retry_after_interrupted_report():
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, call)
    unrun = inbox.save(pairing.message(message("missed while interrupted"), "Evinterrupted")[0],
                       inbox.enabled(), "offline-unreported")
    bridge.remember(unrun)
    interrupt = True
    assert inbox.marked(unrun["n"], "unreported")

    async def flaky(script, *args, body=None):
        if interrupt and args[:2] == ("post", "reply"):
            raise asyncio.CancelledError
        return await call(script, *args, body=body)

    bridge.call = flaky
    try:
        await bridge.report_missed()
    except asyncio.CancelledError:
        pass
    assert inbox.marked(unrun["n"], "unreported")
    assert not any("missed while interrupted" in body for body in posts())
    interrupt = False
    await bridge.report_missed()
    assert any("missed while interrupted" in body for body in posts())
    assert (str(unrun["n"]), "warning") in reactions()
    assert not inbox.marked(unrun["n"], "unreported")
    await bridge.report_missed()
    assert sum("missed while interrupted" in body for body in posts()) == 1

asyncio.run(retry_after_interrupted_report())

# A notice the post helper durably queued must not be sent again on later passes.
async def one_notice_per_unrun_batch():
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, call)
    unrun = inbox.save(pairing.message(message("missed while queued"), "Evqueued")[0],
                       inbox.enabled(), "offline-unreported")
    bridge.remember(unrun)

    async def queued(script, *args, body=None):
        if args[:2] == ("post", "reply"):
            effects.append((script, args, body))
            return None
        return await call(script, *args, body=body)

    bridge.call = queued
    await bridge.report_missed()
    await bridge.report_missed()
    await bridge.report_missed()
    sent = [body for body in posts() if "missed while queued" in body]
    assert len(sent) == 1, sent
    assert not inbox.marked(unrun["n"], "unreported")

asyncio.run(one_notice_per_unrun_batch())

# A Mac sleep is not a routine refresh: the resume fence refuses what arrived
# while the listener was frozen, and says so once.
async def sleep_gap_refuses_and_reports():
    global readiness
    readiness = ("held", True)
    inbox.marker.touch()
    os.utime(inbox.marker, (enabled_at, enabled_at))
    quiet = SimulatedSlack()
    quiet.history = []
    offset = 0
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), quiet, call,
                           clock=lambda: api["now"]() + offset)
    first = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(first))
    await asyncio.wait_for(first.received.wait(), 3)
    await until(lambda: bridge.recovered)
    doorbells, notices, fence = len(wakes()), len(posts()), bridge.fence

    # The Mac sleeps, the owner DMs from their phone, the Mac comes back.
    asleep = message("deploy it while I am out")
    offset = 3 * api["POLL"] + 24
    await first.frames.put(event("asleep", asleep))
    try:
        await asyncio.wait_for(task, 3)
    except api["Disconnected"]:
        pass
    else:
        raise AssertionError("the sleep boundary did not end the socket")
    assert bridge.fence > fence, "a detected interruption moves the refusal fence"
    assert not any(row["slack_event_id"] == "Evasleep" for row in inbox.records())

    # Slack redelivers the buffered frame once the listener is back.
    quiet.history = [asleep]
    bridge.checkpoint = api["now"]() - 10
    second = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(second))
    await asyncio.wait_for(second.received.wait(), 3)
    await send(second, event("asleep", asleep))
    held = [row for row in inbox.records() if row["slack_ts"] == asleep["ts"]]
    assert len(held) == 1, held
    assert held[0]["state"] == "refused"
    assert held[0]["refuse_reason"] == "offline-unreported", held[0]["refuse_reason"]
    await bridge.report_missed()
    assert (str(held[0]["n"]), "warning") in reactions(), "a turn that did not run is warned"
    told = [body for body in posts()[notices:] if "deploy it while I am out" in body]
    assert len(told) == 1, told
    assert len(wakes()) == doorbells, "a turn from the sleep window is never waked"
    await bridge.report_missed()
    assert sum("deploy it while I am out" in body for body in posts()) == 1
    assert run(listener, "read", held[0]["n"]).returncode != 0

    # A DM sent once the Mac is back sits on the live side of the resume fence.
    awake = message("now that I am back", f"{float(api['now']()) + offset + 2:.6f}")
    revived = len(wakes())
    await send(second, event("awake", awake))
    live = next(row for row in inbox.records() if row["slack_ts"] == awake["ts"])
    assert live["state"] == "saved", live
    assert not inbox.marked(live["n"], "unreported")
    await until(lambda: len(wakes()) == revived + 1)
    assert run(listener, "can-wake", live["n"]).returncode == 0
    await bridge.report_missed()
    assert not any("now that I am back" in body for body in posts()), \
        "a turn sent after the resume is never named in a resend notice"

    await second.frames.put({"type": "disconnect"})
    try:
        await asyncio.wait_for(task, 3)
    except api["Disconnected"]:
        pass
    else:
        raise AssertionError("the second socket did not end")

asyncio.run(sleep_gap_refuses_and_reports())

# A turn the owner sent while the Mac was awake belongs to the session once it
# is waked, so a later resume fence neither refuses nor reports it.
async def waked_turn_outlives_the_resume_fence():
    global readiness
    readiness = ("held", True)
    inbox.marker.touch()
    os.utime(inbox.marker, (enabled_at, enabled_at))
    quiet = SimulatedSlack()
    quiet.history = []
    offset = 0
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), quiet, call,
                           clock=lambda: api["now"]() + offset)
    first = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(first))
    await asyncio.wait_for(first.received.wait(), 3)
    doorbells, notices = len(wakes()), len(posts())

    awake = message("ship the release")
    await send(first, event("preSleep", awake))
    held = next(row for row in inbox.records() if row["slack_ts"] == awake["ts"])
    await until(lambda: inbox.marked(held["n"], "waked"))
    assert len(wakes()) == doorbells + 1, "a ready session is waked for the turn"

    # The Mac sleeps with the turn still sitting in the session's wake queue.
    offset = 3 * api["POLL"] + 24
    await first.frames.put(event("preSleep", awake))
    try:
        await asyncio.wait_for(task, 3)
    except api["Disconnected"]:
        pass
    else:
        raise AssertionError("the sleep boundary did not end the socket")
    assert float(bridge.fence) > float(awake["ts"]), "the resume fence is past the waked turn"

    second = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(second))
    await asyncio.wait_for(second.received.wait(), 3)
    standing = next(row for row in inbox.records() if row["slack_ts"] == awake["ts"])
    assert standing["state"] == "saved", standing
    assert not inbox.marked(standing["n"], "unreported")
    await bridge.report_missed()
    assert not any("ship the release" in body for body in posts()[notices:]), \
        "a waked turn is never named in a resend notice"
    assert (str(standing["n"]), "warning") not in reactions()
    assert len(wakes()) == doorbells + 1, "the new socket does not wake the turn again"
    assert run(listener, "read", standing["n"]).returncode == 0, "the session still collects its turn"

    await second.frames.put({"type": "disconnect"})
    try:
        await asyncio.wait_for(task, 3)
    except api["Disconnected"]:
        pass
    else:
        raise AssertionError("the second socket did not end")
    bridge.publish(connected=False)

asyncio.run(waked_turn_outlives_the_resume_fence())

# A stall advances both clocks together, so it is not an interruption: the
# socket stays up and the turn sent while the Mac was awake still stands.
async def stall_keeps_the_socket_the_fence_and_the_turn():
    global readiness
    readiness = ("held", True)
    inbox.marker.touch()
    os.utime(inbox.marker, (enabled_at, enabled_at))
    quiet = SimulatedSlack()
    quiet.history = []
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), quiet, call)
    fence, notices = bridge.fence, len(posts())
    stalling = SimulatedSocket()
    acknowledge, stall = stalling.send, 2 * api["POLL"] + 0.2
    pause = stall

    async def stalled_ack(frame):
        nonlocal pause
        await acknowledge(frame)
        if pause:
            held, pause = pause, 0
            await asyncio.sleep(held)

    stalling.send = stalled_ack
    task = asyncio.create_task(bridge.run_socket(stalling))
    await asyncio.wait_for(stalling.received.wait(), 3)
    awake = message("ship it")
    await stalling.frames.put(event("stalled", awake))
    await until(lambda: any(row["slack_ts"] == awake["ts"] for row in inbox.records()))
    await asyncio.sleep(stall + api["POLL"] + 1)
    assert not task.done(), "a stall with both clocks advancing is not a reconnect"
    assert bridge.fence == fence, "a stall with no unobserved wall time keeps the fence"
    record = next(row for row in inbox.records() if row["slack_ts"] == awake["ts"])
    assert record["state"] == "saved", record
    assert not inbox.marked(record["n"], "unreported")
    assert run(listener, "can-wake", record["n"]).returncode == 0
    await bridge.report_missed()
    assert not any("ship it" in body for body in posts()[notices:]), \
        "a turn the Mac was awake for is never named in a resend notice"
    await stalling.frames.put({"type": "disconnect"})
    try:
        await asyncio.wait_for(task, 3)
    except api["Disconnected"]:
        pass
    else:
        raise AssertionError("the stalled socket did not end on a disconnect")
    bridge.publish(connected=False)

asyncio.run(stall_keeps_the_socket_the_fence_and_the_turn())

class Reconnecting:
    def __init__(self, sockets):
        self.sockets = sockets

    def __call__(self, url, **options):
        assert url.startswith("wss://")
        return self

    async def __aenter__(self):
        return self.sockets.pop()

    async def __aexit__(self, *details):
        return False

class SocketFailure(Exception):
    pass

# A sleep usually kills the socket before the poll loop sees the gap, so the
# drift baseline has to outlive one connection for the fence to move at all.
async def sleep_that_killed_the_socket_still_fences():
    global readiness
    readiness = ("held", True)
    inbox.marker.touch()
    os.utime(inbox.marker, (enabled_at, enabled_at))
    quiet = SimulatedSlack()
    quiet.history = []
    offset = 0
    asleep = message("deploy it from my phone")

    async def opener(_):
        return "wss://example.slack.com/socket"

    quiet.open = opener

    class Reset(SimulatedSocket):
        async def recv(self):
            frame = await super().recv()
            if json.loads(frame).get("type") != "reset":
                return frame
            # The Wi-Fi went down with the Mac, so the peer dropped the socket
            # at the same instant the wall clock stopped being watched.
            nonlocal offset
            offset = 3 * api["POLL"] + 24
            raise SocketFailure("connection reset by peer")

    second, first = Reset(), Reset()
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), quiet, call,
                           clock=lambda: api["now"]() + offset)
    task = asyncio.create_task(bridge.run(Reconnecting([second, first]), SocketFailure))
    await asyncio.wait_for(first.received.wait(), 3)
    await until(lambda: bridge.recovered)
    doorbells, notices, fence = len(wakes()), len(posts()), bridge.fence

    quiet.history = [asleep]
    bridge.checkpoint = api["now"]() - 10
    await first.frames.put({"type": "reset"})
    await until(lambda: bridge.fence > fence)
    await asyncio.wait_for(second.received.wait(), 6)
    await send(second, event("phoneAsleep", asleep))
    held = [row for row in inbox.records() if row["slack_ts"] == asleep["ts"]]
    assert len(held) == 1, held
    assert held[0]["state"] == "refused"
    assert held[0]["refuse_reason"] == "offline-unreported", held[0]["refuse_reason"]
    await bridge.report_missed()
    assert (str(held[0]["n"]), "warning") in reactions(), "a turn that did not run is warned"
    told = [body for body in posts()[notices:] if "deploy it from my phone" in body]
    assert len(told) == 1, told
    assert len(wakes()) == doorbells, "a turn from the sleep window is never waked"
    assert run(listener, "read", held[0]["n"]).returncode != 0
    inbox.marker.unlink()
    await asyncio.wait_for(task, 8)
    inbox.marker.touch()
    os.utime(inbox.marker, (enabled_at, enabled_at))

asyncio.run(sleep_that_killed_the_socket_still_fences())

async def status_heartbeat():
    def status():
        return json.loads(inbox.status_path.read_text())

    quiet = SimulatedSlack()
    quiet.history = []
    socket = SimulatedSocket()
    sockets = [socket]

    async def opener(_):
        if not sockets:
            raise api["SlackError"]("Slack apps.connections.open failed.")
        return "wss://example.slack.com/socket"

    quiet.open = opener
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), quiet, call, beat=.05)
    task = asyncio.create_task(bridge.run(Reconnecting(sockets), SocketFailure))
    await until(lambda: inbox.status_path.exists() and status()["connected"] is True)
    live = status()
    assert set(live) == {"pid", "heartbeat_at", "connected", "retention_swept"}, live
    assert live["pid"] == os.getpid() and live["retention_swept"] is True
    assert type(live["heartbeat_at"]) is int and abs(live["heartbeat_at"] - time.time()) < 5
    # A quiet connection still beats: no frame is sent while this waits.
    await until(lambda: status()["heartbeat_at"] > live["heartbeat_at"])
    await socket.frames.put({"type": "disconnect"})
    await until(lambda: status()["connected"] is False)
    offline = status()
    assert set(offline) == {"pid", "heartbeat_at", "connected", "retention_swept"}, offline
    await until(lambda: status()["heartbeat_at"] > offline["heartbeat_at"])
    assert status()["connected"] is False
    inbox.marker.unlink()
    await asyncio.wait_for(task, 6)
    assert status()["connected"] is False and status()["pid"] == os.getpid()

asyncio.run(status_heartbeat())

# Retention is a listener job even without a Slack connection.
async def offline_retention():
    inbox.marker.touch()
    os.utime(inbox.marker, (enabled_at, enabled_at))
    enable = inbox.enabled()
    timestamp = time.time()
    old = timestamp - 30 * 86400 - 60
    recent = timestamp - 30 * 86400 + 60

    def age(path, when):
        os.utime(path, (when, when))
        return path

    def seed(name, *, reason=None, collect=False, when=old, attachment=None):
        fields = pairing.message(message(name), "Ev" + name)[0]
        if attachment:
            fields["attachment_notices"] = [f"[Slack image: {attachment}]"]
        record = inbox.save(fields, enable, reason)
        if collect:
            assert run(listener, "read", record["n"]).returncode == 0
        return record["n"], age(inbox.messages / f"{record['n']}.json", when)

    def file(directory, name, when=old):
        path = directory / name
        path.write_bytes(image_bytes)
        return age(path, when)

    image = file(inbox.images, "FEXPIRED.png")
    unread_image = file(inbox.images, "FUNREAD.png")
    recent_image = file(inbox.images, "FRECENT.png", recent)
    shared_image = file(inbox.images, "FRETAINED.png")
    orphan = file(inbox.images, "FORPHAN.png")
    partial = file(inbox.images, ".FPARTIAL.png.9zq1")
    staging = file(inbox.images, ".FSTAGING.png.a4k7", timestamp)
    unrelated = file(inbox.images, "notes.txt")
    # The switch sweep and the listener can reach the same home by different
    # paths, so a notice written through one must still be read by the other.
    alias = inbox.root / "images-alias"
    alias.symlink_to(inbox.images, target_is_directory=True)
    spelled_image = file(inbox.images, "FSPELLED.png")
    def unreadable(number, when):
        path = inbox.messages / f"{number}.json"
        path.write_text("{not json")
        return age(path, when)

    corrupt_image = file(inbox.images, "FCORRUPT.png")
    young_image = file(inbox.images, "FYOUNG.png", recent)
    read_n, read = seed("handled", collect=True, attachment=image)
    inbox.mark(read_n, "waked")
    _, refused = seed("refused", reason="unsupported")
    _, recent_read = seed("recent", collect=True, when=recent, attachment=shared_image)
    _, spelled_read = seed("spelled", collect=True, when=recent, attachment=alias / "FSPELLED.png")
    unread_n, unread = seed("unread", attachment=unread_image)
    inbox.mark(unread_n, "waked")
    pending_n, pending = seed("pending", reason="offline-unreported")
    killed_record = inbox.messages / f".{unread_n}.json.9zq1"
    killed_record.write_text(unread.read_text())
    age(killed_record, old)
    staging_record = inbox.messages / ".424244.json.b7m2"
    staging_record.write_text('{"n":424244')
    age(staging_record, timestamp)
    stale_image = file(inbox.images, "FSTALEGEN.png")
    stale_n, stale = seed("stale-generation", attachment=stale_image)
    inbox.mark(stale_n, "waked")
    buried = json.loads(stale.read_text())
    buried["generation"] = enable[0] - 1
    stale.write_text(json.dumps(buried))
    age(stale, old)
    dead_image = file(inbox.images, "FDEADGEN.png")
    dead_n, dead_pending = seed("dead-pending", reason="offline-unreported", attachment=dead_image)
    expired_generation = json.loads(dead_pending.read_text())
    expired_generation["generation"] = enable[0] - 1
    dead_pending.write_text(json.dumps(expired_generation))
    age(dead_pending, old)
    outside = home / "outside-images"
    outside.mkdir(0o700)
    outside_image = file(outside, "FOUTSIDE.png")
    old_link = inbox.images / "FLINK.png"
    old_link.symlink_to(outside_image)

    opened = asyncio.Event()

    async def opener(_):
        opened.set()
        raise api["SlackError"]("Slack unreachable in fixture.")

    quiet = SimulatedSlack()
    quiet.open = opener
    bridge = api["Bridge"](inbox, pairing, enable, quiet, call, beat=.02)
    corrupt = unreadable(424242, old)
    young = unreadable(424243, recent)
    outside_record = outside / "record.json"
    outside_record.write_bytes(read.read_bytes())
    record_link = inbox.messages / "99999.json"
    record_link.symlink_to(outside_record)
    parked_images = inbox.root / "images-parked"
    inbox.images.rename(parked_images)
    inbox.images.symlink_to(outside, target_is_directory=True)
    sequence = inbox.sequence.read_bytes()

    with patch.dict(api["Bridge"].heartbeat.__globals__, RETENTION_SWEEP_INTERVAL=.05):
        task = asyncio.create_task(bridge.run(Reconnecting([]), SocketFailure))
        try:
            await asyncio.wait_for(opened.wait(), 3)
            await until(lambda: not read.exists() and not refused.exists())
            # A sweep that cannot finish says so instead of going quiet.
            await until(lambda: json.loads(inbox.status_path.read_text())["retention_swept"] is False)
            assert not inbox.marked(read_n, "waked")
            assert outside_image.read_bytes() == image_bytes
            assert inbox.images.is_symlink() and record_link.is_symlink() and outside_record.exists()
            assert inbox.sequence.read_bytes() == sequence
            inbox.images.unlink()
            parked_images.rename(inbox.images)

            # A later tick retries the image sweep after storage is restored.
            await until(lambda: not orphan.exists())
            await until(lambda: json.loads(inbox.status_path.read_text())["retention_swept"] is True)
            assert not image.exists()
            assert recent_image.exists() and recent_read.exists() and shared_image.exists()
            assert not partial.exists(), "a killed download leaves no image bytes behind"
            assert staging.exists(), "an in-flight download keeps its staged bytes"
            assert unrelated.exists(), "the sweep only unlinks the images it downloaded"
            assert spelled_read.exists() and spelled_image.exists(), \
                "a notice spelled through another path still keeps its image"
            assert not corrupt.exists(), "an unreadable record expires on age alone"
            assert not corrupt_image.exists(), "an unreadable record holds no image back"
            assert young.exists() and young_image.exists(), "an unreadable record is not deleted early"
            assert not stale.exists(), "a saved record from a dead generation expires"
            assert not stale_image.exists() and not inbox.marked(stale_n, "waked")
            assert old_link.is_symlink() and outside_image.exists()
            assert not dead_pending.exists(), "a dead generation stops owing a missed-message notice"
            assert not inbox.marked(dead_n, "unreported") and not dead_image.exists()
            assert pending.exists() and inbox.marked(pending_n, "unreported")
            assert unread.exists() and unread_image.exists() and inbox.marked(unread_n, "waked")
            assert not killed_record.exists(), "a killed record write leaves no DM text behind"
            assert staging_record.exists(), "an in-flight record write keeps its staged bytes"
            reply = run(listener, "read", unread_n)
            assert reply.returncode == 0 and str(unread_image) in json.loads(reply.stdout)["text"]
            assert unread.stat().st_mode & 0o777 == 0o600
            assert unread_image.exists(), "the image stays available while the session handles the read"

            # Once reporting clears the last pending record, the next tick
            # can expire it without starting a new socket or listener.
            await bridge.report_missed()
            await until(lambda: not pending.exists())
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            record_link.unlink()
            young.unlink()
            staging_record.unlink()

asyncio.run(offline_retention())

# Retention cannot depend on a live listener: the switch runs the same sweep,
# so data does not outlive a bridge that is switched off.
def switched_off_retention():
    old = time.time() - 30 * 86400 - 60
    fields = pairing.message(message("after disable"), "Evafterdisable")[0]
    left_image = inbox.images / "FLEFTOVER.png"
    left_image.write_bytes(image_bytes)
    fields["attachment_notices"] = [f"[Slack image: {left_image}]"]
    record = inbox.save(fields, inbox.enabled(), None)
    path = inbox.messages / f"{record['n']}.json"
    for target in (path, left_image):
        os.utime(target, (old, old))
    inbox.marker.unlink()
    assert inbox.enabled() is None
    assert run(listener, "sweep").returncode == 0
    assert not path.exists(), "a switched-off bridge does not keep saved DMs forever"
    assert not left_image.exists(), "a switched-off bridge does not keep images forever"

switched_off_retention()

# The switch records a nonzero sweep as a retention failure, so the verb must
# keep that exit for a sweep that genuinely could not run.
def benign_sweep_exits():
    held = os.open(inbox.messages, os.O_RDONLY | os.O_DIRECTORY)
    fcntl.flock(held, fcntl.LOCK_EX)
    try:
        assert run(listener, "sweep").returncode == 0, "contention is not a failed sweep"
    finally:
        os.close(held)
    parked = inbox.root / "inbox-parked"
    inbox.messages.rename(parked)
    try:
        assert run(listener, "sweep").returncode == 0, "nothing prepared is not a failed sweep"
    finally:
        parked.rename(inbox.messages)
    inbox.root.chmod(0o707)
    try:
        assert run(listener, "sweep").returncode == 1, "a sweep that cannot run still reports"
    finally:
        inbox.root.chmod(0o700)

benign_sweep_exits()

# The switch sweep retires records while a starting listener is still walking
# them, so the walk must skip one that vanished rather than hand on a hole.
def records_skip_a_retired_record():
    inbox.marker.touch()
    os.utime(inbox.marker, (enabled_at, enabled_at))
    seeded = [inbox.save(pairing.message(message(name), "Ev" + name)[0], inbox.enabled(), None)["n"]
              for name in ("walkone", "walktwo")]
    walk = inbox.records()
    first = next(walk)
    retired = next(number for number in seeded if number != first["n"])
    (inbox.messages / f"{retired}.json").unlink()
    rest = list(walk)
    assert None not in rest, "the walk handed on a record that vanished"
    assert retired not in [record["n"] for record in rest]
    # The real consumer of the walk must survive the same race.
    api["Bridge"](inbox, pairing, inbox.enabled(), SimulatedSlack(), call, beat=.02)
    for number in seeded:
        (inbox.messages / f"{number}.json").unlink(missing_ok=True)

records_skip_a_retired_record()

# report_missed unmarks exactly the records the sweep is deleting, so a mark
# another holder removes first must not truncate the rest of the pass.
def vanishing_mark_does_not_truncate():
    stale = time.time() - 30 * 86400 - 60
    orphan = inbox.images / "FTRUNCATE.png"
    orphan.write_bytes(image_bytes)
    os.utime(orphan, (stale, stale))
    fields = pairing.message(message("truncating"), "Evtruncating")[0]
    number = inbox.save(fields, inbox.enabled(), None)["n"]
    assert run(listener, "read", number).returncode == 0
    record = inbox.messages / f"{number}.json"
    os.utime(record, (stale, stale))
    inbox.mark(number, "waked")
    settled = api["entry_stat"]

    def racing(directory, name):
        found = settled(directory, name)
        if name.endswith(".waked"):
            (inbox.marks / name).unlink(missing_ok=True)
        return found

    with patch.dict(api["Inbox"].expire_records.__globals__, entry_stat=racing):
        inbox.expire(time.time() - api["LOCAL_RETENTION"])
    assert not record.exists() and not inbox.marked(number, "waked")
    assert not orphan.exists(), "a mark that vanished does not truncate the pass"

vanishing_mark_does_not_truncate()

# A lock another holder owns is contention, not a broken sweep: the tick
# retries on the next beat instead of warning and waiting a whole interval.
async def contended_sweep_retries():
    inbox.marker.touch()
    os.utime(inbox.marker, (enabled_at, enabled_at))
    fields = pairing.message(message("contended"), "Evcontended")[0]
    record = inbox.save(fields, inbox.enabled(), None)
    assert run(listener, "read", record["n"]).returncode == 0
    path = inbox.messages / f"{record['n']}.json"
    stale = time.time() - 30 * 86400 - 60
    os.utime(path, (stale, stale))
    quiet = SimulatedSlack()
    quiet.history = []
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), quiet, call, beat=.02)
    bridge.connected = True
    held = os.open(inbox.messages, os.O_RDONLY | os.O_DIRECTORY)
    fcntl.flock(held, fcntl.LOCK_EX)
    swept = lambda: json.loads(inbox.status_path.read_text())["retention_swept"]
    # A whole interval away, so only a tick that never gave up can expire it.
    with patch.dict(api["Bridge"].heartbeat.__globals__, RETENTION_SWEEP_INTERVAL=1000):
        before = json.loads(inbox.status_path.read_text())["heartbeat_at"]
        beat = asyncio.create_task(bridge.heartbeat())
        try:
            await until(lambda: json.loads(inbox.status_path.read_text())["heartbeat_at"] > before)
            assert path.exists(), "a held lock does not expire the record"
            assert swept() is True, "contention is not reported as a failed sweep"
            fcntl.flock(held, fcntl.LOCK_UN)
            await until(lambda: not path.exists())
            assert swept() is True
        finally:
            beat.cancel()
            await asyncio.gather(beat, return_exceptions=True)
            os.close(held)

asyncio.run(contended_sweep_retries())

class StatusWriter:
    """An inbox whose first `allowed` status writes land, the next `failing` fail."""

    def __init__(self, inbox, allowed, failing):
        self.inbox = inbox
        self.allowed = allowed
        self.failing = failing

    def __getattr__(self, name):
        return getattr(self.inbox, name)

    def status(self, **fields):
        if self.allowed:
            self.allowed -= 1
        elif self.failing:
            self.failing -= 1
            raise OSError("status write failed")
        self.inbox.status(**fields)

async def heartbeat_survives_a_transient_failure():
    inbox.marker.touch()
    os.utime(inbox.marker, (enabled_at, enabled_at))
    quiet = SimulatedSlack()
    quiet.history = []
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), quiet, call, beat=.02)
    bridge.connected = True
    brittle = StatusWriter(inbox, 0, api["MISSED_BEATS"] - 1)
    bridge.inbox = brittle
    before = json.loads(inbox.status_path.read_text())["heartbeat_at"]
    beat = asyncio.create_task(bridge.heartbeat())
    await until(lambda: json.loads(inbox.status_path.read_text())["heartbeat_at"] > before)
    assert brittle.failing == 0 and not beat.done()
    beat.cancel()

    bridge.inbox = StatusWriter(inbox, 0, 10 ** 6)
    beat = asyncio.create_task(bridge.heartbeat())
    try:
        await asyncio.wait_for(beat, 3)
    except OSError:
        pass
    else:
        raise AssertionError("a dead status writer did not stop the heartbeat")

    # A listener that cannot report liveness ends its run for the runner to
    # restart, instead of retrying the connection forever without admitting.
    opened = []

    async def opener(_):
        opened.append(len(opened) + 1)
        return "wss://example.slack.com/socket"

    stuck = SimulatedSlack()
    stuck.history = []
    stuck.open = opener
    sockets = [SimulatedSocket() for _ in range(3)]
    doomed = api["Bridge"](inbox, pairing, inbox.enabled(), stuck, call, beat=.02)
    # The write failure clears after the pulse dies, so a listener that took
    # the heartbeat for a socket error would reconnect here forever.
    doomed.inbox = StatusWriter(inbox, 1, api["MISSED_BEATS"])
    try:
        await asyncio.wait_for(doomed.run(Reconnecting(sockets), SocketFailure), 8)
    except api["Refused"]:
        pass
    else:
        raise AssertionError("a dead heartbeat did not end the run")
    assert opened == [1], "no second connection is opened after the pulse dies"
    assert len(sockets) == 2, "the socket was not reopened"

asyncio.run(heartbeat_survives_a_transient_failure())

# A turn that expires while the eyes reaction is in flight goes into the
# resend notice without reporting an unreachable session.
readiness = ("held", True)

async def expiry_during_the_eyes_reaction():
    aged = inbox.save(pairing.message(message("answer me soon",
                                              f"{time.time() - api['MAX_AGE'] + 1.5:.6f}"),
                                      "Evaged")[0], inbox.enabled(), None)

    async def slow(script, *args, body=None):
        if args[:3] == ("react", str(aged["n"]), "eyes"):
            await asyncio.sleep(2)
        return await call(script, *args, body=body)

    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, slow)
    doorbells, seen = len(wakes()), len(effects)
    await bridge.deliver(inbox.get(aged["n"]))
    assert len(wakes()) == doorbells, "an expired turn is not waked"
    refused = inbox.get(aged["n"])
    assert refused["state"] == "refused"
    assert refused["refuse_reason"] == "offline-unreported", refused["refuse_reason"]
    await bridge.report_missed()
    bodies = [body for _, args, body in effects[seen:] if args[:2] == ("post", "reply")]
    assert not any("unreachable" in body for body in bodies)
    assert any("answer me soon" in body for body in bodies)

asyncio.run(expiry_during_the_eyes_reaction())

# Lane C owns the reactions that close a turn. Observe them through the real
# posting helper's loopback Slack interface.
class FakeSlackAPI(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        api_calls.append((self.path, payload))
        if self.path == "/api/chat.update" and api_failures:
            self.send_error(api_failures.pop())
            return
        channel = "D999" if payload.get("text") == "/fm stow --bad-receipt" else pairing.dm
        raw = json.dumps({"ok": True, "ts": f"{time.time():.6f}", "channel": channel}).encode()
        if self.path == "/api/chat.postMessage":
            api_posts.append((payload, json.loads(raw)["ts"]))
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

api_calls = []
api_posts = []
api_failures = []
api_server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlackAPI)
api_worker = Thread(target=api_server.serve_forever, daemon=True)
api_worker.start()
poster = root / "bin/fm-slack-post.py"
loopback = {**os.environ, "FM_SLACK_TEST_API": f"http://127.0.0.1:{api_server.server_port}"}

def reacted(start=0):
    return [payload["name"] for path, payload in api_calls[start:] if path == "/api/reactions.add"]

async def lane_c_closes_the_turn():
    global readiness

    # Forward the Lane D dispatcher's public verbs to the real Lane C helper.
    async def dispatch(script, *args, body=None):
        if script == "fm-slack-post.py" or (script == "fm-slack.sh" and args[:1] in (("post",), ("react",), ("ask",))):
            done = subprocess.run([sys.executable, "-sE", str(poster), *args],
                                  input=body or "", text=True, capture_output=True,
                                  env=loopback, timeout=20)
            assert done.returncode == 0, done.stderr
            return b""
        return await call(script, *args, body=body)

    assert await api["command"]("fm-slack-post.py", "status") is not None, \
        "the listener's interpreter flags let Lane C's helper import its own module"

    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, dispatch)
    answered = inbox.save(pairing.message(message("!status"), "Evanswered")[0],
                          inbox.enabled(), None)
    await bridge.deliver(inbox.get(answered["n"]))
    assert inbox.get(answered["n"])["state"] == "read"
    assert [path for path, _ in api_calls] == [
        "/api/reactions.add", "/api/chat.postMessage", "/api/reactions.add",
        "/api/reactions.remove", "/api/reactions.remove",
    ]
    assert reacted() == ["eyes", "white_check_mark"], reacted()
    assert "Firstmate session:" in api_calls[1][1]["text"]

    # A busy session reaches its next pause minutes later; the turn it was
    # already handed is still collectable, and Lane C still closes it.
    mark = len(api_calls)
    held = inbox.save(pairing.message(message("ship the release"), "Evheld")[0],
                      inbox.enabled(), None)
    await bridge.deliver(inbox.get(held["n"]))
    assert reacted(mark) == ["eyes"], reacted(mark)
    assert inbox.marked(held["n"], "waked"), "a published wake leaves durable evidence"
    aged = inbox.get(held["n"])
    aged["slack_ts"] = f"{float(aged['slack_ts']) - 4 * 60:.6f}"
    inbox.put(aged)
    assert run(listener, "can-wake", held["n"]).returncode == 0, \
        "the queued wake stays consumable while the session holds the turn"
    collected = json.loads(run(listener, "read", held["n"]).stdout)
    assert collected["text"] == "ship the release"
    assert inbox.get(held["n"])["state"] == "read"
    assert not inbox.marked(held["n"], "unreported"), "a turn that ran is not reported missed"
    await dispatch("fm-slack.sh", "post", "reply", str(held["n"]), body="shipped")
    assert reacted(mark) == ["eyes", "white_check_mark"], reacted(mark)

    readiness = ("free", False)
    mark = len(api_calls)
    unanswered = inbox.save(pairing.message(message("are you there"), "Evunanswered")[0],
                            inbox.enabled(), None)
    await bridge.deliver(inbox.get(unanswered["n"]))
    assert inbox.get(unanswered["n"])["refuse_reason"] == "no-session"
    assert [path for path, _ in api_calls[mark:]] == ["/api/chat.postMessage", "/api/reactions.add",
                                                      "/api/reactions.remove"]
    assert reacted(mark) == ["warning"], reacted(mark)
    assert api_calls[-1][1]["name"] == "eyes", "a warning clears the acceptance mark"

    readiness = ("held", True)
    key = "review:firstmate/42"
    (inbox.root / "mirror").unlink(missing_ok=True)  # Remove the simulated toggle's placeholder.
    (inbox.root / "bearings.json").write_text(json.dumps({
        "pairing": {"SLACK_WORKSPACE_ID": pairing.workspace, "SLACK_APP_ID": pairing.app,
                    "SLACK_OWNER_USER_ID": pairing.owner, "SLACK_DM_CHANNEL_ID": pairing.dm},
        "next_check": time.time() + 3600, "next_event_check": time.time() + 3600,
    }))
    await dispatch("fm-slack.sh", "ask", "open", key, "--top-level",
                   body="Review https://example.test/pull/42")
    await dispatch("fm-slack-post.py", "drain")
    assert api_calls[-1] == ("/api/chat.postMessage", {
        "channel": pairing.dm, "text": "Review https://example.test/pull/42", "mrkdwn": True,
        "link_names": False, "unfurl_links": False, "unfurl_media": False,
    })
    thread = api_posts[-1][1]
    socket = SimulatedSocket()
    ask_bridge = api["Bridge"](inbox, pairing, inbox.enabled(), SimulatedSlack(), call)
    task = asyncio.create_task(ask_bridge.run_socket(socket))
    await asyncio.wait_for(socket.received.wait(), 3)
    replied = await send(socket, event("askAnswer", message("Approved", thread_ts=thread)))
    answer = next(record for record in replied if record["slack_event_id"] == "EvaskAnswer")
    await until(lambda: inbox.marked(answer["n"], "waked"))
    collected = json.loads(run(listener, "read", answer["n"]).stdout)
    assert (collected["text"], collected["bound_kind"], collected["bound_id"]) == ("Approved", "ask", key)
    await dispatch("fm-slack.sh", "post", "update", "task:firstmate/42",
                   "--from", str(answer["n"]), body="Review recorded")
    assert inbox.bindings()["task:firstmate/42"] == thread
    followed = await send(socket, event("askFollowUp", message("Hold off", thread_ts=thread)))
    later = next(record for record in followed if record["slack_event_id"] == "EvaskFollowUp")
    await until(lambda: inbox.marked(later["n"], "waked"))
    bound = json.loads(run(listener, "read", later["n"]).stdout)
    assert (bound["bound_kind"], bound["bound_id"]) == ("ask", key), bound
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)
    await dispatch("fm-slack.sh", "ask", "close", key)
    contextual_reply = "Approval recorded. Which route and date should we use?"
    await dispatch("fm-slack.sh", "post", "reply", str(answer["n"]), body=contextual_reply)
    reply = next(payload for path, payload in api_calls if payload.get("text") == contextual_reply)
    assert reply["thread_ts"] == thread

    # The prior standalone ask is closed. A conversation can then carry
    # several new holds without posting copies of what Firstmate already asked.
    first, second = "hold:route/1", "hold:date/1"
    mark = len(api_calls)
    for hold in (first, second):
        await dispatch("fm-slack.sh", "ask", "open", hold, "--slack-thread", thread, "--already-posted")
    await dispatch("fm-slack-post.py", "drain")
    assert len(api_calls) == mark

    async def collect_thread_reply(bridge, name, text):
        socket = SimulatedSocket()
        task = asyncio.create_task(bridge.run_socket(socket))
        try:
            await asyncio.wait_for(socket.received.wait(), 3)
            replied = await send(socket, event(name, message(text, thread_ts=thread)))
            record = next(item for item in replied if item["slack_event_id"] == "Ev" + name)
            await until(lambda: inbox.marked(record["n"], "waked"))
            return json.loads(run(listener, "read", record["n"]).stdout)
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    shared = await collect_thread_reply(ask_bridge, "sharedAsks", "Use the north route")
    assert shared["ask_ids"] == [second, first] and shared["bound_id"] is None, shared
    await dispatch("fm-slack.sh", "ask", "close", first)
    remaining = await collect_thread_reply(ask_bridge, "remainingAsk", "Friday works")
    assert (remaining["bound_kind"], remaining["bound_id"]) == ("ask", second), remaining
    generation = inbox.generation.read_text()
    inbox.generation.write_text(f"{int(generation) + 1}\n")
    try:
        new_bridge = api["Bridge"](inbox, pairing, inbox.enabled(), SimulatedSlack(), call)
        unbound = await collect_thread_reply(new_bridge, "oldAsk", "Changing the date")
        assert unbound["bound_kind"] != "ask" and "ask_ids" not in unbound, unbound
    finally:
        inbox.generation.write_text(generation)

    await dispatch("fm-slack.sh", "post", "update", "decision:buttons",
                   "--suggest-reply", "merge 66", "--suggest-reply", "say <word> & check",
                   body="Choose a reply.")
    post, thread = api_posts[-1]
    merge, second = post["blocks"][-1]["elements"]
    assert "thread_ts" not in post

    def click(name, button, **fields):
        return {
            "type": "interactive", "envelope_id": name,
            "payload": {
                "type": "block_actions", "api_app_id": pairing.app,
                "team": {"id": pairing.workspace}, "user": {"id": pairing.owner, "team_id": pairing.workspace},
                "channel": {"id": pairing.dm},
                "container": {"type": "message", "message_ts": thread, "channel_id": pairing.dm},
                "message": {"ts": thread, "text": post["text"]},
                "actions": [{**button, "block_id": post["blocks"][-1]["block_id"],
                             "action_ts": f"{time.time():.6f}"}],
                **fields,
            },
        }

    async def admit(bridge, envelope):
        await bridge.admit(socket, envelope, queue)
        ack, records = socket.acks.get_nowait()
        assert ack == {"envelope_id": envelope["envelope_id"]}
        return records

    def post_command(*args):
        return subprocess.run([sys.executable, "-sE", str(poster), *args], env=loopback,
                              capture_output=True, text=True, timeout=20)

    socket, queue = SimulatedSocket(), asyncio.Queue()
    staging = inbox.root / "pending-posts"
    original = list(inbox.records())
    new_wakes = len(wakes())
    for key, value in (
        ("api_app_id", "AWRONG"), ("team", {"id": "TWRONG"}), ("user", {"id": "UWRONG"}),
        ("channel", {"id": "DWRONG"}), ("container", {"type": "view", "message_ts": thread}),
    ):
        await admit(bridge, click("rejected", merge, **{key: value}))
    assert not list(staging.glob("note-*.json")), "an unpaired click is dropped without a reply"
    copy = click("copied", merge)
    copy["payload"]["message"]["ts"] = copy["payload"]["container"]["message_ts"] = f"{time.time():.6f}"
    await admit(bridge, copy)
    expired = click("expired", merge)
    expired["payload"]["actions"][0]["action_ts"] = f"{time.time() - 3600:.6f}"
    await admit(bridge, expired)
    assert queue.empty() and list(inbox.records()) == original and len(wakes()) == new_wakes
    staged = sorted(staging.glob("note-*.json"))
    assert len(staged) == 2 and all("no longer available" in json.loads(path.read_text())["note_text"]
                                    for path in staged), "the owner is told why a click did nothing"

    (inbox.root / "bearings.json").write_text(json.dumps({
        "pairing": pairing.fields(), "next_check": time.time() + 3600,
        "next_event_check": time.time() + 3600,
    }))
    # Clear the simulated !mirror marker before draining with the real helper.
    assert post_command("mirror", "off").returncode == 0
    def replacement():
        start = len(api_calls)
        assert post_command("drain").returncode == 0
        update, = [payload for path, payload in api_calls[start:] if path == "/api/chat.update"]
        assert update["ts"] == thread
        return update["blocks"][-1]

    def restored(block):
        assert block["type"] == "actions" and block["elements"] == [merge, second]

    await admit(bridge, click("lost", second))
    lost = queue.get_nowait()
    assert "say <word> & check" in (replacement())["elements"][0]["text"]
    restarted = api["Bridge"](inbox, pairing, inbox.enabled(), slack, dispatch)
    restarted.restore(asyncio.Queue())
    assert inbox.get(lost["n"])["state"] == "refused"
    restored(replacement())

    # A handed-off click that nobody reads expires even outside the delivery queue.
    await admit(bridge, click("uncollected", second))
    waiting = queue.get_nowait()
    await bridge.deliver(waiting)
    assert inbox.marked(waiting["n"], "waked")
    assert "say <word> & check" in replacement()["elements"][0]["text"]
    waiting = inbox.get(waiting["n"])
    waiting["saved_at"] -= api["QUEUE_MAX_AGE"]
    inbox.put(waiting)
    pulse = api["Bridge"](inbox, pairing, inbox.enabled(), slack, dispatch, beat=.01)
    task = asyncio.create_task(pulse.heartbeat())
    try:
        await until(lambda: inbox.get(waiting["n"])["state"] == "refused")
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
    restored(replacement())
    new_wakes = len(wakes())

    # A click the bridge cannot run keeps the suggestion clickable.
    readiness = ("free", False)
    await admit(bridge, click("no_session", merge))
    unrun = queue.get_nowait()
    assert "merge 66" in (replacement())["elements"][0]["text"]
    await bridge.deliver(unrun)
    restored(replacement())
    assert inbox.get(unrun["n"])["refuse_reason"] == "no-session"

    readiness = ("held", True)
    mark = len(api_calls)
    original = list(inbox.records())
    pressed = click("merge", merge)
    pressed["payload"]["actions"][0]["text"]["text"] = "untrusted text"
    drain = asyncio.create_task(bridge.drain_outbox())
    await asyncio.sleep(0)
    start = time.monotonic()
    assert await admit(bridge, pressed) == original, "interaction ack precedes local work"
    turn = queue.get_nowait()
    assert (turn["text"], turn["source"], turn["thread_ts"]) == ("merge 66", "button", thread)
    assert (turn["bound_kind"], turn["bound_id"]) == ("decision", "buttons")
    for _ in range(100):
        clicked = [payload for path, payload in api_calls[mark:] if path == "/api/chat.update"]
        if clicked:
            break
        await asyncio.sleep(0.02)
    print(f"Fake Slack click to replacement: {time.monotonic() - start:.3f}s")
    drain.cancel()
    await asyncio.gather(drain, return_exceptions=True)
    assert len(clicked) == 1 and clicked[0]["ts"] == thread
    assert [b["type"] for b in clicked[0]["blocks"]] == ["section", "context"]
    line = clicked[0]["blocks"][-1]["elements"][0]["text"]
    assert "merge 66" in line and "sent by you" not in line
    assert inbox.get(turn["n"])["state"] == "saved"
    await bridge.deliver(turn)
    number = turn["n"]
    assert wakes()[new_wakes:] == [["check", "slack-push", f"check: slack-message {number}"]]
    assert api_calls[-1][1]["timestamp"] == thread
    assert not list(staging.glob("button-*.json")), "a published wake does not spend the offer"
    await admit(bridge, click("repeat", second))
    restarted = api["Bridge"](inbox, pairing, inbox.enabled(), slack, dispatch)
    await admit(restarted, click("repeat_after_restart", merge))
    assert queue.empty(), "a click still being handled holds the whole offer"
    held = sorted(staging.glob("note-*.json"))[-2:]
    assert all("already being handled" in json.loads(path.read_text())["note_text"]
               for path in held), held

    # A cold restart keeps a waked turn no session collected: the click is
    # still being handled, so its offer stays unspent until the turn resolves.
    cold = asyncio.Queue()
    restarted.restore(cold)
    assert cold.empty(), "a waked turn is already the session's and is not handed out again"
    assert number in [record["n"] for record in restarted.uncollected()]
    assert inbox.get(number)["state"] == "saved"
    assert not list(staging.glob("button-*.json"))
    waiting_turn = inbox.get(number)
    assert waiting_turn["text"] == "merge 66"
    waiting_turn["slack_ts"] = f"{float(waiting_turn['slack_ts']) - 4 * 60:.6f}"
    inbox.put(waiting_turn)
    assert run(listener, "can-wake", number).returncode == 0
    assert json.loads(run(listener, "read", number).stdout)["text"] == "merge 66"
    assert [path.name for path in staging.glob("button-*.json")] == [f"button-{number:024d}.json"], \
        "the collected click spends the offer"
    assert run(listener, "read", number).returncode != 0
    await dispatch("fm-slack.sh", "post", "reply", str(number), body="Reply collected.")
    assert api_posts[-1][0]["thread_ts"] == thread
    assert reacted(mark) == ["eyes", "white_check_mark"], reacted(mark)
    assert all(payload["timestamp"] == thread for path, payload in api_calls[mark:]
               if path.startswith("/api/reactions."))

    # A failed chat.update keeps the offer spent, and the pending private
    # explanations still go out. A later retry must not restore any button.
    api_failures.append(500)
    spent = len(api_calls)
    failed = post_command("drain")
    assert failed.returncode == 1 and "queued for retry" in failed.stderr, failed.stderr
    updates = [payload for path, payload in api_calls[spent:] if path == "/api/chat.update"]
    assert len(updates) == 1 and updates[0]["ts"] == thread
    assert updates[0]["text"] == post["text"]
    assert [block["type"] for block in updates[0]["blocks"]] == ["section", "context"], \
        "the accepted click removes every button on the offer"
    assert updates[0]["blocks"][1]["elements"][0]["text"] == "✅ merge 66 — sent by you"
    private = [payload for path, payload in api_calls[spent:] if path == "/api/chat.postEphemeral"]
    assert [payload["user"] for payload in private] == [pairing.owner] * 2, private
    assert sum("already being handled" in payload["text"] for payload in private) == 2
    assert not list(staging.glob("note-*.json"))

    # The offer is spent for every button on it, not only the one clicked.
    minimal = click("second", second)
    del minimal["payload"]["message"], minimal["payload"]["channel"]
    await admit(restarted, minimal)
    assert queue.empty()
    staged = list(staging.glob("note-*.json"))
    assert len(staged) == 1 and "already used" in json.loads(staged[0].read_text())["note_text"]

    pending_update, = staging.glob("button-*.json")
    retry_job = json.loads(pending_update.read_text())
    retry_job["not_before"] = 0
    pending_update.write_text(json.dumps(retry_job))
    start_retry = len(api_calls)
    assert post_command("drain").returncode == 0
    retried = [payload for path, payload in api_calls[start_retry:] if path == "/api/chat.update"]
    assert retried == updates, "successful retry must retain the checked reply without any buttons"
    assert not list(staging.glob("button-*.json")), "confirmed update retires the job"

    # The click that ran counts exactly as typing that text in the thread.
    typed = event("sameText", message("merge 66", thread_ts=thread))
    await admit(restarted, typed)
    replied = queue.get_nowait()
    for field in ("text", "channel", "thread_ts", "user", "bound_kind", "bound_id"):
        assert turn[field] == replied[field], field
    assert "source" not in replied

    # Advancing the enable invalidates an otherwise valid unclicked offer.
    await dispatch("fm-slack.sh", "post", "update", "decision:buttons",
                   "--suggest-reply", "later", body="Another option.")
    post, thread = api_posts[-1]
    to_expire, = post["blocks"][-1]["elements"]
    # The new offer is a reply in the bound decision thread.
    parent = post["thread_ts"]
    inbox.generation.write_text(f"{inbox.enabled()[0] + 1}\n")
    new_bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, dispatch)
    old_click = click("old_enable", to_expire)
    old_click["payload"]["message"]["thread_ts"] = parent
    await admit(new_bridge, old_click)
    assert queue.empty()
    aged_note = json.loads(sorted(staging.glob("note-*.json"))[-1].read_text())
    assert "no longer available" in aged_note["note_text"]


async def slash_commands():
    global readiness
    readiness = ("held", True)
    inbox.generation.write_text(str(inbox.enabled()[0] + 1) + "\n")
    socket = SimulatedSocket()
    root_started = asyncio.Event()
    release_root = asyncio.Event()
    first_api_call, first_wake = len(api_calls), len(wakes())

    async def dispatch(script, *args, body=None):
        if script == "fm-slack.sh" and args[0] in ("slash-root", "post", "react"):
            if args[0] == "slash-root":
                root_started.set()
                await release_root.wait()
            done = await asyncio.to_thread(
                subprocess.run, [sys.executable, "-sE", str(poster), *args],
                input=body or "", capture_output=True, text=True, env=loopback, timeout=20,
            )
            return done.stdout.encode() if done.returncode == 0 else None
        return await call(script, *args, body=body)

    async def invoke(name, text, trigger=None, **overrides):
        payload = {"command": "/fm", "team_id": pairing.workspace, "user_id": pairing.owner,
                   "channel_id": "C999", "text": text, **overrides}
        if trigger:
            payload["trigger_id"] = trigger
        await socket.frames.put({"type": "slash_commands", "envelope_id": name,
                                 "accepts_response_payload": True, "payload": payload})
        ack, records = await asyncio.wait_for(socket.acks.get(), 3)
        assert ack["envelope_id"] == name and ack["payload"]["response_type"] == "ephemeral", ack
        return ack["payload"]["text"], records

    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), SimulatedSlack(), dispatch)
    task = asyncio.create_task(bridge.run_socket(socket))
    try:
        await asyncio.wait_for(socket.received.wait(), 3)
        before = list(inbox.records())
        for name, identities in (("nonOwner", {"user_id": "U999"}),
                                 ("wrongTeam", {"team_id": "T999"}),
                                 ("wrongApp", {"api_app_id": "A999"})):
            reply, records = await invoke(name, "mirror off", **identities)
            assert "not available to you" in reply and records == before
        for name, text in (("noArgs", ""), ("help", " help ")):
            reply, records = await invoke(name, text, api_app_id=pairing.app)
            assert all(usage in reply for usage in ("`/fm bearings`", "`/fm stow`", "`/fm mirror off`"))
            assert records == before
        assert len(api_calls) == first_api_call and len(wakes()) == first_wake

        text = 'lavish-url https://example.test/?x=1&y=2  "two words"\n<@U999>'
        # Slack's documented Socket Mode payload can omit api_app_id.
        reply, records = await invoke("runCommand", text, "same-trigger")
        assert "Firstmate DM" in reply and records == before
        await asyncio.wait_for(root_started.wait(), 3)
        assert len(api_calls) == first_api_call, "ack should not wait for chat.postMessage"
        await invoke("retriedCommand", text, "same-trigger")
        release_root.set()
        await until(lambda: len(wakes()) == first_wake + 1)
        number = int(wakes()[-1][-1].split()[-1])
        await until(lambda: inbox.marked(number, "waked"))
        record = inbox.get(number)
        assert record["channel"] == pairing.dm and record["user"] == pairing.owner
        assert record["thread_ts"] == record["slack_ts"] and record["state"] == "saved"
        assert api_calls[first_api_call] == ("/api/chat.postMessage", {
            "channel": pairing.dm, "text": escape("/fm " + text, quote=False), "mrkdwn": False,
            "unfurl_links": False, "unfurl_media": False, "link_names": False,
        })
        assert reacted(first_api_call) == ["eyes"]

        record["slack_ts"] = f"{float(record['slack_ts']) - 4 * 60:.6f}"
        inbox.put(record)
        claimed = json.loads(run(listener, "read", number).stdout)
        assert run(listener, "read", number).returncode != 0
        await dispatch("fm-slack.sh", "post", "reply", str(number), body="finished")
        assert ("/api/chat.postMessage", record["thread_ts"]) in [
            (path, payload.get("thread_ts")) for path, payload in api_calls[first_api_call:]]

        await invoke("retryAfterRead", text, "same-trigger")
        await invoke("badReceipt", "stow --bad-receipt")
        await until(lambda: any(payload.get("text") == "/fm stow --bad-receipt"
                                for _, payload in api_calls[first_api_call:]))
        await send(socket, event("typedCommand", message(escape("!" + text, quote=False))))
        await until(lambda: len(wakes()) == first_wake + 2)
        typed_number = int(wakes()[-1][-1].split()[-1])
        await until(lambda: inbox.marked(typed_number, "waked"))
        typed = json.loads(run(listener, "read", typed_number).stdout)
        assert claimed["text"] == typed["text"] == "!" + text
        assert sum(payload.get("text") == escape("/fm " + text, quote=False)
                   for _, payload in api_calls[first_api_call:]) == 1
        assert not any(record["text"] == "!stow --bad-receipt" for record in inbox.records())
        assert all(payload["channel"] == pairing.dm for _, payload in api_calls[first_api_call:]
                   if "channel" in payload)
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)


# A receipt lost to the subprocess cap or to a routine reconnect may still have
# made the root, so the invocation is reported rather than dropped or reposted.
async def slash_receipt_loss():
    global readiness
    readiness = ("held", True)
    posted = asyncio.Event()
    release = asyncio.Event()
    lose = {"receipt": False}

    async def dispatch(script, *args, body=None):
        if script == "fm-slack.sh" and args[0] in ("slash-root", "post", "react"):
            done = await asyncio.to_thread(
                subprocess.run, [sys.executable, "-sE", str(poster), *args],
                input=body or "", capture_output=True, text=True, env=loopback, timeout=20,
            )
            if args[0] == "slash-root" and lose["receipt"] and (body or "").startswith("/fm "):
                assert done.returncode == 0, done.stderr
                posted.set()
                await release.wait()
                raise asyncio.TimeoutError
            return done.stdout.encode() if done.returncode == 0 else None
        return await call(script, *args, body=body)

    async def invoke(socket, name, text):
        await socket.frames.put({"type": "slash_commands", "envelope_id": name,
                                 "accepts_response_payload": True,
                                 "payload": {"command": "/fm", "team_id": pairing.workspace,
                                             "user_id": pairing.owner, "channel_id": "C999",
                                             "trigger_id": name, "text": text}})
        ack, _ = await asyncio.wait_for(socket.acks.get(), 3)
        assert "Firstmate DM" in ack["payload"]["text"], ack

    def notices(start, text):
        return [payload for _, payload in api_calls[start:]
                if "could not confirm" in payload.get("text", "") and f"/fm {text}" in payload["text"]]

    def roots(start, text):
        return [payload for _, payload in api_calls[start:] if payload.get("text") == f"/fm {text}"]

    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), SimulatedSlack(), dispatch)
    socket = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(socket))
    try:
        await asyncio.wait_for(socket.received.wait(), 3)
        first_api_call, first_wake = len(api_calls), len(wakes())

        # The root reaches Slack and the receipt is then lost to the 12 s cap.
        lose["receipt"] = True
        await invoke(socket, "timedOut", "stow")
        await asyncio.wait_for(posted.wait(), 5)
        release.set()
        await until(lambda: notices(first_api_call, "stow"))
        assert len(roots(first_api_call, "stow")) == 1, "an unconfirmed root is never reposted"
        assert all(payload["channel"] == pairing.dm for payload in notices(first_api_call, "stow"))
        assert "!stow" in notices(first_api_call, "stow")[0]["text"]
        await until(lambda: not bridge.pending_slashes)
        assert not any(record["text"] == "!stow" for record in inbox.records()), \
            "an unconfirmed invocation saves no turn"
        assert len(wakes()) == first_wake, "an unconfirmed invocation never reaches the session"

        # A command too long to quote twice is never offered back truncated.
        posted.clear()
        release.clear()
        lavish = "lavish-url https://example.test/?q=" + "x" * 240
        await invoke(socket, "longTimedOut", lavish)
        await asyncio.wait_for(posted.wait(), 5)
        release.set()
        await until(lambda: notices(first_api_call, lavish[:40]))
        notice = notices(first_api_call, lavish[:40])[-1]["text"]
        assert "!lavish-url" not in notice, notice
        assert "full command here with ! in place of /" in notice, notice

        # Slack asks for a reconnect while the same call is outstanding.
        posted.clear()
        release.clear()
        await invoke(socket, "disconnected", "bearings")
        await asyncio.wait_for(posted.wait(), 5)
        await socket.frames.put({"type": "disconnect"})
        try:
            await asyncio.wait_for(task, 10)
        except api["Disconnected"]:
            pass
        else:
            raise AssertionError("disconnect did not end the socket")
        assert notices(first_api_call, "bearings"), "a reconnect reports the lost receipt"
        assert not bridge.pending_slashes

        lose["receipt"] = False
        socket = SimulatedSocket()
        task = asyncio.create_task(bridge.run_socket(socket))
        await asyncio.wait_for(socket.received.wait(), 3)
        await invoke(socket, "afterReconnect", "stow")
        await until(lambda: len(roots(first_api_call, "stow")) == 2)
        assert len(roots(first_api_call, "bearings")) == 1, \
            "a reported invocation is not replayed on the next connection"
        await until(lambda: len(wakes()) > first_wake)
        waked = inbox.get(int(wakes()[-1][-1].split()[-1]))
        assert waked["text"] == "!stow", "the owner's retry reaches the session once"
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)

def rich(*items, kind="rich_text_section"):
    return [{"type": "rich_text", "elements": [{"type": kind, "elements": list(items)}]}]


def listing(style, *items, **fields):
    """Slack's list. An item is its text or a list of pieces."""
    return {"type": "rich_text_list", "style": style, "indent": 0, "border": 0, **fields, "elements": [
        {"type": "rich_text_section", "elements": [words(item)] if isinstance(item, str) else item} for item in items]}


def parts(*elements):
    """Rich text from lists, and from text between them."""
    return [{"type": "rich_text", "elements": [
        {"type": "rich_text_section", "elements": [words(part)]} if isinstance(part, str) else part
        for part in elements]}]


def words(text, **style):
    return {"type": "text", "text": text, **({"style": style} if style else {})}


original_call = call

# Named checks are what docs/skydive-promises.md points at. A name is printed
# only once everything since its checking() has run.
current = None

def checking(name):
    global current
    if current:
        print(f"ok - listener: {current}", flush=True)
    current = name

async def skydive_typing():
    """!skydive reaches the typing app once, exactly, and never a session."""
    global readiness
    typing = api["skydive"]
    readiness = ("held", True)
    effects.clear()
    slack.history = []
    sends, result = [], [("sent", None, None)]

    def send_words(root, text, number, agreed=None):
        assert agreed is None, "an ordinary message replaces nothing"
        # No words is a press of Continue. The record says which one it is.
        record = next(r for r in inbox.records() if (r.get("skydive", {}).get("state") == "attempting"
                                                     and r["skydive"].get("text") == text))
        assert str(record["n"]) == str(number)
        assert ("continue" in record["skydive"]) == (text is None)
        sends.append((text, record["skydive"]["state"], record["state"]))
        if isinstance(result[0], Exception):
            raise result[0]
        return *result[0], None

    def outcome(n):
        return inbox.get(n)["skydive"]

    def replies(n):
        return [(args[3:], body) for _, args, body in effects if args[:3] == ("post", "reply", str(n))]

    def watches(n):
        return [args for _, args, _ in effects if args[:1] == ("skydive",) and args[2] == str(n)]

    watch_failures = 0

    async def call(script, *args, body=None):
        nonlocal watch_failures
        answer = await original_call(script, *args, body=body)
        if args[:1] == ("skydive",) and watch_failures:
            watch_failures -= 1
            return None
        return answer

    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, call)
    socket = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(socket))
    await asyncio.wait_for(socket.received.wait(), 3)
    count = 0

    async def dm(text, **fields):
        nonlocal count
        count += 1
        name = f"typing{count}"
        records = await send(socket, event(name, message(text, **fields)))
        found = [r["n"] for r in records if r["slack_event_id"] == "Ev" + name]
        if not found:
            return None
        await until(lambda: inbox.get(found[0]).get("skydive", {}).get("state") == "replied")
        return found[0]

    first_wake = len(wakes())
    with patch.object(typing, "send", send_words):
        checking("nothing is typed while switched off")
        # Off until the owner turns it on, and still not a session's request.
        n = await dm("!skydive hello", blocks=rich(words("!skydive hello")))
        assert not sends and outcome(n)["outcome"] == "not-sent"
        assert replies(n) == [(("--notice",), "Not sent to Skydive: typing into Skydive is switched off.")]
        assert (str(n), "warning") in reactions()
        (config / "skydive-typing").touch()
        assert "skydive" not in api["slash_help"]().lower()

        checking("the exact words go once")
        typed = "!skydive  Yes, approve A &amp;amp; B &lt;now&gt;\n\n- see <http://x.test|x.test> <!here> \u00e9e\u0301 "
        exact = " Yes, approve A &amp; B <now>\n\n- see x.test @here \u00e9e\u0301 "
        n = await dm(typed, blocks=rich(words("!skydive  Yes, approve A &amp; B <now>\n\n- see "),
                                        {"type": "link", "url": "http://x.test", "text": "x.test"}, words(" "),
                                        {"type": "broadcast", "range": "here"}, words(" \u00e9e\u0301 ")))
        assert sends == [(exact, "attempting", "read")], sends
        assert replies(n) == [((), "Sent to Skydive.")]
        # The watch starts before the reply, once, and never carries the words.
        assert watches(n) == [("skydive", "watch", str(n), "--sent")]
        order = [args[:1] for _, args, _ in effects if args[:1] in (("skydive",), ("post",)) and str(n) in args]
        assert order == [("skydive",), ("post",)], order
        assert outcome(n)["text"] == exact and outcome(n)["finished_at"] >= outcome(n)["attempted_at"]
        assert (inbox.messages / f"{n}.json").stat().st_mode & 0o777 == 0o600

        checking("no session can read the words")
        # No reader hands the words to an agent.
        for verb in ("read", "show"):
            shown = run(listener, verb, n)
            assert shown.returncode and "approve" not in shown.stdout + shown.stderr
        assert run(listener, "can-wake", n).returncode
        assert f"Slack DM {n} " not in run(listener, "unanswered").stdout

        checking("lists, bold and italics leave the same words")
        steps = parts("!skydive Do this:\n", listing("ordered", "Open A", "Check:"),
                      listing("bullet", "the date", "the total", indent=1), listing("bullet", "in dollars", indent=2),
                      listing("ordered", "Stop", offset=2), "\nThen tell me.")
        sent = ("Do this:\n1. Open A\n2. Check:\n    \u25e6 the date\n    \u25e6 the total\n"
                "        \u25aa in dollars\n3. Stop\n\nThen tell me.")
        both = {"bold": True, "italic": True}
        for text, blocks, exact in (
            # Blank lines, indentation and the marks themselves can differ between Slack's copies.
            ("!skydive Do this:\n1. Open A\n2. Check:\n    \u25e6 the date\n    \u25e6 the total\n"
             "        \u25aa\ufe0e in dollars\n3. Stop\n\nThen tell me.", steps, sent),
            ("!skydive Do this:\n\n1. Open A\n2. Check:\n\u2022 the date\n\u2022 the total\n\u2022 in dollars\n"
             "1. Stop\nThen tell me.", steps, sent),
            ("!skydive\n\u2022 a\n\u2022 b", parts("!skydive\n", listing("bullet", "a", "b")), "\u2022 a\n\u2022 b"),
            ("!skydive\n\u2022 a\nb", parts("!skydive", listing("bullet", "a"), "b"), "\u2022 a\nb"),
            ("!skydive x\n5. a\n    d. b\n    e. c\n        iv. d\n        v. e",
             parts("!skydive x", listing("ordered", "a", offset=4), listing("ordered", "b", "c", indent=1, offset=3),
                   listing("ordered", "d", "e", indent=2, offset=3)),
             "x\n5. a\n    d. b\n    e. c\n        iv. d\n        v. e"),
            # Typed marks stay, inside a list and out of one.
            ("!skydive 2*3 _x_ *y* \u2022 z", rich(words("!skydive 2*3 _x_ *y* \u2022 z")), "2*3 _x_ *y* \u2022 z"),
            ("!skydive x\n\u2022 1. *a*\n\u2022 *b*",
             parts("!skydive x\n", listing("bullet", "1. *a*", [words("b", bold=True)])), "x\n\u2022 1. *a*\n\u2022 b"),
            ("!skydive *now* _or_ *_never_* ok",
             rich(words("!skydive "), words("now ", bold=True), words("or", italic=True), words(" "),
                  words("never", **both), words(" ok")), "now or never ok"),
            ("!skydive *now *or", rich(words("!skydive "), words("now ", bold=True), words("or")), "now or"),
            ("!skydive *see <https://x.test/a>*\n*b* *2*",
             rich(words("!skydive "), words("see ", bold=True),
                  {"type": "link", "url": "https://x.test/a", "style": {"bold": True}}, words("\nb", bold=True),
                  words(" "), words("2", bold=True)), "see https://x.test/a\nb 2"),
            ("!skydive x\n\u2022 *a*\n\u2022 b", parts("!skydive x\n", listing("bullet", [words("a ", bold=True)], "b")),
             "x\n\u2022 a \n\u2022 b"),
            ("!skydive *x: *\n\u2022 *a *\n\u2022 * b*", [{"type": "rich_text", "elements": [
                {"type": "rich_text_section", "elements": [words("!skydive "), words("x: ", bold=True)]},
                listing("bullet", [words("a ", bold=True)], [words(" b", bold=True)])]}],
             "x: \n\u2022 a \n\u2022  b"),
        ):
            before = len(sends)
            n = await dm(text, blocks=blocks)
            assert [row[0] for row in sends[before:]] == [exact], (text, sends[before:], replies(n))
        # Spaces beside a break or a mark never matter: before, inside and after the style, with and without a list.
        bold = {"bold": True}
        for pieces, exact, copies in (
            ([words("a "), words("x", **bold)], "a x", ("a *x*", "a* x*", "a * x*", "a  *x*")),
            ([words("a \n"), words("x", **bold)], "a \nx", ("a \n*x*", "a\n*x*", "a\n *x*", "a\n* x*")),
            ([words("a"), words(" \nx", **bold)], "a \nx", ("a \n*x*", "a* *\n*x*", "a* \nx*", "a\n*x*")),
            ([words("x: \ngo", **bold)], "x: \ngo",
             ("*x: *\n*go*", "*x:* \n*go*", "*x: \ngo*", "*x:*\n* go*", "*x:\ngo*")),
            ([words("x: \n\n go", **bold)], "x: \n\n go", ("*x: *\n\n* go*", "*x:* \n \n *go*", "*x:\n\ngo*")),
            ([words("x: \n", **bold), words("go")], "x: \ngo", ("*x: *\ngo", "*x:* \ngo", "*x: \n*go", "*x:*\n go")),
            ([words("x: \n", **bold)], "x: \n", ("*x: *\n", "*x:* \n", "*x: \n*", "*x:*\n")),
            ([words("x ", **bold), words("b")], "x b", ("*x* b", "*x *b", "*x * b")),
            ([words("x", **bold), words(" * b")], "x * b", ("*x* * b", "*x * * b")),
            ([words("x: \ngo ", bold=True, italic=True), words("b")], "x: \ngo b",
             ("*_x: _*\n*_go_* b", "_*x:*_ \n_*go *_b", "*_x: \ngo _*b")),
            ([words("a \n b")], "a \n b", ("a\nb", "a \nb", "a\n b")),
        ):
            for copy in copies:
                for listed in (False, True):
                    blocks = rich(words("!skydive "), *pieces)
                    if listed:
                        blocks[0]["elements"].append(listing("bullet", [words("i ", **bold)], "j"))
                    text = f"!skydive {copy}" + ("\n\u2022 *i *\n\u2022 j" if listed else "")
                    wanted = exact + ("\n" * (not exact.endswith("\n")) + "\u2022 i \n\u2022 j" if listed else "")
                    before = len(sends)
                    n = await dm(text, blocks=blocks)
                    assert [row[0] for row in sends[before:]] == [wanted], (text, sends[before:], replies(n))

        checking("words that can't be recovered are refused")
        # A phone may capitalise it, a break may follow it, and Slack may omit blocks.
        for text, sent in (("!Skydive go", "go"), ("!skydive\ngo\non", "go\non"),
                           ("!skydive see <https://x.test/a?b=1&amp;c=2>", "see https://x.test/a?b=1&c=2")):
            await dm(text)
            assert sends[-1][0] == sent, sends[-1]
        # History adds Slack's preview of a link to the message the owner typed.
        await dm("!skydive read <https://x.test/preview>",
                 blocks=rich(words("!skydive read "), {"type": "link", "url": "https://x.test/preview"}),
                 attachments=[{"id": 1, "from_url": "https://x.test/preview", "title": "X",
                               "original_url": "https://x.test/preview", "fallback": "X"}])
        assert sends[-1][0] == "read https://x.test/preview", sends[-1]

        # Slack may show only the start of a long address, in either copy of the message.
        page = "https://app.pages.test/p/0123456789abcdef0123456789abcdef"

        def labelled(label):
            return {"blocks": rich(words("!skydive open "), {"type": "link", "url": page, "text": label})}

        for label in ("app.pages.test/p/\u2026", "https://app.pages.test/p/0123\u2026", "app.pages.test/\u2026"):
            for text, fields in ((f"!skydive open <{page}|{label}>", {}),
                                 (f"!skydive open <{page}|{label}>", labelled(label)),
                                 (f"!skydive open <{page}>", labelled(label))):
                before = len(sends)
                await dm(text, **fields)
                assert [row[0] for row in sends[before:]] == ["open " + page], (label, fields, sends[before:])

        sent_before = len(sends)
        renamed = []
        for label in ("app.pages.example/p/\u2026", "pages.test/p/\u2026", "http://app.pages.test/p/\u2026",
                      "app.pages.te\u2026", "app.pages.test\u2026", "https://\u2026", "\u2026", "/p/\u2026",
                      "app.pages.test/q/\u2026", "app.pages.test/p/...", "app.pages.test/p/",
                      "app.pages.test/p/\u2026\u2026", "app.pages.test/p/\u2026cdef", "this page", "this page\u2026"):
            # Each copy is refused by itself: alone, and beside a plain copy with nothing wrong.
            renamed += [(f"!skydive open <{page}|{label}>", {}, "different from its address"),
                        (f"!skydive open <{page}>", labelled(label), "different from its address")]
        for text, fields, why in (
            *renamed,
            ("!skydive", {}, "nothing after"),
            # Only the marks may differ, and only where Slack's other copy has the formatting.
            ("!skydive *now*", {"blocks": rich(words("!skydive now"))}, "exactly what you typed"),
            ("!skydive *not*", {"blocks": rich(words("!skydive "), words("now", bold=True))}, "exactly what you typed"),
            ("!skydive _now_", {"blocks": rich(words("!skydive "), words("now", bold=True))}, "exactly what you typed"),
            ("!skydive *x go*", {"blocks": rich(words("!skydive "), words("x \ngo", bold=True))}, "exactly what you typed"),
            ("!skydive *x*\n*go*", {"blocks": rich(words("!skydive "), words("x\n\ngo", bold=True))},
             "exactly what you typed"),
            ("!skydive *go*\n*x*", {"blocks": rich(words("!skydive "), words("x \ngo", bold=True))},
             "exactly what you typed"),
            ("!skydive *ab c*", {"blocks": rich(words("!skydive "), words("a b c", bold=True))}, "exactly what you typed"),
            ("!skydive x y\n\u2022 a", {"blocks": parts("!skydive x\ny", listing("bullet", "a"))},
             "exactly what you typed"),
            ("!skydive x\n\u2022 a\n\u2022 c", {"blocks": parts("!skydive x\n", listing("bullet", "a", "b"))},
             "exactly what you typed"),
            ("!skydive x\n\u2022 a\n\u2022 b", {"blocks": parts("!skydive x\n", listing("bullet", "a"))},
             "exactly what you typed"),
            ("!skydive x\n1. a b", {"blocks": parts("!skydive x\n", listing("ordered", "ab"))}, "exactly what you typed"),
            ("!skydive x\n2. a", {"blocks": parts("!skydive x\n", listing("bullet", "a"))}, "exactly what you typed"),
            ("!skydive a\nb", {"blocks": parts(listing("bullet", "!skydive a", "b"))}, "inside a list"),
            ("!skydive *now*", {}, "formatting"),
            ("!skydive :tada:", {"blocks": rich(words("!skydive "), {"type": "emoji", "name": "tada"})}, "it has an emoji"),
            ("!skydive `a`", {"blocks": rich(words("!skydive "), words("a", code=True))}, "it has text in code style"),
            ("!skydive ~a~", {"blocks": rich(words("!skydive "), words("a", strike=True))}, "it has crossed-out text"),
            ("!skydive ```a```", {"blocks": rich(words("!skydive a"), kind="rich_text_preformatted")},
             "it has a code block"),
            ("!skydive x\n&gt; \u2022 a", {"blocks": parts("!skydive x\n", listing("bullet", "a", border=1))},
             "it has a quote"),
            ("!skydive x\n\u2022 <@U777>", {"blocks": parts(
                "!skydive x\n", listing("bullet", [{"type": "user", "user_id": "U777"}]))}, "mentions a person"),
            ("!skydive a", {"blocks": rich(words("!skydive b"))}, "exactly what you typed"),
            ("!skydive a", {"blocks": [{"type": "rich_text"}]}, "exactly what you typed"),
            ("!skydive a", {"blocks": rich(words("!skydive a"), kind="rich_text_quote")}, "it has a quote"),
            ("!skydive ask <@U777>", {"blocks": rich(words("!skydive ask "), {"type": "user", "user_id": "U777"})},
             "mentions a person"),
            ("!skydive <https://x.test|this page>", {}, "different from its address"),
            ("!skydive a", {"subtype": "file_share", "files": [image("FSKY", "never-skydive")]}, "came with a file"),
            ("!skydive a", {"attachments": [{"is_share": True, "text": "old"}]}, "quoted or forwarded"),
            ("!skydive a", {"attachments": [{"from_url": "https://x.test/preview"},
                                            {"is_msg_unfurl": True, "from_url": "https://t.slack.com/archives/D1/p1"}]},
             "quoted or forwarded"),
        ):
            n = await dm(text, **fields)
            (flags, body), = replies(n)
            assert flags == ("--notice",) and body.startswith("Not sent to Skydive: ") and why in body, body
            assert not watches(n), "nothing was sent, so there is nothing to watch"
        assert len(sends) == sent_before
        assert "/never-skydive" not in download_requests
        checking("only the owner's own new message is typed")
        for fields in ({"edited": {}}, {"bot_id": "B1"}, {"user": "U999"}, {"app_id": "A123"}):
            assert await dm("!skydive no", **fields) is None
        checking(None)
        # Quoting the command is talking about it, which stays an ordinary message.
        assert "skydive" not in pairing.message(message("&gt; !skydive a"))[0]
        for text in ("!skydiver", "`!skydive a`", "```!skydive a\nb```"):
            fields, refused = pairing.message(message(text))
            assert refused is None and "skydive" not in fields and fields["text"] == text, text

        checking("a message delivered twice is typed once")
        # The same message, delivered again by Slack or by history, sends nothing.
        again = message("!skydive twice", f"{time.time():.6f}")
        await dm(again["text"], ts=again["ts"])
        assert await dm(again["text"], ts=again["ts"]) is None
        assert [row[0] for row in sends].count("twice") == 1

        checking("an unclear result is reported as unclear")
        for given, body in ((("not-sent", "the Mac is locked", {"check": "locked"}), "Not sent to Skydive: the Mac is locked."),
                            (("unconfirmed", None, {"check": "unconfirmed"}), "I couldn't confirm it was sent"),
                            (OSError("lost"), "I couldn't confirm it was sent")):
            result[0] = given
            n = await dm(f"!skydive outcome {count}")
            (flags, posted), = replies(n)
            assert flags == ("--notice",) and posted.startswith(body), posted
            assert len(watches(n)) == (given[0] != "not-sent" if isinstance(given, tuple) else 1)
            assert outcome(n).get("detail") == (given[2] if isinstance(given, tuple) else None)
        checking(None)
        # Sent while idle: the app names no running job, so the reply is plain and the message has its own watch.
        result[0] = ("sent", None, {"method": "insert", "probes": {"as_found": "passed"}})
        n = await dm("!skydive start this")
        assert replies(n) == [((), "Sent to Skydive.")] and outcome(n)["detail"] == result[0][2]
        assert watches(n) == [("skydive", "watch", str(n), "--sent")]
        # Sent into a running job, which the record and the reply both say.
        result[0] = ("sent", None, {"method": "insert", "joined": True})
        n = await dm("!skydive yes, go on")
        assert replies(n) == [((), "Sent to Skydive while it was working.")] and outcome(n)["detail"]["joined"]
        assert watches(n) == [("skydive", "watch", str(n), "--sent")]
        # A new job without the button line says so, and why.
        result[0] = ("sent", None, {"method": "insert", "no_line": "you said not to click"})
        n = await dm("!skydive read it, but do not click")
        assert replies(n) == [((), "Sent to Skydive without the button line, because you said not to click.")]
        assert outcome(n)["text"] == "read it, but do not click" and len(watches(n)) == 1
        result[0] = ("sent", None, None)

        # A watch that starts on a later try is a started watch. One that never does is said.
        watch_failures = 2
        n = await dm("!skydive slow watch")
        assert len(watches(n)) == 3 and replies(n) == [((), "Sent to Skydive.")]
        watch_failures = 3
        n = await dm("!skydive no watch")
        (flags, posted), = replies(n)
        assert flags == () and posted.startswith("Sent to Skydive. I couldn't start watching"), posted

        checking("Continue is one press, with no words")
        # Continue is a press, once, with the same record and watch, and never words.
        result[0] = ("sent", None, {"press": 0})
        for text in ("!skydive-continue", " !Skydive-Continue \n"):
            n = await dm(text, blocks=rich(words(text)))
            assert sends[-1] == (None, "attempting", "read") and replies(n) == [((), "Skydive continued.")]
            assert watches(n) == [("skydive", "watch", str(n), "--sent")]
            assert outcome(n)["continue"] is True and "text" not in outcome(n) and outcome(n)["detail"] == {"press": 0}
            assert run(listener, "read", n).returncode and run(listener, "can-wake", n).returncode
        result[0] = ("sent", None, None)
        await dm("!skydive continue")
        assert sends[-1][0] == "continue", "the word is still typed"
        sent_before = len(sends)
        for text, fields, why in (
            ("!skydive-continue now", {}, "takes nothing after it"),
            ("!skydive-continue\n*yes*", {}, "takes nothing after it"),
            ("!skydive-continue.", {}, "takes nothing after it"),
            ("!skydive-continue", {"blocks": rich(words("!skydive-continue"), words("b", bold=True))}, "formatting"),
            ("!skydive-continue", {"subtype": "file_share", "files": [image("FSKC", "never-continue")]}, "came with a file"),
            ("!skydive-continue", {"attachments": [{"is_share": True, "text": "old"}]}, "quoted or forwarded"),
        ):
            n = await dm(text, **fields)
            (flags, body), = replies(n)
            assert flags == ("--notice",) and body.startswith("Continue was not pressed: ") and why in body, body
            assert not watches(n) and (str(n), "warning") in reactions()
        checking("only the owner's own new message presses Continue")
        for fields in ({"edited": {}}, {"bot_id": "B1"}, {"user": "U999"}, {"app_id": "A123"}):
            assert await dm("!skydive-continue", **fields) is None
        checking("nothing is pressed while switched off")
        for text in ("!skydive-continued", "!skydive-continue-now", "&gt; !skydive-continue", "`!skydive-continue`"):
            assert "skydive" not in pairing.message(message(text))[0], text
        (config / "skydive-typing").unlink()
        n = await dm("!skydive-continue")
        assert replies(n) == [(("--notice",), "Continue was not pressed: typing into Skydive is switched off.")]
        (config / "skydive-typing").touch()
        assert len(sends) == sent_before
        checking("an unclear press is reported and not repeated")
        for given, body in ((("not-sent", "Skydive doesn't say that it paused for usage", {"check": "not_paused"}),
                             "Continue was not pressed: Skydive doesn't say that it paused for usage."),
                            (("unconfirmed", None, None), "I couldn't confirm that Skydive continued."),
                            (OSError("lost"), "I couldn't confirm that Skydive continued.")):
            result[0] = given
            again = f"{time.time():.6f}"
            n = await dm("!skydive-continue", ts=again)
            (flags, posted), = replies(n)
            assert flags == ("--notice",) and posted.startswith(body), posted
            assert len(watches(n)) == (given is not None and body.startswith("I couldn't"))
            assert await dm("!skydive-continue", ts=again) is None
        assert len(sends) == sent_before + 3
        result[0] = ("sent", None, None)

        checking("no suggested reply or slash command can start one")
        # Words an agent proposed, or a slash command, cannot start a send or a press.
        offers = inbox.root / "suggested-replies"
        offers.mkdir(mode=0o700, exist_ok=True)
        posted, key = f"{time.time() - 1:.6f}", "a" * 32
        (offers / f"{key}.json").write_text(json.dumps({
            "generation": inbox.enabled()[0], "pairing": pairing.fields(), "ts": posted, "thread_ts": posted,
            "suggestions": [["!skydive approve", False], ["!skydive-continue", False]], "used": None}))
        click = {"container": {"type": "message", "message_ts": posted, "thread_ts": posted},
                 "actions": [{"type": "button", "value": f"{key}:0", "action_id": "fm_suggest_reply_0",
                              "action_ts": f"{time.time():.6f}"}]}
        for index in (0, 1):
            click["actions"][0].update(value=f"{key}:{index}", action_id=f"fm_suggest_reply_{index}")
            turn, note = bridge.button_message(click)
            assert turn is None and "own message" in note
        for name, text in (("slashSky", "Skydive approve"), ("slashContinue", "skydive-continue")):
            await socket.frames.put({"type": "slash_commands", "envelope_id": name, "accepts_response_payload": True,
                                     "payload": {"command": "/fm", "team_id": "T123", "user_id": "U123",
                                                 "text": text, "trigger_id": name}})
            ack, _ = await asyncio.wait_for(socket.acks.get(), 3)
            assert "own message" in ack["payload"]["text"] and not bridge.pending_slashes

        checking("a restart never sends again")
        # Stopped mid-send: the outcome is still saved, then reported once by the next process.
        started, release = Event(), Event()

        def slow(root, text, number, agreed=None):
            started.set()
            assert release.wait(10)
            return "sent", None, None, None

        with patch.object(typing, "send", slow):
            records = await send(socket, event("cut", message("!skydive cut")))
            cut = next(r["n"] for r in records if r["slack_event_id"] == "Evcut")
            await until(started.is_set)
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            release.set()
            await until(lambda: outcome(cut)["state"] == "done")
        # Killed mid-send: only "attempting" was saved. A message never begun is not begun late.
        killed = inbox.save(pairing.message(message("!skydive killed"), "Evkilled")[0], inbox.enabled(), None, queued=True)
        inbox.advance_typing(killed["n"], None, "attempting")
        pressed = inbox.save(pairing.message(message("!skydive-continue"), "Evpressed")[0], inbox.enabled(), None,
                             queued=True)
        inbox.advance_typing(pressed["n"], None, "attempting")
        waiting = inbox.save(pairing.message(message("!skydive waiting"), "Evwaiting")[0], inbox.enabled(), None,
                             queued=True)
        sent_before = len(sends)
        bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, call)
        socket = SimulatedSocket()
        task = asyncio.create_task(bridge.run_socket(socket))
        await until(lambda: all(outcome(n)["state"] == "replied" for n in (cut, killed["n"], pressed["n"])))
        assert "couldn't confirm that Skydive continued" in replies(pressed["n"])[0][1]
        assert replies(cut) == [((), "Sent to Skydive.")]
        assert len(watches(cut)) == len(watches(killed["n"])) == 1
        assert "couldn't confirm" in replies(killed["n"])[0][1] and len(replies(killed["n"])) == 1
        assert inbox.get(waiting["n"])["state"] == "refused" and "state" not in outcome(waiting["n"])
        assert len(sends) == sent_before
        assert await dm("!skydive killed", ts=killed["slack_ts"]) is None
        n = await dm("!skydive after")
        assert sends[-1][0] == "after"
    checking("no session is woken")
    assert len(wakes()) == first_wake, "a !skydive message never wakes a session"
    checking(None)
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)
    (config / "skydive-typing").unlink()

async def skydive_box():
    """Other text in Skydive's box: shown once, kept nowhere, and replaced only on the owner's own answer."""
    global readiness
    typing = api["skydive"]
    readiness = ("held", True)
    effects.clear()
    slack.history = []
    (config / "skydive-typing").touch()
    sends, results, lose = [], [], []
    secret = "zebra <!channel> *now* draft"

    def send_words(root, text, number, agreed=None):
        # The number names the window, so a replacement must use that of the message it sends.
        assert agreed is None or inbox.get(number)["skydive"]["text"] == text
        sends.append((text, agreed))
        return results.pop(0)

    def draft(found=secret, check="draft", **detail):
        return "not-sent", typing.REASONS[check], {"check": check, **detail}, found

    async def dispatch(script, *args, body=None):
        if script != "fm-slack.sh" or args[0] not in ("post", "react", "skydive-box"):
            return await call(script, *args, body=body)
        assert "zebra" not in " ".join(args)
        if args[0] == "skydive-box" and lose:
            raise lose.pop()
        done = await asyncio.to_thread(subprocess.run, [sys.executable, "-sE", str(poster), *args], input=body or "",
                                       capture_output=True, text=True, env=loopback, timeout=20)
        assert "zebra" not in done.stdout + done.stderr
        return done.stdout.encode() if done.returncode == 0 else None

    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, dispatch)
    socket = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(socket))
    await asyncio.wait_for(socket.received.wait(), 3)
    count, first_wake = 0, len(wakes())

    def posted(thread, start=0):
        return [payload for payload, _ in api_posts[start:] if payload.get("thread_ts") == thread]

    async def admit(envelope):
        """The saved turn, once the listener is done with it."""
        before = {record["n"] for record in inbox.records()}
        await send(socket, envelope)
        new = [record["n"] for record in inbox.records() if record["n"] not in before]
        if not new:
            return None
        await until(lambda: (inbox.get(new[0]).get("skydive") or {}).get("state") == "replied")
        return inbox.get(new[0])

    async def dm(text, **fields):
        nonlocal count
        count += 1
        return await admit(event(f"box{count}", message(text, **fields)))

    async def ask(text="!skydive send mine", **fields):
        results.append(draft(**fields))
        record = await dm(text)
        question = posted(record["thread_ts"])[-1]
        return record, question

    async def click(question, index, **fields):
        nonlocal count
        count += 1
        ts = next(ts for payload, ts in api_posts if payload is question)
        button = question["blocks"][-1]["elements"][index]
        start = len(api_posts)
        turn = await admit({"type": "interactive", "envelope_id": f"boxClick{count}", "payload": {
            "type": "block_actions", "api_app_id": pairing.app, "team": {"id": pairing.workspace},
            "user": {"id": pairing.owner}, "channel": {"id": pairing.dm},
            "container": {"type": "message", "message_ts": ts, "channel_id": pairing.dm},
            "message": {"ts": ts, "thread_ts": question["thread_ts"], "blocks": question["blocks"]},
            "actions": [{**button, "action_ts": f"{time.time():.6f}"}], **fields}})
        if turn:
            # The turn is closed before its result is posted.
            await until(lambda: posted(question["thread_ts"], start))
            target = inbox.get(turn["skydive"]["for"])
            await until(lambda: inbox.get(target["n"])["skydive"]["state"] == "replied")
        return turn, [payload["text"] for payload in posted(question["thread_ts"], start)]

    def kept():
        return [path for path in state.rglob("*") if path.is_file() and b"zebra" in path.read_bytes()]

    with patch.object(typing, "send", send_words):
        checking("text in the box is shown once and not saved")
        # The text is shown once as plain text, with the working state, and only its fingerprint is saved.
        for working, said in ((True, "Skydive may be working."), (False, "Skydive has stopped."),
                              ("unknown", "I couldn't tell whether Skydive is working.")):
            record, question = await ask(working=working)
            assert question["text"].endswith(said) and "zebra" not in question["text"], question
            assert question["blocks"][1]["text"] == {"type": "plain_text", "text": secret, "emoji": False}
            assert len(posted(record["thread_ts"])) == 1, "one reply, not two"
            assert record["skydive"]["box"]["length"] == len(secret) and not kept(), kept()
        assert "didn't match yours" in (await ask(check="mismatch", working=False))[1]["text"]

        checking("one yes sends the saved words once")
        # The owner's click sends the saved words, once, with the fingerprint of what was shown.
        record, question = await ask("!skydive  exact words ")
        results.append(("sent", None, {"replaced": True}, None))
        turn, said = await click(question, 0)
        assert sends[-1][0] == " exact words " and sends[-1][1]["hash"] == record["skydive"]["box"]["hash"]
        assert said == ["Sent to Skydive."] and turn["source"] == "button", said
        assert ("skydive", "watch", str(record["n"]), "--sent") in [args for _, args, _ in effects]
        before = len(sends)
        for index in (0, 1):
            assert (await click(question, index))[1] == [typing.USED]
        assert len(sends) == before

        checking("without a yes for that exact text nothing is replaced")
        # "Leave it" changes nothing.
        record, question = await ask()
        before = len(sends)
        assert (await click(question, 1))[1] == [typing.LEFT]
        assert (await click(question, 0))[1] == [typing.USED] and len(sends) == before
        # No reader hands a choice to an agent.
        choices = [record["n"] for record in inbox.records() if "choice" in (record.get("skydive") or {})]
        assert choices and all(run(listener, verb, n).returncode for n in choices for verb in ("read", "show", "can-wake"))
        # The same words typed in the thread are an ordinary message, and the question stays open.
        record, question = await ask()
        before = len(sends)
        for number, label in enumerate(typing.CHOICES.values()):
            await send(socket, event(f"boxTyped{number}", message(label, thread_ts=record["thread_ts"])))
            reply = max(inbox.records(), key=lambda saved: saved["n"])
            assert reply["text"] == label and "skydive" not in reply, reply
            await until(lambda: len(wakes()) == first_wake + 1)
            first_wake += 1
        assert "answer" not in inbox.get(record["n"])["skydive"]["box"] and len(sends) == before
        assert (await click(question, 1))[1] == [typing.LEFT]

        # Changed text is not cleared: the owner is asked again, and only the new question counts.
        record, question = await ask()
        results.append(draft("zebra two", working=False))
        _, said = await click(question, 0)
        assert len(said) == 1 and "changed, so I didn't clear it" in said[0], said
        second = posted(record["thread_ts"])[-1]
        assert second["blocks"][1]["text"]["text"] == "zebra two" and not kept()
        before = len(sends)
        assert (await click(question, 0))[1] == [typing.GONE] and len(sends) == before
        results.append(("not-sent", "the Mac is locked", {"check": "locked", "replaced": True}, None))
        assert (await click(second, 0))[1] == [
            "Not sent to Skydive: the Mac is locked. The text you agreed to replace was cleared."]

        checking(None)
        # A newer !skydive message that was not sent leaves the offer open. Continue is not one.
        record, question = await ask()
        results.append(("not-sent", "the Mac is locked", {"check": "locked"}, None))
        await dm("!skydive newer")
        await ask("!skydive newer still")
        results.append(("sent", None, None, None))
        await dm("!skydive-continue")
        results.append(("sent", None, None, None))
        assert (await click(question, 0))[1] == ["Sent to Skydive."]
        # One that was sent, or may have been, closes only "Replace".
        for outcome in ("sent", "unconfirmed"):
            record, question = await ask()
            results.append((outcome, None, None, None))
            await dm("!skydive newer")
            before = len(sends)
            assert (await click(question, 0))[1] == [typing.NEWER] and len(sends) == before
            assert (await click(question, 1))[1] == [typing.LEFT]

        checking("only the owner's click counts")
        # Switched off, another person, and a made-up value all replace nothing.
        record, question = await ask()
        (config / "skydive-typing").unlink()
        assert (await click(question, 0))[1] == ["Not sent to Skydive: typing into Skydive is switched off."]
        (config / "skydive-typing").touch()
        before = len(sends)
        assert (await click(question, 0, user={"id": "U999"}))[0] is None
        forged = deepcopy(question)
        forged["blocks"][-1]["elements"][0]["value"] = f"{record['n']}:{'0' * 32}"
        api_posts.append((forged, f"{time.time():.6f}"))
        assert (await click(forged, 0))[1] == [typing.GONE]
        assert len(sends) == before

        checking(None)
        # Slack did not take the question: the owner hears that, the text is not queued, and no choice is left open.
        for failure in (asyncio.TimeoutError(), OSError("lost")):
            lose.append(failure)
            results.append(draft())
            record = await dm("!skydive unseen")
            reply, = posted(record["thread_ts"])
            assert "already has text in it" in reply["text"] and "couldn't show you" in reply["text"], reply
            assert record["skydive"]["box"]["answer"] == "unasked" and not kept()
            box = record["skydive"]["box"]
            assert inbox.answer_box(record["n"], box["token"], "leave", inbox.enabled()) == typing.GONE

        checking("a restart never replaces again")
        # Stopped while replacing: reported as unconfirmed by the next process, and never tried again.
        record, question = await ask()
        box = record["skydive"]["box"]
        assert inbox.answer_box(record["n"], box["token"], "replace", inbox.enabled()) is None
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
        before = len(sends)
        bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, dispatch)
        socket = SimulatedSocket()
        task = asyncio.create_task(bridge.run_socket(socket))
        await until(lambda: "couldn't confirm" in posted(record["thread_ts"])[-1]["text"])
        await until(lambda: inbox.get(record["n"])["skydive"]["state"] == "replied")
        assert (await click(question, 0))[1] == [typing.USED] and len(sends) == before
    checking(None)
    assert len(wakes()) == first_wake, "neither choice reaches the session"
    assert not results and not kept()
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)
    (config / "skydive-typing").unlink()

async def skydive_stop():
    """The owner's click on Continue under the news of a stop: one ordinary send of one word."""
    global readiness
    typing = api["skydive"]
    readiness = ("held", True)
    effects.clear()
    slack.history = []
    (config / "skydive-typing").touch()
    sends, states, readings = [], [], []
    result = [("sent", None, None, None)]
    at_rest = [b"Stopped\n"]

    def send_words(root, text, number, agreed=None):
        request = inbox.get(number)["skydive"]
        assert (agreed is None) == ("box" not in request) and request["state"] == "attempting"
        sends.append((text, str(number)))
        return result[0]

    async def dispatch(script, *args, body=None):
        if args[:2] == ("skydive", "status"):
            readings.append(1)
            return states.pop(0) if states else at_rest[0]
        if script != "fm-slack.sh" or args[0] not in ("post", "react", "skydive-box"):
            return await call(script, *args, body=body)
        done = await asyncio.to_thread(subprocess.run, [sys.executable, "-sE", str(poster), *args], input=body or "",
                                       capture_output=True, text=True, env=loopback, timeout=20)
        return done.stdout.encode() if done.returncode == 0 else None

    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, dispatch)
    socket = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(socket))
    await asyncio.wait_for(socket.received.wait(), 3)
    count, first_wake = 0, len(wakes())
    notes = []

    async def dm(text, **fields):
        nonlocal count
        count += 1
        records = await send(socket, event(f"stop{count}", message(text, **fields)))
        number = next(r["n"] for r in records if r["slack_event_id"] == f"Evstop{count}")
        await until(lambda: inbox.get(number)["skydive"].get("state") == "replied")
        return inbox.get(number)

    def stopped(record, key):
        """What the watch saves about a stop, and the message with its button."""
        with typing.last_stop(inbox.root) as stop:
            stop.clear()
            stop.update(token=key * 32, generation=inbox.enabled()[0], dm=record["n"], thread_ts=record["thread_ts"],
                        stop=int(time.time()) + 1)
        start = len(api_posts)
        done = subprocess.run([sys.executable, "-sE", str(poster), "skydive-stop", str(record["n"])],
                              input=typing.OPENING, capture_output=True, text=True, env=loopback, timeout=20)
        assert done.returncode == 0, done.stderr
        (payload, ts), = api_posts[start:]
        assert payload["thread_ts"] == record["thread_ts"] and payload["text"] == typing.OPENING, payload
        return payload, ts

    async def click(button, *, posted=None, sent=None, **fields):
        """(the saved turn or None, what the owner was told in the thread or privately)"""
        nonlocal count
        count += 1
        payload, ts = button
        ts = posted or ts
        before, start, noted = {r["n"] for r in inbox.records()}, len(api_posts), len(notes)
        await send(socket, {"type": "interactive", "envelope_id": f"stopClick{count}", "payload": {
            "type": "block_actions", "api_app_id": pairing.app, "team": {"id": pairing.workspace},
            "user": {"id": pairing.owner}, "channel": {"id": pairing.dm},
            "container": {"type": "message", "message_ts": ts, "channel_id": pairing.dm},
            "message": {"ts": ts, "thread_ts": payload["thread_ts"], "blocks": payload["blocks"]},
            "actions": [{**payload["blocks"][-1]["elements"][0], "action_ts": sent or f"{time.time():.6f}"}], **fields}})
        new = [r["n"] for r in inbox.records() if r["n"] not in before]
        if not new:
            return None, notes[noted:]
        await until(lambda: inbox.get(new[0])["skydive"].get("state") == "replied")
        await until(lambda: any(p.get("thread_ts") == payload["thread_ts"] for p, _ in api_posts[start:]))
        return inbox.get(new[0]), [p["text"] for p, _ in api_posts[start:] if p.get("thread_ts") == payload["thread_ts"]]

    with patch.object(typing, "send", send_words), patch.object(bridge, "note", notes.append):
        checking("one click on Continue sends that word once")
        job = await dm("!skydive a job")
        button = stopped(job, "a")
        # Surely not sent, so the same button works again.
        for reason in ("the Mac is locked", "another send is still running"):
            result[0] = ("not-sent", reason, None, None)
            assert (await click(button))[1] == [f"Not sent to Skydive: {reason}."]
        del sends[1:]
        result[0] = ("sent", None, None, None)
        # However old it is, and with one unclear reading, which the send itself then decides about.
        states.append(b"Can't tell\n")
        readings.clear()
        turn, said = await click(button, posted=f"{time.time() - 3 * 60 * 60:.6f}")
        assert len(readings) == 1 and sends[1:] == [("continue", str(turn["n"]))] and said == ["Sent to Skydive."], (sends, said)
        assert turn["thread_ts"] == job["thread_ts"] and turn["user"] == pairing.owner, turn
        # From here it is a !skydive message like any other, with a watch of its own.
        assert ("skydive", "watch", str(turn["n"]), "--sent") in [args for _, args, _ in effects]
        assert (await click(button))[1] == [typing.CONTINUE_USED] and len(sends) == 2
        # One that may have been sent uses it up too. A reading that fails does not stop it.
        button = stopped(turn, "2")
        states.append(None)
        result[0] = ("unconfirmed", None, None, None)
        unsure, _ = await click(button)
        assert unsure["skydive"]["outcome"] == "unconfirmed" and len(sends) == 3
        assert (await click(button))[1] == [typing.CONTINUE_USED] and len(sends) == 3
        # Two presses that both found other text in the box still send once in all.
        button = stopped(unsure, "3")
        result[0] = ("not-sent", typing.REASONS["draft"], {"check": "draft"}, "other text")
        boxes = []
        for _ in range(2):
            await click(button)
            boxes.append(api_posts[-1])
        result[0] = ("sent", None, None, None)
        before = len(sends)
        assert (await click(boxes[0]))[1] == ["Sent to Skydive."] and len(sends) == before + 1
        assert (await click(boxes[1]))[1] == [typing.NEWER]
        assert (await click(button))[1] == [typing.NEWER] and len(sends) == before + 1

        checking("only the owner's own click on Continue counts, and no session sees it")
        button = stopped(turn, "b")
        before = len(sends)
        for fields in ({"user": {"id": "U999"}}, {"api_app_id": "A999"}):
            assert await click(button, **fields) == (None, [])
        forged = deepcopy(button[0]), button[1]
        forged[0]["blocks"][-1]["elements"][0]["value"] = "c" * 32
        assert await click(forged) == (None, [typing.CONTINUE_GONE])
        for verb in ("read", "show", "can-wake"):
            assert run(listener, verb, turn["n"]).returncode
        assert f"Slack DM {turn['n']} " not in run(listener, "unanswered").stdout
        assert len(sends) == before and len(wakes()) == first_wake

        checking("nothing is sent by Continue while switched off")
        (config / "skydive-typing").unlink()
        assert (await click(button))[1] == ["Not sent to Skydive: typing into Skydive is switched off."]
        (config / "skydive-typing").touch()
        assert len(sends) == before

        checking("a late click on Continue sends nothing")
        # After a newer stop.
        older, button = button, stopped(turn, "4")
        assert await click(older) == (None, [typing.CONTINUE_GONE])
        # Working again: that stop is over for good.
        at_rest[0] = b"Working\n"
        assert (await click(button))[1] == [typing.CONTINUE_WORKING]
        at_rest[0] = b"Stopped\n"
        assert await click(button) == (None, [typing.CONTINUE_GONE]) and len(sends) == before
        # After a newer message that was sent, or may have been, or a press of Skydive's own Continue.
        for key, text, outcome in (("d", "!skydive newer", "sent"), ("e", "!skydive newer", "unconfirmed"),
                                   ("f", "!skydive-continue", "sent")):
            result[0] = ("sent", None, None, None)
            button = stopped(await dm("!skydive a job"), key)
            with typing.last_stop(inbox.root) as stop:
                stop["stop"] -= 2
            result[0] = (outcome, None, None, None)
            await dm(text)
            before = len(sends)
            assert (await click(button))[1] == [typing.NEWER] and len(sends) == before
        # A list typed while Continue is showing goes out whole. One that is refused leaves Continue as it was.
        result[0] = ("sent", None, None, None)
        button = stopped(await dm("!skydive a job"), "5")
        before = len(sends)
        refused = await dm("!skydive Go on:\n1. <@U777>", blocks=parts(
            "!skydive Go on:\n", listing("ordered", [{"type": "user", "user_id": "U777"}])))
        assert "mentions a person" in refused["skydive"]["reason"] and len(sends) == before
        turn, said = await click(button)
        assert said == ["Sent to Skydive."] and sends[before:] == [("continue", str(turn["n"]))], (said, sends[before:])
        button = stopped(turn, "6")
        with typing.last_stop(inbox.root) as stop:
            stop["stop"] -= 2
        listed = await dm("!skydive Go on:\n1. Save\n    \u25e6 as PDF\n2. *Stop*", blocks=parts(
            "!skydive Go on:\n", listing("ordered", "Save"), listing("bullet", "as PDF", indent=1),
            listing("ordered", [words("Stop", bold=True)], offset=1)))
        assert sends[before + 1:] == [("Go on:\n1. Save\n    \u25e6 as PDF\n2. Stop", str(listed["n"]))], sends[before:]
        assert (await click(button))[1] == [typing.NEWER] and len(sends) == before + 2

        checking("a restart never repeats Continue")
        result[0] = ("sent", None, None, None)
        job = await dm("!skydive another job")
        button = stopped(job, "1")
        cut = inbox.save({**pairing.owner_record(f"{time.time():.6f}", None, "!skydive continue"),
                          "thread_ts": job["thread_ts"], "source": "button", "reaction_ts": button[1],
                          "skydive": {"text": "continue", "stop": "1" * 32}}, inbox.enabled(), None, queued=True)
        assert inbox.press_continue(cut["n"], inbox.enabled()) is None
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
        before = len(sends)
        bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, dispatch)
        socket = SimulatedSocket()
        task = asyncio.create_task(bridge.run_socket(socket))
        await until(lambda: inbox.get(cut["n"])["skydive"]["state"] == "replied")
        assert inbox.get(cut["n"])["skydive"]["outcome"] == "unconfirmed"
        assert (await click(button))[1] == [typing.CONTINUE_USED] and len(sends) == before
    checking(None)
    assert len(wakes()) == first_wake
    task.cancel()
    await asyncio.gather(task, return_exceptions=True)
    (config / "skydive-typing").unlink()

try:
    asyncio.run(skydive_typing())
    asyncio.run(lane_c_closes_the_turn())
    asyncio.run(slash_commands())
    asyncio.run(slash_receipt_loss())
    asyncio.run(skydive_box())
    asyncio.run(skydive_stop())
except AssertionError:
    if current:
        print(f"not ok - listener: {current}", flush=True)
    raise
finally:
    api_server.shutdown()
    api_server.server_close()
    api_worker.join()

print("Slack listener fixture passed")
PY
