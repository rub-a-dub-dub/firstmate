"""Firstmate's recurring work: the schedule, the run records, and their wording.

bin/fm-routines.sh is the command surface, and docs/configuration.md "Routines"
owns the list's schema and the behavior an operator sees. This module owns
state/routines/runs.json, written only under state/routines/lock:

  routines  {id: {since, schedule, runs: [run, ...]}}, oldest run first,
            bounded; schedule is the [every, day, at] in force from since on,
            and is absent while the routine is off the list
  wakes     {queue key: payload} not yet handed to the durable wake queue
  messages  DMs not yet handed to the Slack outbox
  problem   the list errors firstmate was last woken for

A run is named by the local date it was due, so no clock change, restart, or
edited time can make one day due twice. Its state is due, running, ok,
needs-you, failed, skipped (taken off the list while open), missed (never
started), or unfinished (started, then overtaken by the next one). A
transition and the wake or DM it calls for are one atomic write, so a crash can
neither lose the message nor record it twice; bin/fm-slack-post.py moves
messages to its outbox under its own lock.

FM_ROUTINES_NOW replaces the clock in tests.
"""

import calendar
from contextlib import contextmanager
from copy import deepcopy
from datetime import date, datetime, time as clock, timedelta
import fcntl
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from fm_slack_bearings import PRIVATE_TEXT


HISTORY = 60
LIST_LIMIT = 50  # Slack's canvas tables stop at 300 cells.
START_WINDOW = 30 * 60
GRACE = 30 * 60
RESULTS = {"ok": "Done", "needs-you": "Needs you", "failed": "Failed"}
ENDED = {"missed": "missed, never started", "unfinished": "not finished in time", "skipped": "taken off the list"}
WEEKDAYS = [name.lower() for name in calendar.day_name]
ID = re.compile(r"[a-z0-9][a-z0-9-]{0,63}")
CHECK_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
# These two have their own handling in the watcher's check sweep.
RESERVED_CHECKS = {"x-watch", "contributions"}
FIELDS = {"id", "title", "what", "every", "day", "at", "minutes", "kind", "check"}


class Problem(Exception):
    """A request or a local file that cannot be used, in words for the caller."""


def now_seconds():
    return float(os.environ.get("FM_ROUTINES_NOW") or time.time())


# --- The list ---------------------------------------------------------------

def one_line(value, limit):
    return isinstance(value, str) and value.strip() and len(value) <= limit and value.isprintable()


def entry_error(entry, seen, checks):
    unknown = sorted(set(entry) - FIELDS)
    if unknown:
        return f"unknown field {unknown[0]!r}"
    if not isinstance(entry.get("id"), str) or not ID.fullmatch(entry["id"]):
        return "id must be lowercase letters, digits and dashes"
    if entry["id"] in seen:
        return "id is already used by an earlier entry"
    for field, limit in (("title", 80), ("what", 500)):
        if not one_line(entry.get(field), limit):
            return f"{field} must be one line of 1 to {limit} characters"
    every, day = entry.get("every"), entry.get("day")
    if every == "daily":
        if "day" in entry:
            return "a daily routine takes no day"
    elif every == "weekly":
        if day not in WEEKDAYS:
            return "a weekly routine needs a day such as \"monday\""
    elif every == "monthly":
        if type(day) is not int or not 1 <= day <= 31:
            return "a monthly routine needs a day from 1 to 31"
    else:
        return "every must be daily, weekly or monthly"
    if not isinstance(entry.get("at"), str) or not re.fullmatch(r"([01][0-9]|2[0-3]):[0-5][0-9]", entry["at"]):
        return "at must be a 24-hour local time such as \"17:40\""
    if type(entry.get("minutes")) is not int or not 1 <= entry["minutes"] <= 720:
        return "minutes must be a whole number from 1 to 720"
    if entry.get("kind") not in ("working", "quiet"):
        return "kind must be working or quiet"
    if "check" in entry:
        check = entry["check"]
        if entry["kind"] != "quiet":
            return "only a quiet routine can name a check"
        if not isinstance(check, str) or not CHECK_ID.fullmatch(check) or check in RESERVED_CHECKS:
            return "check must be the id of a registered check script"
        if check in checks:
            return "check is already used by an earlier entry"
    return None


