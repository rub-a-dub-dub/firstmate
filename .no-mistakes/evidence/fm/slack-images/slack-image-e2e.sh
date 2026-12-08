#!/usr/bin/env bash
# End-to-end evidence harness for "the bot should pass images on to firstmate".
# Drives the real listener over a simulated Socket Mode connection with a real
# PNG served from files.slack.com, then runs the real collection command the
# Firstmate session runs for a Slack wake (what fm-slack.sh read execs).
# Usage: slack-image-e2e.sh <repo-root> <listener-path> <arm-label> <out-dir>
set -eu
root=$1 listener=$2 label=$3 out=$4
work=$(mktemp -d "${TMPDIR:-/tmp}/fm-slack-image-evidence.XXXXXX")
trap 'rm -rf "$work"' EXIT
export FM_HOME="$work"
export FM_STATE_OVERRIDE="$work/state" FM_CONFIG_OVERRIDE="$work/config"
export FM_PROCEVENT_CLAIM_ROOT="$work/claims"
export FM_WAKE_QUEUE="$work/state/.wake-queue" FM_WAKE_QUEUE_LOCK="$work/state/.wake-queue.lock"
python3 -I - "$root" "$work" "$listener" "$label" "$out" <<'PY'
import asyncio
from email.message import Message
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import time
from unittest.mock import patch
from urllib.request import build_opener, HTTPSHandler, ProxyHandler
from urllib.response import addinfourl

root, home, listener, label, out = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4], Path(sys.argv[5])
adapter = root / "bin/fm-procevent-slack.sh"
api = runpy.run_path(str(listener))
config, state = home / "config", home / "state"
config.mkdir(); state.mkdir()

# The owner's screenshot: a real PNG the session must end up able to open.
sent_bytes = (root / "assets/banner.png").read_bytes()
sent_digest = hashlib.sha256(sent_bytes).hexdigest()

inbox = api["Inbox"](home, config, state)
pairing = api["Pairing"]("T123", "A123", "U123", "D123")
inbox.pair_path.write_text("SLACK_WORKSPACE_ID=T123\nSLACK_APP_ID=A123\n"
                           "SLACK_OWNER_USER_ID=U123\nSLACK_DM_CHANNEL_ID=D123\n")
inbox.prepare()
inbox.generation.write_text("1\n")
inbox.marker.touch()
enabled_at = time.time() - 300
os.utime(inbox.marker, (enabled_at, enabled_at))

served = []


class FileTransport(HTTPSHandler):
    """Stand in for files.slack.com; assert the real request shape."""

    def https_open(self, request):
        assert request.get_method() == "GET", request.get_method()
        assert request.host == "files.slack.com", request.full_url
        assert request.get_header("Authorization") == "Bearer xoxb-fixture"
        served.append((request.selector, len(sent_bytes)))
        headers = Message()
        headers["Content-Type"] = "image/png"
        headers["Content-Length"] = str(len(sent_bytes))
        response = addinfourl(BytesIO(sent_bytes), headers, request.full_url, 200)
        response.msg = "OK"
        return response


class SimulatedSlack(api["Slack"]):
    def __init__(self):
        super().__init__("xapp-fixture", "xoxb-fixture")

    def request(self, method, arguments, *, app=False):
        return {"messages": []}


class SimulatedSocket:
    def __init__(self):
        self.frames = asyncio.Queue()
        self.acks = asyncio.Queue()
        self.frames.put_nowait({"type": "hello", "connection_info": {"app_id": "A123"}})

    async def recv(self):
        return json.dumps(await self.frames.get())

    async def send(self, frame):
        await self.acks.put(json.loads(frame))


effects = []


async def call(script, *args, body=None):
    effects.append((script, args, body))
    if script == "fm-inbox.sh":
        return json.dumps({"schema": "fm-primary-ready.v1", "lock": {"state": "held"},
                           "can_receive": True}).encode()
    if script == "fm-procevent-slack.sh":
        # The repo's real adapter, so both arms route the wake the same way.
        worker = await asyncio.create_subprocess_exec(str(adapter), *args,
                                                      stdout=asyncio.subprocess.PIPE)
        output, _ = await worker.communicate()
        return output if worker.returncode == 0 else None
    return b""


def wake_lines():
    wake = state / ".wake-queue"
    return wake.read_text().splitlines() if wake.exists() else []


