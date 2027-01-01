"""One durable Skydive watch per primary Slack bridge. See fm-skydive.sh."""
import argparse
from contextlib import contextmanager
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

BIN = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("posting", BIN / "fm-slack-post.py")
posting = importlib.util.module_from_spec(spec)
spec.loader.exec_module(posting)
from fm_skydive_typing import SWITCH, joined, last_stop, window

# Skydive geometry in points. Full-display overlays must match the origin too.
GEOMETRY = {"width": 509, "idle": 116, "activity": 106}
POLL = 2
QUIET = 10
GRACE = 6
REFRESH = 300
LIMIT = 4 * 3600
# Seconds between looks at a running job, and how many the owner allows at a time.
EVERY = 300
LOOKS = 4
# After a click, the seconds Skydive gets to show its message: at least SETTLE, and
# at most SETTLE_MOST while it still looks busy after Done.
SETTLE = 4
SETTLE_MOST = 20
# A stop that begins this soon after Question is Skydive waiting for the answer.
SAME_EVENT = 60
# Seconds after which a window that no watch ever showed is a leftover.
LEFTOVER = 3600
# fm-screen.sh's exit code when it took no picture.
NO_PICTURE = 6
# And when Skydive was not asking, or the watch said that the job is over.
NOT_ASKING = 5
KEEP_CHECKING = "Still working. Keep checking?"
YES = "Yes, keep checking"
HOW_TO_ANSWER = ("To answer from Slack, start your message with !skydive."
                 " If you answered at the Mac, press the button so I keep checking.")
NO_LOOK = "Skydive clicked Question, but I couldn't show you the screen."
ANSWERED = "I answered it, keep checking"
UNKNOWN = "Can't tell"
GONE = "Not running"


def classify(sample):
    if sample is None:
        return GONE
    if sample is False:
        return UNKNOWN
    screens, windows = sample
    heights = [height for _, _, _, width, height in windows if width == GEOMETRY["width"]]
    if len(heights) != 1:
        return UNKNOWN
    active = any(layer == GEOMETRY["activity"] and bounds in screens for layer, *bounds in windows)
    if heights[0] > GEOMETRY["idle"] and active:
        return "Working"
    if heights[0] == GEOMETRY["idle"] and not active:
        return "Stopped"
    return UNKNOWN


def pend(watch, reason, stop, now, early=False):
    watch["pending"] = {
        "id": uuid.uuid4().hex, "reason": reason, "dm": watch["dm"],
        "start": watch.pop("start", watch["opened"]), "stop": stop, "detected": now,
        **({"clicked": "done"} if "done" in watch else {}),
        **({"early": True} if early else {}),
    }
    forget(watch)
    # A !skydive message owns only its own job, not what the watch sees next.
    watch["dm"] = watch.get("asked", watch["dm"])


def forget(watch):
    """Drop what belonged to one job. tidy() then removes its window."""
    for key in ("looks", "done", "question", "waiting", "buttons", "seen", "unanswered"):
        watch.pop(key, None)


def without_a_click(watch):
    """Whether a job that was seen working, and was told about the window, stops with nothing clicked."""
    return ("buttons" in watch and "seen" in watch and "done" not in watch and "question" not in watch
            and "unanswered" not in watch)


def begin(watch, request, dm, message_ts, start, now):
    """Make a !skydive message the job, already started: it can end unseen between samples."""
    for key in ("quiet", "unsure", "reported", "done", "question", "waiting", "buttons", "seen", "unanswered"):
        watch.pop(key, None)
    watch.update(dm=dm, message_ts=message_ts, opened=now, checked=now, dirty=True, present=True,
                 start=start,
                 state="Working" if request["outcome"] == "sent" else UNKNOWN)


def over(watch):
    """A watch started by !skydive lasts until its one job has raised its wake."""
    return watch.get("once") and "start" not in watch and "pending" not in watch


