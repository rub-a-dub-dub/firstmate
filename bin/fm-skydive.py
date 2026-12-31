"""One durable Skydive watch per primary Slack bridge. See fm-skydive.sh."""
import argparse
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import uuid

BIN = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("posting", BIN / "fm-slack-post.py")
posting = importlib.util.module_from_spec(spec)
spec.loader.exec_module(posting)

# Skydive geometry in points. Full-display overlays must match the origin too.
GEOMETRY = {
    "width": 509, "idle": 116, "working": range(150, 200),
    "activity": 106, "message": 102,
}
POLL = 2
QUIET = 10
REFRESH = 300
LIMIT = 4 * 3600
UNKNOWN = "Can't tell"
GONE = "Not running"


def classify(sample):
    if sample is None:
        return GONE, False
    if sample is False:
        return UNKNOWN, False
    screens, windows = sample
    layers = {layer for layer, *bounds in windows if bounds in screens}
    message = GEOMETRY["message"] in layers
    heights = [height for _, _, _, width, height in windows if width == GEOMETRY["width"]]
    if len(heights) != 1:
        return UNKNOWN, message
    active = GEOMETRY["activity"] in layers
    if heights[0] in GEOMETRY["working"] and active:
        return "Working", message
    if heights[0] == GEOMETRY["idle"] and not active:
        return "Stopped", message
    return UNKNOWN, message


def observe(watch, sample, now):
    """Persist the transition and its pending wake together before publishing."""
    state, message = classify(sample)
    previous = watch.get("state")
    if state == "Working":
        watch.setdefault("start", now)
        watch.pop("quiet", None)
    elif state == "Stopped" and "start" in watch:
        quiet = watch.setdefault("quiet", now)
        if now - quiet < QUIET:
            state = "Working"
    elif state == UNKNOWN:
        watch.pop("quiet", None)

    quit_app = state == GONE and watch.get("present")
    stopped = state == "Stopped" and "start" in watch
    if stopped or quit_app:
        start = watch.pop("start", watch["opened"])
        quiet = watch.pop("quiet", now)
        end = quiet if stopped else now
        watch["pending"] = {
            "id": uuid.uuid4().hex, "reason": "quit" if quit_app else "stopped",
            "start": start, "stop": end, "detected": now,
        }
    if sample is not False:
        watch["present"] = state != GONE
    watch.update(state=state, message=message, checked=now)
    if state != previous:
        watch["dirty"] = True


def card(watch):
    state = watch["state"]
    if state == "Stopped":
        state += " (looks stopped)"
    checked = time.strftime("%Y-%m-%d %H:%M:%S %Z", time.localtime(watch["checked"]))
    text = f"Skydive: {state} · checked {checked}"
    if watch["message"]:
        text += " · message showing"
    if watch.get("ended"):
        text += " · " + watch["ended"]
    return text


def sample(binary):
    try:
        return json.loads(subprocess.check_output([binary], timeout=5))
    except (OSError, subprocess.SubprocessError, ValueError):
        return False


def publish(watch, path):
    event = watch.get("pending")
    if not event:
        return
    payload = (f"check: skydive-{event['reason']} dm={watch['dm']} thread={watch['thread_ts']}"
               f" start={event['start']} stop={event['stop']} detected={event['detected']}")
    subprocess.run([BIN / "fm-procevent-slack.sh", "skydive", event["id"], payload,
                    str(watch["generation"])], check=True)
    del watch["pending"]
    posting.replace_json(path, watch)


def deliver(bridge, watch, path):
    payload = {"channel": watch["channel"], "text": card(watch)}
    if "ts" in watch:
        bridge.api("chat.update", dict(payload, ts=watch["ts"]), watch)
    else:
        payload.update(thread_ts=watch["thread_ts"], unfurl_links=False, unfurl_media=False)
        job = dict(watch, target=f"msg:{watch['dm']}", parts=[payload["text"]], sent=0,
                   answers=[watch["message_ts"]])
        watch["ts"] = bridge.attempt("post", payload, job, watch["thread_ts"])
    watch.update(dirty=False, sent=watch["checked"])
    posting.replace_json(path, watch)


