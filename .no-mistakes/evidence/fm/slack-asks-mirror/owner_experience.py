# Drive the real Slack bridge (bin/fm-slack-listen.py Bridge + the real
# bin/fm-slack.sh / fm-slack-post.py / fm-procevent-slack.sh commands) against a
# loopback Slack API and record everything the owner would see in the DM.
# Usage: owner_experience.py <root> <home> <outdir> <label> <scene>...
import asyncio, json, os, runpy, subprocess, sys, time
from decimal import Decimal
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread

ROOT, HOME, OUT = map(Path, sys.argv[1:4])
LABEL, SCENES = sys.argv[4], set(sys.argv[5:])
TAG = f"{LABEL}-{'-'.join(sorted(SCENES))}"
api = runpy.run_path(str(ROOT / "bin/fm-slack-listen.py"))

config, state = HOME / "config", HOME / "state"
config.mkdir(parents=True, exist_ok=True)
state.mkdir(parents=True, exist_ok=True)
inbox = api["Inbox"](HOME, config, state)
pairing = api["Pairing"]("T123", "A123", "U123", "D123")
inbox.pair_path.write_text("SLACK_WORKSPACE_ID=T123\nSLACK_APP_ID=A123\n"
                           "SLACK_OWNER_USER_ID=U123\nSLACK_DM_CHANNEL_ID=D123\n")
inbox.prepare()
inbox.generation.write_text("1\n")
inbox.marker.touch()
enabled_at = time.time() - 600
os.utime(inbox.marker, (enabled_at, enabled_at))
(inbox.root / "bearings.json").write_text(json.dumps({
    "pairing": {"SLACK_WORKSPACE_ID": "T123", "SLACK_APP_ID": "A123",
                "SLACK_OWNER_USER_ID": "U123", "SLACK_DM_CHANNEL_ID": "D123"},
    "next_check": time.time() + 3600, "next_event_check": time.time() + 3600}))

calls = []            # every Slack API call the owner's DM receives
narrative = []        # ordered owner-visible/behind-the-scenes log