def observe(watch, sample, now):
    """Persist the transition and its pending wake together before publishing."""
    state = classify(sample)
    previous = watch.get("state")
    quit_app = state == GONE and watch.get("present")
    if sample is not False:
        watch["present"] = state != GONE
    if state == UNKNOWN:
        if now - watch.setdefault("unsure", now) < GRACE and now - watch.get("done", now) < SETTLE_MOST:
            watch.update(state=previous or UNKNOWN, checked=now)
            return
        watch.pop("quiet", None)
    else:
        watch.pop("unsure", None)
    if state == "Working":
        if "reported" not in watch:
            watch.setdefault("start", now)
            watch["seen"] = True
        watch.pop("quiet", None)
        if watch.pop("waiting", None):
            # It went on, so the owner answered at the Mac.
            answered(watch, now)
    elif state == "Stopped":
        watch.pop("reported", None)
        if "start" in watch and "waiting" not in watch:
            quiet = watch.setdefault("quiet", now)
            if now - quiet < (SETTLE if "done" in watch else QUIET):
                state = previous
            elif asked_by_click(watch, quiet):
                # The question's own post is the one ping for this. The job is not over.
                watch["waiting"] = True
                del watch["quiet"]
            else:
                pend(watch, "stopped", watch.pop("quiet"), now, without_a_click(watch))
    if quit_app:
        for key in ("quiet", "reported"):
            watch.pop(key, None)
        pend(watch, "quit", now, now)
    elif "start" in watch and now - watch.get("done", now) >= SETTLE_MOST:
        # It still looks busy. What it does from here on belongs to the job just reported.
        watch.pop("quiet", None)
        pend(watch, "stopped", watch["done"], now)
        watch["reported"] = True
    watch.update(state=state, checked=now)
    if state != previous:
        watch["dirty"] = True


# The Done and Question window of a job, in the saved watch:
#   buttons   its private directory (see fm-screen-buttons.swift), until the job is over
#   done      when Skydive clicked Done, until the stop is reported
#   question  when Skydive clicked Question, until the owner answers
#   waiting   Skydive went quiet right after that, so it waits for the answer
#   unanswered  a clicked question posted in another thread, before the watch moved, is still open
#   seen      this watch itself saw the job working
#   reported  a job was reported while Skydive still looked busy, so that work is no new job


def take_click(watch, now):
    """Put a click in the saved watch. Only the window of the job being watched can have one."""
    if "buttons" not in watch:
        return
    folder = Path(watch["buttons"])
    try:
        # Out of the window's way first, so that a click made from now on is not lost.
        if (folder / "click").exists():
            (folder / "click").replace(folder / "taken")
        name = (folder / "taken").read_text()
    except OSError:
        return
    if "start" not in watch:
        return
    if name == "done" and "done" not in watch:
        for key in ("question", "waiting"):
            watch.pop(key, None)
        watch["done"] = now
    elif name == "question" and "question" not in watch:
        watch.pop("done", None)
        watch["question"] = now


def asked_by_click(watch, quiet):
    return "question" in watch and quiet - watch["question"] < SAME_EVENT


def tidy(path, watch):
    """Keep the window of the job being watched on screen, and remove every other one.

    The window ends by itself when this stops, so a crash cannot leave it there.
    """
    kept = Path(watch["buttons"]) if "buttons" in watch else None
    for folder in (path.parent / SWITCH).glob("buttons-*"):
        try:
            if folder == kept:
                (folder / "taken").unlink(missing_ok=True)
                (folder / "show").touch(mode=0o600)
            elif (folder / "show").exists() or time.time() - folder.stat().st_mtime > LEFTOVER:
                shutil.rmtree(folder, ignore_errors=True)
        except OSError:
            pass


# A running job's "looks" in the saved watch:
#   taken, allowed  pictures so far, and how many the owner has allowed
#   next            when the next turn is due, at least EVERY seconds after the last one began
#   turn            the turn that is running; "looking" is set until it starts, if it takes a picture
#   clicked         that turn is for a click on Question, which the limit does not count
#   question        set from when Skydive's question is posted until it is answered
#   asked           the owner was asked whether to keep checking, and has not said yes