def load_list(config):
    """Return (routines, errors, ids named by any entry), or None when off.

    ids is None when the file as a whole is unreadable, so that nothing is
    mistaken for having been removed.
    """
    path = config / "routines.json"
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as error:
        return [], [f"config/routines.json cannot be read: {error}"], None
    if not isinstance(raw, list):
        return [], ["config/routines.json must be a JSON array of routines"], None
    routines, errors, ids, checks = [], [], set(), set()
    for number, entry in enumerate(raw, 1):
        if not isinstance(entry, dict):
            errors.append(f"entry {number}: must be an object")
            continue
        problem = entry_error(entry, {routine["id"] for routine in routines}, checks)
        if not problem and len(routines) == LIST_LIMIT:
            problem = f"the list holds at most {LIST_LIMIT} routines"
        name = entry.get("id")
        if isinstance(name, str):
            ids.add(name)
        if problem:
            label = f" ({name})" if isinstance(name, str) and ID.fullmatch(name) else ""
            errors.append(f"entry {number}{label}: {problem}")
            continue
        routines.append(entry)
        if "check" in entry:
            checks.add(entry["check"])
    return routines, errors, ids


# --- The schedule -----------------------------------------------------------

def runs_on(routine, day):
    if routine["every"] == "weekly":
        return day.weekday() == WEEKDAYS.index(routine["day"])
    if routine["every"] == "monthly":
        # A month too short for the chosen day runs on its last one.
        return day.day == min(routine["day"], calendar.monthrange(day.year, day.month)[1])
    return True


def due_at(routine, day):
    # A naive local time resolves through the system time zone for that date:
    # a time the clocks skip lands just after the gap, a repeated one is its
    # first reading.
    return datetime.combine(day, clock(*map(int, routine["at"].split(":")))).timestamp()


def passed(routine, now, since, after):
    """Due dates up to now, newest first, that are later than since and after."""
    day = datetime.fromtimestamp(now).date()
    found = []
    while len(found) < HISTORY and day.isoformat() > after:
        due = due_at(routine, day)
        if due <= since:
            break
        if due <= now and runs_on(routine, day):
            found.append((day.isoformat(), due))
        day -= timedelta(days=1)
    return found


def next_due(routine, now, runs):
    after = runs[-1]["day"] if runs else ""
    day = datetime.fromtimestamp(now).date()
    while not (runs_on(routine, day) and day.isoformat() > after and due_at(routine, day) > now):
        day += timedelta(days=1)
    return due_at(routine, day)


def next_run(routine, now, entry):
    """The next date to run, which can be one waiting for the open run to close."""
    runs = entry["runs"]
    waiting = passed(routine, now, entry["since"], runs[-1]["day"] if runs else "")
    return waiting[0][1] if waiting else next_due(routine, now, runs)


# --- The records ------------------------------------------------------------

def runs_path(state):
    return state / "routines" / "runs.json"


def load_records(state):
    empty = {"routines": {}, "wakes": {}, "messages": [], "problem": ""}
    try:
        data = json.loads(runs_path(state).read_text(encoding="utf-8"))
    except FileNotFoundError:
        return empty
    except (OSError, ValueError) as error:
        raise Problem(f"state/routines/runs.json cannot be read: {error}") from None
    if not isinstance(data, dict) or any(type(data.get(key)) is not type(value) for key, value in empty.items()):
        raise Problem("state/routines/runs.json is not a routine record")
    return data


@contextmanager
def records(state):
    """Hold the records exclusively and publish any change on a clean exit."""
    path = runs_path(state)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (path.parent / "lock").open("a", encoding="utf-8") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        data = load_records(state)
        before = deepcopy(data)
        yield data
        if data == before:
            return
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, prefix=".runs.", delete=False) as stream:
            temp = Path(stream.name)
            try:
                json.dump(data, stream, ensure_ascii=False)
                stream.close()
                temp.replace(path)
            finally:
                temp.unlink(missing_ok=True)


def open_run(data, routine):
    runs = data["routines"].get(routine["id"], {}).get("runs", [])
    return runs[-1] if runs and runs[-1]["state"] in ("due", "running") else None


def deadline(routine, run, *, noticed=True):
    if run["state"] == "running":
        return run["started"] + routine["minutes"] * 60
    # Firstmate's own time to start counts from when it could be told, but the
    # canvas judges a run against its schedule.
    return (run["noticed"] if noticed else run["due"]) + START_WINDOW