class FakeSlack(BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        calls.append({"api": self.path, "payload": payload, "at": len(calls) + 1})
        raw = json.dumps({"ok": True, "ts": f"{time.time():.6f}", "channel": "D123"}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlack)
Thread(target=server.serve_forever, daemon=True).start()
CLI = {**os.environ, "FM_HOME": str(HOME),
       "FM_SLACK_TEST_API": f"http://127.0.0.1:{server.server_port}"}

readiness = ("held", True)   # ("held", True) = session free; see scenes
timeouts = []                # scripts whose next call times out


def note(kind, text, **extra):
    narrative.append({"kind": kind, "text": text, "calls": len(calls), **extra})
    print(f"  [{kind}] {text}", flush=True)


def cli(*args, body="", expect=0):
    """Run the real operator CLI exactly as a session or the owner would."""
    done = subprocess.run(["bash", str(ROOT / "bin/fm-slack.sh"), *map(str, args)],
                          input=body, text=True, capture_output=True, env=CLI, timeout=30)
    assert done.returncode == expect, (args, done.returncode, done.stderr)
    note("session", "$ bin/fm-slack.sh " + " ".join(map(str, args))
         + (f" <<< {body.splitlines()[0][:70]!r}" if body else ""))
    return done


async def call(script, *args, body=None):
    """The Bridge's one outbound seam, wired to the real helpers."""
    if script == "fm-inbox.sh":
        if "fm-inbox.sh" in timeouts:
            note("bridge", "readiness check (fm-inbox.sh ready) timed out - session mid tool call")
            raise asyncio.TimeoutError
        lock, can_receive = readiness
        return json.dumps({"schema": "fm-primary-ready.v1", "lock": {"state": lock},
                           "can_receive": can_receive}).encode()
    if script == "fm-procevent-slack.sh":
        if "fm-procevent-slack.sh" in timeouts:
            note("bridge", f"wake publish ({script} {' '.join(map(str, args))}) timed out")
            raise asyncio.TimeoutError
        out = await api["command"](script, *args)
        note("bridge", f"wake published: {script} {' '.join(map(str, args))}")
        return out
    if script in ("fm-slack.sh", "fm-slack-post.py"):
        verb = " ".join(map(str, args))
        done = subprocess.run([sys.executable, "-sE", str(ROOT / "bin/fm-slack-post.py"), *map(str, args)],
                              input=body or "", text=True, capture_output=True, env=CLI, timeout=30)
        assert done.returncode == 0, (verb, done.stderr)
        note("bridge", f"Slack effect: {verb}")
        return b""
    return b""


def admit(text, ts=None, **fields):
    """Admit an owner DM the way the live socket path does."""
    event = {"type": "message", "user": pairing.owner, "channel": pairing.dm,
             "channel_type": "im", "text": text, "ts": ts or f"{time.time():.6f}", **fields}
    fields_, reason = pairing.message(event, "Ev" + str(int(time.time() * 1000) % 10**9))
    record = inbox.save(fields_, inbox.enabled(), reason, **({"queued": True} if QUEUED else {}))
    note("owner", f"DM -> Firstmate: {text!r}  (local message #{record['n']})",
         dm=text, ts=record["slack_ts"])
    return record


QUEUED = "queued" in api["Inbox"].save.__code__.co_varnames
# One long-lived Bridge, as in production: its refusal fence is set when the
# process starts, before any of these DMs arrive.
B = api["Bridge"](inbox, pairing, inbox.enabled(), None, call)
bridge = lambda: B


def wake_rows():
    q = Path(os.environ["FM_WAKE_QUEUE"])
    return [line.split("\t")[-1] for line in q.read_text().splitlines()] if q.exists() else []


async def scene_busy():
    """Part 2 + the incident: a busy session must queue with eyes, not refuse."""
    global readiness, timeouts
    print(f"\n=== Scene: owner DMs while the session is busy in a long tool call ({LABEL}) ===")
    note("setup", "session state: lock held, can_receive false (busy mid-step)")
    readiness, timeouts = ("held", False), ["fm-inbox.sh"]
    record = admit("deploy the hotfix when you get a second")
    n = record["n"]
    b = bridge()
    await b.deliver(inbox.get(n))
    timeouts = []
    for _ in range(3):
        again = inbox.get(n)
        if again["state"] != "saved":
            break
        await b.deliver(again)
    live = inbox.get(n)
    note("state", f"message #{n} state={live['state']!r} reason={live.get('refuse_reason')!r} "
                  f"backoff={live.get('wake_backoff')}")
    if live["state"] != "saved":
        note("owner", "Firstmate gave up on this DM instead of queueing it")
        return n
    note("setup", "the long tool call finishes: can_receive true (session free)")
    readiness = ("held", True)
    await b.deliver(inbox.get(n))
    note("state", f"wake queue now holds: {wake_rows()}")
    collected = json.loads(cli("read", n).stdout)
    note("session", f"session collected #{n}: {collected['text']!r}")
    cli("post", "reply", n, body="Hotfix deployed.")
    return n


async def scene_expired():
    """Part 3: a queued DM that cannot be run gets the warning, and the eyes go."""
    global readiness
    print("\n=== Scene: a queued DM the bridge can no longer run ===")
    readiness = ("held", True)
    record = admit("ping me when the build is green")
    n = record["n"]
    b = bridge()
    aged = inbox.get(n)
    aged["wake_due"], aged["saved_at"] = 0, time.time() - api["QUEUE_MAX_AGE"] - 10
    inbox.put(aged)
    note("setup", f"the queue deadline passes ({api['QUEUE_MAX_AGE'] // 3600}h after admission)")
    await b.deliver(inbox.get(n))
    note("state", f"message #{n} state={inbox.get(n)['state']!r} "
                  f"reason={inbox.get(n).get('refuse_reason')!r}")
    await b.report_missed()
    return n


async def scene_swap():
    """Part 3 in isolation: the reaction a refused DM is left wearing."""
    print(f"\n=== Scene: the bot's own reactions on a DM it accepted but could not run ({LABEL}) ===")
    record = admit("restart the worker")
    n = record["n"]
    inbox.change(n, "saved", "refused", "unreachable")
    note("setup", f"message #{n} was accepted (eyes) and then refused as unreachable")
    cli("react", n, "eyes")
    cli("react", n, "warning")
    removed = [c["payload"]["name"] for c in calls if c["api"] == "/api/reactions.remove"]
    note("owner", f"reactions the bot removed from #{n}: {removed or 'none'}")
    return n


async def scene_ask():
    """Part 1: Firstmate needs the owner, so the bot DMs the ask with the PR link."""
    print("\n=== Scene: Firstmate needs the owner (PR ready for review) ===")
    key = "review:firstmate/1312"
    # Shaped exactly like bin/fm-captain-hold.sh's publish_slack_hold body:
    # **title**, blank line, reason, blank line, the task's recorded PR link.
    text = ("**Mirror owner asks into Slack**\n\n"
            "Review needed: the branch is green and ready to merge.\n\n"
            "https://github.com/firstmate/firstmate/pull/1312")
    cli("ask", "open", key, body=text)
    note("session", "the session recorded the ask; the bridge drains it to Slack")
    await call("fm-slack-post.py", "drain")
    thread = inbox.bindings().get("ask:" + key)
    note("state", f"ask thread bound: ask:{key} -> {thread}")
    record = admit("Approved - merge it", thread_ts=thread)
    n = record["n"]
    await bridge().deliver(inbox.get(n))
    collected = json.loads(cli("read", n).stdout)
    note("session", f"collected #{n}: text={collected['text']!r} "
                    f"bound_kind={collected['bound_kind']!r} bound_id={collected['bound_id']!r}")
    cli("post", "reply", n, body="Merged. Thanks!")
    cli("ask", "close", key)
    return n


async def main():
    if "busy" in SCENES:
        await scene_busy()
    if "expired" in SCENES:
        await scene_expired()
    if "swap" in SCENES:
        await scene_swap()
    if "ask" in SCENES:
        await scene_ask()


asyncio.run(main())
(OUT / f"slack-api-calls-{TAG}.json").write_text(json.dumps(calls, indent=2) + "\n")
(OUT / f"narrative-{TAG}.json").write_text(json.dumps(narrative, indent=2) + "\n")
print(f"\nwrote {len(calls)} captured Slack API calls for {TAG}")