def answered(watch, now):
    """The owner answered, so no question is open and a picture from before that is out of date."""
    for key in ("question", "waiting", "unanswered"):
        watch.pop(key, None)
    looks = watch.get("looks", {})
    if "asked" not in looks and ("question" in looks or "turn" in looks):
        for key in ("question", "turn", "clicked"):
            looks.pop(key, None)
        looks["next"] = now + EVERY


def at_work(watch):
    if "start" not in watch or "done" in watch:
        return False
    return "question" in watch or watch.get("state") == "Working" and "quiet" not in watch


def due(watch, reading, now):
    """Begin a turn in the saved watch when one is due, and return its number."""
    if "start" not in watch or "done" in watch:
        return None
    looks = watch.setdefault("looks", {"taken": 0, "allowed": LOOKS, "next": watch["start"] + EVERY})
    if "question" in watch and "question" not in looks:
        # A turn that is still running may be about to post this very question.
        if now - watch["question"] < SETTLE or "turn" in looks and now < looks["next"]:
            return None
        looks.pop("asked", None)
        looks.update(turn=now, next=now + EVERY, looking=True, clicked=True)
        return now
    if "turn" not in looks and ("question" in looks or "asked" in looks):
        return None
    if now < looks["next"] or classify(reading) != "Working":
        return None
    # A turn still open here was cut off, perhaps before it posted what it had to.
    for key in ("question", "asked", "clicked"):
        looks.pop(key, None)
    looks.update(turn=now, next=now + EVERY, looking=looks["taken"] < looks["allowed"])
    # Counted before it is taken, so that a restart cannot take it twice.
    looks["taken"] += looks["looking"]
    return now


def card(watch):
    state = watch["state"]
    if state == "Stopped":
        state += " (looks stopped)"
    checked = time.strftime("%Y-%m-%d %H:%M:%S %Z", time.localtime(watch["checked"]))
    return f"Skydive: {state} · checked {checked}"


def sample(binary):
    try:
        return json.loads(subprocess.check_output([binary], timeout=5))
    except (OSError, subprocess.SubprocessError, ValueError):
        return False


def publish(watch, path):
    event = watch.get("pending")
    if not event:
        return
    payload = (f"check: skydive-{event['reason']} dm={event.get('dm', watch['dm'])} thread={watch['thread_ts']}"
               f" start={event['start']} stop={event['stop']} detected={event['detected']}"
               + (f" clicked={event['clicked']}" if "clicked" in event else ""))
    if "early" in event:
        # Before the wake, so that the screen check finds it.
        with last_stop(path.parent) as stop:
            if stop.get("token") != event["id"]:
                stop.clear()
                stop.update(token=event["id"], generation=watch["generation"], dm=event["dm"],
                            thread_ts=watch["thread_ts"], stop=event["stop"])
    subprocess.run([BIN / "fm-procevent-slack.sh", "skydive", event["id"], payload,
                    str(watch["generation"])], check=True)
    del watch["pending"]
    posting.replace_json(path, watch)


def hand_over(watch, path, now, stop, ended, kept):
    """Raise a started, unreported job before another job or watch replaces it, unless that one keeps it."""
    if "waiting" in watch:
        # Its question was the one ping for this stop, and the new message is the answer.
        del watch["start"]
        forget(watch)
    elif "start" in watch and not kept:
        ended = ended or "done" in watch
        seen = stop if ended else watch.get("unsure", stop)
        early = False
        if "quiet" in watch:
            take_click(watch, now)
            ended, seen, early = True, watch.pop("quiet"), without_a_click(watch)
        pend(watch, "stopped" if ended else "unclear", min(seen, stop), now, early)
        watch["state"] = "Stopped" if ended else UNKNOWN
    posting.replace_json(path, watch)
    publish(watch, path)