def advance(data, routines, ids, added, now):
    """Turn every date that has passed into a due or a missed run."""
    for name, entry in data["routines"].items():
        if ids is not None and name not in ids and "schedule" in entry:
            del entry["schedule"]
            entry["since"] = now
            last = entry["runs"][-1] if entry["runs"] else {}
            if last.get("state") in ("due", "running"):
                last.update(state="skipped", finished=now, text="Taken off the list.")
    for routine in routines:
        entry = data["routines"].setdefault(routine["id"], {"runs": []})
        # A schedule starts with the first date after the list was saved with it,
        # which can be before anything looked at the list. A list put back with
        # an older save time starts now.
        timing = [routine["every"], routine.get("day"), routine["at"]]
        if entry.get("schedule") != timing:
            entry.update(since=min(now, added) if added > entry.get("since", float("-inf")) else now,
                         schedule=timing)
        runs = entry["runs"]
        current = open_run(data, routine)
        dates = passed(routine, now, entry["since"], runs[-1]["day"] if runs else "")
        if not dates:
            continue
        if current and current["state"] == "running" and now < deadline(routine, current):
            continue  # The next one waits while this one is within its time.
        if current:
            current.update(state="missed" if current["state"] == "due" else "unfinished", finished=now)
        for day, due in reversed(dates[1:]):
            runs.append({"day": day, "due": due, "state": "missed"})
        day, due = dates[0]
        runs.append({"day": day, "due": due, "state": "due", "noticed": now})
        del runs[:-HISTORY]
        if "check" not in routine:
            data["wakes"][f"routine-due:{routine['id']}:{day}"] = (
                f"check: routine-due {routine['id']}: {routine['title']} is due. {closing(routine, day)} {routine['what']}")


def remind(data, home, routine, now):
    run = open_run(data, routine)
    if not run or (run["state"] == "due" and "check" in routine):
        return
    count = run.get("reminders", 0)
    if now < (run["reminded"] + GRACE if count else deadline(routine, run)):
        return
    waiting = "started" if run["state"] == "due" else "finished"
    if count < 2:
        run.update(reminders=count + 1, reminded=now)
        data["wakes"][f"routine-late:{routine['id']}:{run['day']}:{waiting}:{count + 1}"] = (
            f"check: routine-late {routine['id']}: {routine['title']} was due {when(run['due'])}"
            f" and has not {waiting}" + ("" if count == 0 else "; the owner is told next")
            + f". {closing(routine, run['day'])}")
    elif not run.get("told"):
        run["told"] = now
        detail = (f"was due {when(run['due'])} and has not started" if run["state"] == "due"
                  else f"started {when(run['started'])} and has not finished")
        tell(data, home, routine, run, f"**Late: {routine['title']}**\n\nThis {detail}."
                                       " I'll post here when it's done.")