def tick(bridge, path, watch, reading, now):
    publish(watch, path)
    if not watch.get("ended") and now >= watch["opened"] + LIMIT:
        watch.update(ended="Watch ended after 4 hours", dirty=True)
    if not watch.get("ended"):
        observe(watch, reading, now)
    posting.replace_json(path, watch)
    publish(watch, path)
    if (watch["dirty"] or now - watch["sent"] >= REFRESH) and now >= watch.get("retry", 0):
        deliver(bridge, watch, path)
    if watch.get("ended"):
        if watch["dirty"]:
            return True
        path.unlink()
        return False
    return True


def current(bridge, path):
    watch = posting.read_json(path, {})
    if watch and (not bridge.enabled() or bridge.generation() != watch["generation"]
                  or bridge.pairing() != watch["pairing"]):
        path.unlink()
        return {}
    return watch


def run(bridge, path, binary):
    while True:
        with path.with_suffix(".lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            watch = current(bridge, path)
            if not watch:
                return
            reading = None if watch.get("ended") else sample(binary)
            try:
                if not tick(bridge, path, watch, reading, int(time.time())):
                    return
            except posting.DeliveryError as error:
                # A failed edit must not stop local sampling or stop pushes.
                watch["retry"] = int(time.time()) + max(30, error.retry_after)
                posting.replace_json(path, watch)
        time.sleep(POLL)


def start_runner(path):
    # Transfer the lifetime lock across exec. Reconciliation never starts a
    # second sampler, even if the first is still compiling the macOS probe.
    with path.with_suffix(".runner").open("a") as runner:
        try:
            fcntl.flock(runner, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        subprocess.Popen([sys.executable, "-B", __file__, "run", str(runner.fileno())],
                         pass_fds=(runner.fileno(),), start_new_session=True,
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def command(bridge, args, binary):
    path = bridge.state / "skydive.json"
    if args.action == "reconcile":
        if path.is_file():
            start_runner(path)
        return
    if args.action == "run":
        return run(bridge, path, binary)
    if args.action == "status":
        state, message = classify(sample(binary))
        print(state + (" · message showing" if message else ""))
        return
    with path.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        old = current(bridge, path)
        if args.action == "watch":
            generation = bridge.generation()
            pairing = bridge.pairing()
            state, message_ts, thread = bridge.message(args.dm, generation, pairing)
            if state != "read":
                raise posting.Refusal("collect the owner DM before starting a watch")
            if old.get("dm") == args.dm and not old.get("ended"):
                start_runner(path)
                return
        if old:
            old.update(ended="Watch moved" if args.action == "watch" else "Watch ended",
                       dirty=True, retry=0)
            tick(bridge, path, old, None, int(time.time()))
        if args.action == "watch":
            now = int(time.time())
            watch = dict(generation=generation, pairing=pairing, dm=args.dm, thread_ts=thread,
                         message_ts=message_ts, channel=pairing["SLACK_DM_CHANNEL_ID"], opened=now)
            observe(watch, sample(binary), now)
            deliver(bridge, watch, path)
            start_runner(path)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["watch", "stop", "status", "run", "reconcile"])
    parser.add_argument("dm", nargs="?", type=posting.message_number)
    args = parser.parse_args()
    if (args.action in {"watch", "run"}) != (args.dm is not None):
        parser.error("expected a DM number for watch or an inherited lock for run")
    if sys.platform != "darwin":
        parser.error("requires macOS")
    os.umask(0o077)
    bridge = posting.Slack(Path(os.environ["FM_HOME"]))
    if args.action == "watch":
        bridge.generation()
    if args.action in {"stop", "reconcile"}:
        return command(bridge, args, None)
    if args.action == "run":
        if not os.path.samestat(os.fstat(args.dm), (bridge.state / "skydive.runner").stat()):
            parser.error("missing runner lock")
        fcntl.flock(args.dm, fcntl.LOCK_EX | fcntl.LOCK_NB)
    with tempfile.TemporaryDirectory() as temp:
        binary = Path(temp) / "sample"
        subprocess.run(["swiftc", BIN / "fm-skydive.swift", "-o", binary], check=True)
        command(bridge, args, binary)


if __name__ == "__main__":
    try:
        main()
    except (posting.Refusal, posting.DeliveryError, OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"fm-skydive: {exc}")