def carry(old, watch):
    """Give a job that goes on in another thread its window, and a click not yet reported."""
    keys = ["buttons"]
    if "done" in old:
        keys += ["start", "done"]
    elif "question" not in old.get("looks", {}):
        keys += ["question", "unanswered"]
    elif "question" in old or "unanswered" in old:
        watch["unanswered"] = True
    watch.update({key: old[key] for key in keys if key in old})


def show(bridge, watch, ending=""):
    if watch.get("ts", "") is None:
        return
    payload = {"channel": watch["channel"], "text": card(watch) + ending}
    if "ts" in watch:
        bridge.api("chat.update", dict(payload, ts=watch["ts"]), watch)
    else:
        payload.update(thread_ts=watch["thread_ts"], unfurl_links=False, unfurl_media=False)
        job = dict(watch, target=f"msg:{watch['dm']}", parts=[payload["text"]], sent=0,
                   answers=[watch["message_ts"]])
        watch["ts"] = bridge.attempt("post", payload, job, watch["thread_ts"])


def deliver(bridge, watch, path):
    show(bridge, watch)
    watch.update(dirty=False, sent=watch["checked"])
    posting.replace_json(path, watch)


def close(bridge, watch, reason):
    try:
        show(bridge, watch, f" · {reason}")
    except (posting.DeliveryError, posting.Refusal):
        pass


def finish(bridge, watch, path, reason):
    publish(watch, path)
    close(bridge, watch, reason)
    path.unlink()
    tidy(path, {})


def tick(bridge, path, watch, reading, now):
    publish(watch, path)
    if over(watch):
        finish(bridge, watch, path, "Watch ended")
        return False
    take_click(watch, now)
    observe(watch, reading, now)
    busy = "waiting" not in watch and (
        "quiet" in watch or (watch["state"] != UNKNOWN and ("start" in watch or "unsure" in watch)))
    expired = now >= watch["opened"] + LIMIT and not busy
    if expired and "waiting" in watch:
        del watch["start"]
        forget(watch)
    if expired and "start" in watch:
        pend(watch, "unclear", watch["unsure"], now)
    turn = due(watch, reading, now)
    posting.replace_json(path, watch)
    tidy(path, watch)
    if turn:
        start_turn(turn)
    publish(watch, path)
    if expired:
        finish(bridge, watch, path, "Watch ended after 4 hours")
        return False
    if over(watch):
        finish(bridge, watch, path, "Watch ended")
        return False
    if (watch["dirty"] or now - watch["sent"] >= REFRESH) and now >= watch.get("retry", 0):
        deliver(bridge, watch, path)
    return True


def current(bridge, path):
    watch = posting.read_json(path, {})
    if watch and (not bridge.enabled() or bridge.generation() != watch["generation"]
                  or bridge.pairing() != watch["pairing"]):
        path.unlink()
        watch = {}
    if not watch:
        tidy(path, {})
    return watch


