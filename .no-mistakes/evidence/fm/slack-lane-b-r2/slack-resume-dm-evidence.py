"""Render the owner's Slack DM as they would see it across a Mac sleep.

Drives the real bin/fm-slack-listen.py Bridge over a simulated Socket Mode
connection and the real `read N` collection command, then prints the DM the
owner would be looking at: their messages, the bot's status reactions, the
bot's replies, and what the Firstmate session actually received.
"""

import asyncio
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import time

root, home = map(Path, sys.argv[1:3])
listener = root / "bin/fm-slack-listen.py"
api = runpy.run_path(str(listener))
config, state = home / "config", home / "state"
config.mkdir(parents=True)
state.mkdir(parents=True)
inbox = api["Inbox"](home, config, state)
pairing = api["Pairing"]("T123", "A123", "U123", "D123")
inbox.prepare()
inbox.generation.write_text("1\n")
inbox.marker.touch()
enabled_at = time.time() - 300
os.utime(inbox.marker, (enabled_at, enabled_at))

transcript = []


def say(line):
    transcript.append(line)


class SimulatedSlack(api["Slack"]):
    def __init__(self):
        self.history = []
        self.replies = {}

    def request(self, method, arguments, *, app=False):
        if method == "conversations.history":
            return {"messages": self.history}
        return {"messages": self.replies.get(arguments["ts"], [])}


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
        await self.acks.put(json.loads(frame))


def message(text, ts=None, **fields):
    return {"type": "message", "user": pairing.owner, "channel": pairing.dm,
            "channel_type": "im", "text": text, "ts": ts or f"{time.time():.6f}", **fields}


def event(name, payload):
    return {"type": "events_api", "envelope_id": name,
            "payload": {"type": "event_callback", "event_id": "Ev" + name,
                        "team_id": pairing.workspace, "api_app_id": pairing.app,
                        "event": payload}}


async def send(socket, envelope):
    await socket.frames.put(envelope)
    await asyncio.wait_for(socket.acks.get(), 3)


async def until(assertion):
    deadline = time.monotonic() + 4
    while not assertion():
        assert time.monotonic() < deadline, "simulated Slack operation timed out"
        await asyncio.sleep(.015)


EMOJI = {"eyes": "\N{EYES}", "white_check_mark": "\N{WHITE HEAVY CHECK MARK}",
         "warning": "\N{WARNING SIGN}"}
effects = []
readiness = ("held", True)


async def call(script, *args, body=None):
    effects.append((script, args, body))
    if script == "fm-inbox.sh":
        lock, can_receive = readiness
        return json.dumps({"schema": "fm-primary-ready.v1", "lock": {"state": lock},
                           "can_receive": can_receive}).encode()
    if script == "fm-procevent-slack.sh":
        return await api["command"](script, *args)
    if args[:1] == ("react",):
        number, name = args[1], args[2]
        say(f"      {EMOJI.get(name, name)}  bot reaction {name!r} on "
            f"“{label(number)}”")
    if args[:2] == ("post", "reply"):
        for line in (body or "").splitlines() or [""]:
            say(f"  Firstmate APP   {line}")
    return b""


def label(number):
    row = next((row for row in inbox.records() if str(row["n"]) == str(number)), None)
    return (row or {}).get("text") or f"message {number}"


def posts():
    return [body for _, args, body in effects if args[:2] == ("post", "reply")]


def reactions():
    return [(str(args[1]), args[2]) for _, args, _ in effects if args[:1] == ("react",)]


def wakes():
    wake = state / ".wake-queue"
    return [line.split("\t")[2:] for line in wake.read_text().splitlines()] if wake.exists() else []


def record_for(ts):
    return next(row for row in inbox.records() if row["slack_ts"] == ts)


def owner(text):
    say(f"  Owner           {text}")