def tell(data, home, routine, run, text):
    """Record one DM for the paired owner. A bridge that is off gets none."""
    if not (home["config"] / "slack-bridge.enabled").is_file() or (home["root"] / ".fm-secondmate-home").exists():
        return
    try:
        generation = int((home["state"] / "slack" / "generation").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return
    data["messages"].append({"name": f"{time.time_ns():024d}-routine-{routine['id']}", "generation": generation,
                             "target": f"routine:{routine['id']}:{run['day']}", "text": text})


def closing(routine, day):
    return f"Pipe the result to `bin/fm-routines.sh finish {routine['id']} {day} ok|needs-you|failed`."


def settle_wakes(data, routine):
    # A wake that was not queued before firstmate acted would only mislead.
    for key in [key for key in data["wakes"]
                if key.startswith((f"routine-due:{routine['id']}:", f"routine-late:{routine['id']}:"))]:
        del data["wakes"][key]


def conclude(data, home, routine, run, state, text, now):
    settle_wakes(data, routine)
    run.update(state=state, finished=now, text=text)
    if routine["kind"] == "working" or state == "needs-you" or run.get("told"):
        tell(data, home, routine, run, f"**{RESULTS[state]}: {routine['title']}**\n\n{text}")


# --- Wording ----------------------------------------------------------------

def hour(moment):
    return f"{moment.hour % 12 or 12}:{moment:%M} {'AM' if moment.hour < 12 else 'PM'}"


def when(seconds):
    moment = datetime.fromtimestamp(seconds)
    return f"{moment:%a %b} {moment.day} at {hour(moment)}"


def schedule(routine):
    at = hour(datetime.combine(date.today(), clock(*map(int, routine["at"].split(":")))))
    if routine["every"] == "daily":
        return f"Every day at {at}"
    if routine["every"] == "weekly":
        return f"Every {routine['day'].capitalize()} at {at}"
    return f"Day {routine['day']} of each month at {at}"


def cell(text):
    text = PRIVATE_TEXT.sub("[private]", re.sub(r"https?://\S+", "(link)", " ".join(text.split())))
    text = text.replace("|", "/")
    return re.sub(r"([\\`*_\[\]<>@!~&#:])", r"\\\1", text)


def summary(text):
    line = next((line for line in (text or "").splitlines() if line.strip()), "")
    line = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", re.sub(r"[*`]", "", line)).strip(" #>-")
    return cell(line if len(line) <= 100 else line[:99] + "…")


def outcome(routine, runs, now):
    if not runs:
        return "Not run yet"
    run = runs[-1]
    late = run["state"] in ("due", "running") and now >= deadline(routine, run, noticed=False)
    text = {
        "due": f"**Late**: due {when(run['due'])}, not started" if late else "Due now",
        "running": (f"**Late**: started {when(run['started'])}, not finished" if late else
                    "Found something, looking at it" if "found" in run else "Running now")
        if "started" in run else "",
        "missed": f"**Missed**: due {when(run['due'])}",
        "unfinished": f"**Not finished**: due {when(run['due'])}",
        "ok": "OK", "needs-you": "**Needs you**", "failed": "**Failed**", "skipped": "Skipped",
    }[run["state"]]
    detail = summary(run.get("text"))
    if detail:
        text += f": {detail}"
    missed = []
    for earlier in reversed(runs[:-1]):
        if earlier["state"] != "missed":
            break
        missed.append(earlier)
    if missed:
        text += f". **Missed {len(missed)} before that**, latest {when(missed[0]['due'])}"
    return text


def render(config, state):
    """The canvas's Routines part, judged now from the list and the records."""
    loaded = load_list(config)
    if loaded is None:
        return ""
    routines, errors, ids = loaded
    try:
        now = now_seconds()
        data = deepcopy(load_records(state))
        advance(data, routines, ids, added_at(config), now)
        rows = []
        for routine in routines:
            runs = data["routines"][routine["id"]]["runs"]
            started = [run["started"] for run in runs if "started" in run]
            rows.append(" | ".join(["", cell(routine["title"]), schedule(routine),
                                    when(started[-1]) if started else "Not yet", outcome(routine, runs, now),
                                    when(next_run(routine, now, data["routines"][routine["id"]])), ""]).strip())
    except (Problem, KeyError, AttributeError, TypeError, ValueError):
        return "## Routines\n\nThe record of past runs can't be read right now.\n"
    parts = ["## Routines"]
    if rows:
        parts.append("\n".join(["| Routine | When it runs | Last run | How it went | Next run |",
                                "| --- | --- | --- | --- | --- |", *rows]))
    elif not errors:
        parts.append("No routines are set up.")
    if ids is None:
        parts.append("The list of routines can't be read, so none are running.")
    elif errors:
        parts.append(f"Not running because of a mistake in the list: {len(errors)}.")
    return "\n\n".join(parts) + "\n"


# --- Commands ---------------------------------------------------------------

def added_at(config):
    return (config / "routines.json").stat().st_mtime


def main(arguments):
    os.umask(0o077)
    root = Path(os.environ.get("FM_HOME") or Path(__file__).resolve().parent.parent)
    home = {"root": root, "config": Path(os.environ.get("FM_CONFIG_OVERRIDE") or root / "config"),
            "state": Path(os.environ.get("FM_STATE_OVERRIDE") or root / "state")}
    command, *rest = arguments
    now = now_seconds()
    loaded = load_list(home["config"])
    if loaded is None:
        if runs_path(home["state"]).exists():
            with records(home["state"]) as data:
                advance(data, [], set(), now, now)
        if command == "tick":
            return 0
        raise Problem("no routines are set up: config/routines.json is absent")
    routines, errors, ids = loaded

    if command == "list":
        data = deepcopy(load_records(home["state"]))
        advance(data, routines, ids, added_at(home["config"]), now)
        for routine in routines:
            runs = data["routines"][routine["id"]]["runs"]
            print(f"{routine['id']} - {routine['title']} ({routine['kind']})\n"
                  f"  {schedule(routine)}, up to {routine['minutes']} minutes. {routine['what']}\n"
                  f"  now: {outcome(routine, runs, now)}\n  next: {when(next_run(routine, now, data['routines'][routine['id']]))}")
        for error in errors:
            print(f"error: {error}", file=sys.stderr)
        return 1 if errors else 0

    with records(home["state"]) as data:
        advance(data, routines, ids, added_at(home["config"]), now)
        if command == "tick":
            tick(data, home, routines, errors, now)
            return 0
        if command == "wakes":
            for key, payload in data["wakes"].items():
                print(f"{key}\t{' '.join(payload.split())}")
            return 0
        if command == "woken":
            for key in rest:
                data["wakes"].pop(key, None)
            return 0
        routine = next((routine for routine in routines if routine["id"] == rest[0]), None)
        if routine is None:
            raise Problem(f"no usable routine named {rest[0]}; run fm-routines.sh list")
        return {"start": start, "finish": finish, "checked": checked}[command](
            data, home, routine, rest[1:], now)


def tick(data, home, routines, errors, now):
    problem = "; ".join(errors)
    if problem != data["problem"]:
        data["problem"] = problem
        if problem:
            data["wakes"]["routines-list"] = f"check: routines-list: {problem}"
        else:
            data["wakes"].pop("routines-list", None)
    waiting = []
    for routine in routines:
        remind(data, home, routine, now)
        if "check" in routine:
            print(f"claimed\t{routine['check']}")
            run = open_run(data, routine)
            if run and run["state"] == "due":
                waiting.append((run["noticed"], routine["id"], run["day"], routine["check"]))
    # One script a sweep keeps the watcher's wait inside one check's bound.
    if waiting:
        print("\t".join(["check", *min(waiting)[1:]]))


def start(data, home, routine, _, now):
    run = open_run(data, routine)
    runs = data["routines"][routine["id"]]["runs"]
    if run is None:
        print(f"Nothing to start: {routine['title']} is next due {when(next_due(routine, now, runs))}.")
        return 0 if runs and "started" in runs[-1] else 1
    if run["state"] == "due" and "check" in routine:
        raise Problem("this check runs by itself within a few minutes; wait for its wake")
    if run["state"] == "due":
        run.update(state="running", started=now, reminders=0)
        settle_wakes(data, routine)
        if routine["kind"] == "working":
            minutes = routine["minutes"]
            late = f"It was due {when(run['due'])}. " if now >= run["due"] + START_WINDOW else ""
            tell(data, home, routine, run,
                 f"**Running now: {routine['title']}**\n\n{routine['what']}\n\n{late}"
                 f"It can take up to {minutes} minute{'s' if minutes != 1 else ''}."
                 " I'll post the result in this thread.")
        print(f"Started: {routine['title']}")
    else:
        print(f"Already running since {when(run['started'])}: {routine['title']}")
    print(routine["what"])
    if "found" in run:
        print(f"Its check reported: {run['found']}")
    print(closing(routine, run["day"]))
    return 0


def finish(data, home, routine, arguments, now):
    day, state = arguments
    text = sys.stdin.read().strip()
    if not text or len(text) > 12000:
        raise Problem("the result on standard input must be 1 to 12000 characters")
    entry = data["routines"][routine["id"]]
    run = next((run for run in entry["runs"] if run["day"] == day), None)
    current = open_run(data, routine)
    if run is None or run is not current:
        if run and (run["state"], run.get("text")) == (state, text):
            print(f"Already finished: {routine['title']}, {day}, {state}.")
            return 0
        ended = (f"the {day} run of {routine['title']} already ended: {ENDED.get(run['state'], run['state'])}" if run
                 else f"{routine['title']} has no run dated {day}")
        other = f"; the open run is {current['day']}" if current else ""
        raise Problem(f"{ended}{other}. This result was not recorded")
    if run["state"] == "due" and state != "failed":
        raise Problem(f"the {day} run of {routine['title']} is not running; start it first")
    conclude(data, home, routine, run, state, text, now)
    print(f"Finished: {routine['title']}, {day}, {state}. Next due {when(next_run(routine, now, entry))}.")
    return 0


def checked(data, home, routine, arguments, now):
    day, status = arguments
    output = sys.stdin.read().strip()[:4000]
    run = open_run(data, routine)
    if run is None or run["state"] != "due" or run["day"] != day:
        return 0
    if status == "0" and not output:
        run["started"] = now
        conclude(data, home, routine, run, "ok", "Nothing to report.", now)
        return 0
    # Anything else is firstmate's to judge, so the run stays open until it
    # records a result, and the usual reminders apply.
    trouble = {"0": "", "timeout": "The check ran out of time. ",
               "unavailable": "The check script is missing, changed, or not registered. "}.get(
                   status, f"The check failed with exit status {status}. ")
    found = (trouble + output).strip()
    run.update(state="running", started=now, reminders=0, found=found)
    data["wakes"][f"routine-due:{routine['id']}:{day}"] = (
        f"check: routine-due {routine['id']}: {routine['title']} needs a look. {closing(routine, day)} {found}")
    return 0


if __name__ == "__main__":
    sys.stdin.reconfigure(encoding="utf-8", errors="replace")
    sys.stdout.reconfigure(encoding="utf-8")
    try:
        sys.exit(main(sys.argv[1:]))
    except (Problem, OSError) as error:
        print(f"fm-routines: {error}", file=sys.stderr)
        sys.exit(1)