async def until(assertion, note):
    deadline = time.monotonic() + 20
    while not assertion():
        assert time.monotonic() < deadline, f"timed out waiting: {note}"
        await asyncio.sleep(.02)


dm_text = "the banner is clipped on the right edge — see the screenshot"
dm_file = {"id": "FSCREENSHOT", "name": "Screenshot 2026-12-08 at 10.14.22.png",
           "mimetype": "image/png", "size": len(sent_bytes),
           "url_private_download": "https://files.slack.com/files-pri/T123-FSCREENSHOT/download/screenshot.png"}
envelope = {
    "type": "events_api", "envelope_id": "dm-with-screenshot",
    "payload": {"type": "event_callback", "event_id": "EvScreenshot", "team_id": "T123",
                "api_app_id": "A123",
                "event": {"type": "message", "subtype": "file_share", "user": "U123",
                          "channel": "D123", "channel_type": "im", "text": dm_text,
                          "ts": f"{time.time():.6f}", "files": [dm_file]}},
}

report = []


def say(line=""):
    report.append(line)
    print(line, flush=True)


async def scenario():
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), SimulatedSlack(), call)
    # The DM is typed after this process starts watching, like a live message.
    envelope["payload"]["event"]["ts"] = f"{time.time():.6f}"
    socket = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(socket))
    await socket.frames.put(envelope)
    ack = await asyncio.wait_for(socket.acks.get(), 10)
    assert ack == {"envelope_id": "dm-with-screenshot"}, ack
    await until(lambda: wake_lines(), "the Slack wake to reach the wake queue")
    number = next(record["n"] for record in inbox.records())
    if "download_image" in api["Slack"].__dict__:
        await until(lambda: "[Slack image:" in json.dumps(inbox.get(number).get("attachment_notices") or []),
                    "the image transfer to finish")
    collected = subprocess.run(["python3", "-B", str(listener), "read", str(number)],
                               capture_output=True, text=True, check=True)
    task.cancel()

    say(f"== arm: {label}")
    say(f"== listener: {listener}")
    say()
    say("--- 1. What the owner sends in the Slack DM -------------------------")
    say(f"text   : {dm_text}")
    say(f"file   : {dm_file['name']}  ({dm_file['mimetype']}, {len(sent_bytes):,} bytes)")
    say(f"sha256 : {sent_digest}")
    say()
    say("--- 2. Listener admission over Socket Mode --------------------------")
    say(f"ack sent to Slack        : {json.dumps(ack)}")
    say(f"files.slack.com requests : {served or 'none'}")
    say(f"wake queue line          : {wake_lines()[-1]}")
    say()
    say("--- 3. The session collects the turn --------------------------------")
    say(f"$ python3 -B bin/fm-slack-listen.py read {number}    # what fm-slack.sh read execs")
    say(collected.stdout.strip())
    say()
    say("    the turn text the Firstmate session receives:")
    for line in json.loads(collected.stdout)["text"].splitlines():
        say(f"    | {line}")
    say()
    say("--- 4. The delivered image on disk ----------------------------------")
    images = getattr(inbox, "images", state / "slack/images")
    delivered = sorted(images.iterdir()) if images.exists() else []
    if not delivered:
        say("state/slack/images/ : absent - no image was delivered to the session")
    for path in delivered:
        data = path.read_bytes()
        say(f"path            : {path}")
        say(f"absolute path   : {path.is_absolute()}")
        say(f"file mode       : {path.stat().st_mode & 0o777:04o}   (directory {path.parent.stat().st_mode & 0o777:04o})")
        say(f"bytes           : {len(data):,}")
        say(f"sha256          : {hashlib.sha256(data).hexdigest()}")
        say(f"identical to the image the owner sent : {data == sent_bytes}")
        say(f"path appears in the collected turn    : {str(path) in json.loads(collected.stdout)['text']}")
        out.mkdir(parents=True, exist_ok=True)
        (out / f"delivered-{label}-{path.name}").write_bytes(data)
    say()
    out.mkdir(parents=True, exist_ok=True)
    (out / f"transcript-{label}.txt").write_text("\n".join(report) + "\n")


if "download_image" in api["Slack"].__dict__:
    def file_opener(*handlers):
        return build_opener(ProxyHandler({}), FileTransport(), *handlers)

    with patch.dict(api["Slack"].download_image.__globals__, build_opener=file_opener):
        asyncio.run(scenario())
else:
    asyncio.run(scenario())
PY