async def main():
    global readiness
    slack = SimulatedSlack()
    offset = 0
    bridge = api["Bridge"](inbox, pairing, inbox.enabled(), slack, call,
                           clock=lambda: api["now"]() + offset)
    first = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(first))
    await asyncio.wait_for(first.received.wait(), 3)
    await until(lambda: bridge.recovered)

    say("=" * 78)
    say("CASE 1  the owner DMs while the Mac is awake and the session is busy")
    say("=" * 78)
    say("")
    readiness = ("held", True)
    awake = message("ship the release")
    owner("ship the release")
    await send(first, event("preSleep", awake))
    held = record_for(awake["ts"])
    await until(lambda: inbox.marked(held["n"], "waked"))
    await asyncio.sleep(.1)
    say(f"      -> session waked, turn sits in its queue until the next pause "
        f"({len(wakes())} doorbell)")
    say("")

    say("--- the Mac sleeps for 30 minutes with that turn still queued ---")
    say("")
    offset = 3 * api["POLL"] + 24
    await first.frames.put(event("preSleep", awake))
    try:
        await asyncio.wait_for(task, 3)
    except api["Disconnected"]:
        pass
    say("      socket dropped; on resume the listener fences everything older "
        "than the interruption")
    say("")

    # The owner also DMed from their phone while the Mac was asleep; Slack
    # redelivers that frame once the listener is back.
    asleep = message("deploy it while I am out", f"{float(api['now']()) + 10:.6f}")
    slack.history = [asleep]
    bridge.checkpoint = api["now"]() - 10
    second = SimulatedSocket()
    task = asyncio.create_task(bridge.run_socket(second))
    await asyncio.wait_for(second.received.wait(), 3)
    say("--- the Mac wakes, the listener reconnects ---")
    say("")
    owner("deploy it while I am out      (sent from the phone during the sleep)")
    await send(second, event("asleep", asleep))
    missed = record_for(asleep["ts"])
    await bridge.report_missed()
    await asyncio.sleep(.1)

    standing = record_for(awake["ts"])
    say("")
    say("=" * 78)
    say("CASE 2  what the session receives when it next pauses")
    say("=" * 78)
    say("")
    collected = subprocess.run([str(listener), "read", str(standing["n"])],
                               capture_output=True, text=True)
    standing = record_for(awake["ts"])
    say(f"  $ fm-slack-listen.py read {standing['n']}     (the pre-sleep, already-waked turn)")
    say(f"  exit {collected.returncode}")
    shown = (json.dumps(json.loads(collected.stdout), indent=2) if collected.returncode == 0
             else collected.stderr.strip())
    for line in shown.splitlines():
        say(f"  {line}")
    say("")
    refused = subprocess.run([str(listener), "read", str(missed["n"])],
                             capture_output=True, text=True)
    say(f"  $ fm-slack-listen.py read {missed['n']}     (the turn from the sleep window)")
    say(f"  exit {refused.returncode}   {refused.stderr.strip()}")
    say("")

    say("=" * 78)
    say("CASE 3  no Firstmate session is running")
    say("=" * 78)
    say("")
    readiness = ("free", False)
    before = len(posts())
    nosession = message("status?", f"{float(api['now']()) + offset + 2:.6f}")
    owner("status?")
    await send(second, event("noSession", nosession))
    await until(lambda: len(posts()) > before)
    none = record_for(nosession["ts"])
    await until(lambda: (str(none["n"]), "warning") in reactions())
    await asyncio.sleep(.1)
    notices = len(posts())
    await bridge.report_missed()
    say("      -> immediate reply and the warning reaction; a later resend "
        f"notice adds nothing ({len(posts()) - notices} new post)")

    say("")
    say("=" * 78)
    say("CASE 4  the session exists but is unreachable")
    say("=" * 78)
    say("")
    readiness = ("held", "unknown")
    unreachable = message("try this", f"{float(api['now']()) + offset + 4:.6f}")
    owner("try this")
    await send(second, event("unreachable", unreachable))
    await until(lambda: any("unreachable." in body for body in posts()))
    stuck = record_for(unreachable["ts"])
    await until(lambda: (str(stuck["n"]), "warning") in reactions())
    notices = len(posts())
    await bridge.report_missed()
    say("      -> immediate reply and the warning reaction; a later resend "
        f"notice adds nothing ({len(posts()) - notices} new post)")

    say("")
    say("=" * 78)
    say("CASE 5  the collecting session refuses the turn it was handed")
    say("=" * 78)
    say("")
    stale = inbox.save(pairing.message(message("answer me soon",
                                               f"{time.time() - api['MAX_AGE'] - 5:.6f}"),
                                       "Evstale")[0], inbox.enabled(), None)
    owner("answer me soon      (the session only pauses long after it was sent)")
    collect = subprocess.run([str(listener), "read", str(stale["n"])],
                             capture_output=True, text=True)
    say(f"  $ fm-slack-listen.py read {stale['n']}")
    say(f"  exit {collect.returncode}   {collect.stderr.strip()}")
    await bridge.report_missed()

    await second.frames.put({"type": "disconnect"})
    try:
        await asyncio.wait_for(task, 3)
    except api["Disconnected"]:
        pass
    bridge.publish(connected=False)

    print("\n".join(transcript))

    # Assertions behind the transcript, so the artifact cannot quietly drift.
    assert standing["state"] == "read", standing
    assert collected.returncode == 0 and json.loads(collected.stdout)["text"] == "ship the release"
    assert (str(standing["n"]), "warning") not in reactions(), \
        "a waked turn must not be warned after a resume"
    assert not any("ship the release" in body for body in posts()), \
        "a waked turn must not be named in a resend notice"
    assert missed["refuse_reason"] == "offline-unreported", missed
    assert refused.returncode != 0
    assert (str(missed["n"]), "warning") in reactions()
    assert sum("deploy it while I am out" in body for body in posts()) == 1
    assert sum(body.startswith("No Firstmate session is running.") for body in posts()) == 1
    assert not any("status?" in body for body in posts()), \
        "a no-session refusal gets no notice line"
    assert stuck["refuse_reason"] == "unreachable", stuck
    assert not inbox.marked(stuck["n"], "unreported")
    assert not any("try this" in body for body in posts()), \
        "an unreachable refusal gets no notice line"
    assert collect.returncode != 0
    assert inbox.get(stale["n"])["refuse_reason"] == "expired"
    assert inbox.marked(stale["n"], "unreported") or \
        any("answer me soon" in body for body in posts())
    assert sum("answer me soon" in body for body in posts()) == 1, \
        "a collect-time refusal gets one notice line"
    assert (str(stale["n"]), "warning") in reactions()
    print("\nAll transcript invariants held.", file=sys.stderr)


asyncio.run(main())