def run(bridge, path, binary):
    while True:
        with path.with_suffix(".lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            watch = current(bridge, path)
            if not watch:
                return
            reading = sample(binary)
            try:
                if not tick(bridge, path, watch, reading, int(time.time())):
                    return
            except posting.DeliveryError as error:
                # A failed edit must not stop local sampling or stop pushes.
                watch["retry"] = int(time.time()) + max(30, error.retry_after)
                if "ts" not in watch and posting.unconfirmed(error):
                    # The status may be in the thread already. Go without it
                    # rather than post a second one.
                    watch["ts"] = None
                posting.replace_json(path, watch)
        time.sleep(POLL)


def start_turn(turn):
    """A picture takes too long to hold the watch's lock, so a turn is a process of its own."""
    subprocess.Popen([sys.executable, "-B", __file__, "look", str(turn)], start_new_session=True,
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


@contextmanager
def during(bridge, path, turn):
    """The watch under its lock and saved afterwards, or None if this turn is no longer its own."""
    with path.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        watch = current(bridge, path)
        if watch.get("looks", {}).get("turn") != turn:
            yield None
            return
        yield watch
        posting.replace_json(path, watch)


def confirm_asking(bridge, path, turn):
    """Keep the question open before it is posted, unless it was answered or its job has ended."""
    with during(bridge, path, turn) as watch:
        if not watch or not at_work(watch):
            raise posting.Refusal("that picture is out of date")
        watch["looks"]["question"] = True


def take_turn(bridge, path, turn):
    """Look once if a picture is left, and ask the owner whether to go on after the last one.

    A turn for a click always tells the owner about it, with or without a picture.
    """
    told = None
    with during(bridge, path, turn) as watch:
        if not watch:
            return
        looks = watch["looks"]
        dm, looking, clicked = str(watch["dm"]), looks.pop("looking", False), "clicked" in looks
    result = looking and subprocess.run(
        [BIN / "fm-screen.sh", "look", dm, "--about", "skydive", "--asking", str(turn),
         *(("--clicked", "question") if clicked else ())],
        stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    with during(bridge, path, turn) as watch:
        if not watch:
            return
        looks = watch["looks"]
        if looking:
            # It says on stdout that it posted, even if it then failed to delete the picture.
            posted = result.returncode in (0, 3, 4) or result.stdout or queued(result)
            if result.returncode == NO_PICTURE and not clicked:
                looks["taken"] -= 1
            elif not posted and result.returncode != NOT_ASKING:
                looks.pop("question", None)
            if "question" in looks and result.stdout.startswith("Posted"):
                told = HOW_TO_ANSWER
            elif clicked and not posted and at_work(watch):
                looks["question"] = True
                told = f"{NO_LOOK} {HOW_TO_ANSWER}"
        go_on = (not clicked and "question" not in looks and "question" not in watch
                 and looks["taken"] >= looks["allowed"] and at_work(watch))
        if go_on:
            looks["asked"] = True
        else:
            end_turn(watch)
    if told:
        offer(dm, told, ANSWERED)
    if not go_on:
        return
    posted = offer(dm, KEEP_CHECKING, YES)
    with during(bridge, path, turn) as watch:
        if watch:
            end_turn(watch)
            if not posted:
                watch["looks"].pop("asked", None)


def end_turn(watch):
    for key in ("turn", "clicked"):
        watch["looks"].pop(key, None)


def offer(dm, text, reply):
    """Post a line with one suggested reply, and return whether Slack has it or will get it."""
    posted = subprocess.run([BIN / "fm-slack.sh", "post", "reply", dm, "--notice", "--suggest-reply", reply],
                            input=text, capture_output=True, text=True, check=False)
    return not posted.returncode or queued(posted)


def queued(result):
    """Whether the outbox still holds a post that Slack has not confirmed."""
    return "queued for retry" in result.stderr


def allow_more(bridge, path, watch, dm, now):
    """The owner's yes, or word that they answered, in the job's own thread allows the next few pictures."""
    state, _, thread = bridge.message(dm, bridge.generation(), bridge.pairing())
    if state != "read":
        raise posting.Refusal("collect the owner DM first")
    if watch.get("thread_ts") != thread or "start" not in watch or "quiet" in watch:
        raise posting.Refusal("the job in that thread is no longer running")
    looks = watch.get("looks", {})
    if "question" in looks:
        answered(watch, now)
    elif "asked" in looks:
        del looks["asked"]
    else:
        raise posting.Refusal("that job is not waiting to hear whether to keep checking")
    looks["allowed"] = looks["taken"] + LOOKS
    posting.replace_json(path, watch)
    print(f"Checking that job up to {LOOKS} more times.")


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
        print(classify(sample(binary)))
        return
    if args.action == "look":
        return take_turn(bridge, path, args.dm)
    if args.action == "asking":
        return confirm_asking(bridge, path, args.dm)
    with path.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        old = current(bridge, path)
        if args.action == "watch":
            generation = bridge.generation()
            pairing = bridge.pairing()
            state, message_ts, thread = bridge.message(args.dm, generation, pairing)
            if state != "read":
                raise posting.Refusal("collect the owner DM before starting a watch")
            now = int(time.time())
            same = old.get("thread_ts") == thread
            watch = dict(generation=generation, pairing=pairing, thread_ts=thread,
                         channel=pairing["SLACK_DM_CHANNEL_ID"], sent=0, dirty=True)
            if args.sent:
                request = posting.read_json(bridge.state / "inbox" / f"{args.dm}.json").get("skydive") or {}
                if request.get("outcome") not in ("sent", "unconfirmed"):
                    raise posting.Refusal("that message was not sent to Skydive")
                if old.get("dm") == args.dm:
                    start_runner(path)
                    return
                start = int(request.get("attempted_at", now))
                if ("continue" in request or joined(request)) and old.get("start", start) < start:
                    for key in ("quiet", "unsure", "done"):
                        old.pop(key, None)
                    answered(old, now)
                    old["opened"] = now
                    posting.replace_json(path, old)
                    start_runner(path)
                    return
                if old:
                    hand_over(old, path, now, start, ended=request["outcome"] == "sent",
                              kept=old.get("start", start) >= start)
                if same:
                    watch = old
                    if not old.get("once"):
                        old.setdefault("asked", old["dm"])
                else:
                    watch["once"] = True
                begin(watch, request, args.dm, message_ts, start, now)
                # There only if the message told Skydive about it, or may have.
                buttons = window(bridge.state, args.dm)
                if buttons.is_dir():
                    watch["buttons"] = str(buttons)
            else:
                if same and (old.get("once") or old.get("asked", old["dm"]) != old["dm"]):
                    # Keep the running job and its status message, and stay on after it.
                    old.pop("once", None)
                    old.update(asked=args.dm, opened=now)
                    posting.replace_json(path, old)
                    start_runner(path)
                    print("Already watching in this thread, and the watch will now continue after this job."
                          " Reply to this message.")
                    return
                if old.get("dm") == args.dm:
                    start_runner(path)
                    return
                reading = sample(binary)
                if old:
                    publish(old, path)
                    observe(old, reading, now)
                    kept = classify(reading) == "Working"
                    hand_over(old, path, now, now, ended=False, kept=kept)
                    if kept:
                        carry(old, watch)
                watch.update(dm=args.dm, message_ts=message_ts, opened=now)
                observe(watch, reading, now)
            # Save before contacting Slack, so a slow Slack cannot lose the job.
            posting.replace_json(path, watch)
            tidy(path, watch)
            start_runner(path)
            if old and old is not watch:
                close(bridge, old, "Watch moved")
        elif args.action == "more":
            allow_more(bridge, path, old, args.dm, int(time.time()))
        elif old:
            finish(bridge, old, path, "Watch ended")


def main():
    parser = argparse.ArgumentParser()
    # Internal: run and reconcile keep the sampler going, look is one turn of looking at a
    # running job, and asking is how fm-screen.sh checks with the watch before it posts.
    parser.add_argument("action", choices=["watch", "more", "stop", "status", "run", "reconcile", "look", "asking"])
    parser.add_argument("dm", nargs="?", type=posting.message_number)
    parser.add_argument("--sent", action="store_true")
    args = parser.parse_args()
    if (args.action in {"watch", "more", "run", "look", "asking"}) != (args.dm is not None):
        parser.error("expected a DM number for watch or more, or the internal number for run, look or asking")
    if args.sent and args.action != "watch":
        parser.error("--sent belongs to watch")
    if sys.platform != "darwin" and args.action not in {"look", "asking"}:
        # fm-screen.sh makes this check for a look.
        parser.error("requires macOS")
    os.umask(0o077)
    bridge = posting.Slack(Path(os.environ["FM_HOME"]))
    if args.action == "watch":
        bridge.generation()
    if args.action in {"more", "stop", "reconcile", "look", "asking"} or args.sent:
        # A sent message needs no first sample, so its watch starts without the compiler.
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
