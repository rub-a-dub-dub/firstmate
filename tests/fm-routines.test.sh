#!/usr/bin/env bash
# Drive firstmate's recurring work through bin/fm-routines.sh and the watcher
# with a fixed clock, a real time zone, and a new home for each case. The Slack
# side of a routine is covered by fm-slack-post.test.sh.
set -eu

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
python3 -B - "$ROOT/bin" <<'PY'
from datetime import datetime
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

BIN = Path(sys.argv.pop())
os.environ["TZ"] = "America/Los_Angeles"
time.tzset()


def at(text):
    return datetime.strptime(text, "%Y-%m-%d %H:%M").timestamp()


class RoutinesTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="fm-routines-")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.state = self.home / "state"
        self.config = self.home / "config"
        self.list = self.config / "routines.json"
        self.queue = self.state / ".wake-queue"
        for path in (self.state, self.config, self.home / "data"):
            path.mkdir()
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith("FM_") or key.startswith("FM_WEDGE") or key == "FM_ROOT_OVERRIDE"}
        self.env["FM_HOME"] = str(self.home)

    def routine(self, name="board", **fields):
        entry = {"id": name, "title": f"Review the {name}", "what": f"Look at the {name}.", "every": "daily",
                 "at": "17:40", "minutes": 60, "kind": "working"}
        entry.update(fields)
        return {key: value for key, value in entry.items() if value is not None}

    def set_list(self, *entries, added="2026-12-28 12:00"):
        self.list.write_text(json.dumps(entries))
        os.utime(self.list, (at(added), at(added)))

    def run_at(self, moment, *args, body="", code=0, **env):
        result = subprocess.run(["bash", str(BIN / "fm-routines.sh"), *args], input=body, text=True,
                                capture_output=True, timeout=30,
                                env={**self.env, "FM_ROUTINES_NOW": str(at(moment)), **env})
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        return result

    def sweep(self, moment, **env):
        output = self.run_at(moment, "sweep", **env).stdout
        return [line for line in output.splitlines() if line.startswith("check: ")]

    def queued(self):
        if not self.queue.exists():
            return []
        return [line.split("\t")[4] for line in self.queue.read_text().splitlines()]

    def runs(self, name="board"):
        data = json.loads((self.state / "routines" / "runs.json").read_text())
        return [(run["day"], run["state"]) for run in data["routines"][name]["runs"]]

    def check(self, name, body, register=True):
        path = self.state / f"{name}.check.sh"
        path.write_text(f"#!/usr/bin/env bash\n{body}\n")
        path.chmod(0o700)
        if register:
            subprocess.run(["bash", str(BIN / "fm-check-register.sh"), name], env=self.env, check=True,
                           capture_output=True)

    def test_a_home_without_a_list_does_nothing(self):
        self.assertEqual(self.sweep("2026-12-31 18:00"), [])
        self.assertFalse((self.state / "routines").exists())
        self.assertIn("no routines are set up", self.run_at("2026-12-31 18:00", "list", code=1).stderr)

    def test_a_due_routine_wakes_once_and_is_done_only_with_a_result(self):
        self.set_list(self.routine(), added="2026-12-31 12:00")
        self.assertEqual(self.sweep("2026-12-31 17:39"), [])
        wake, = self.sweep("2026-12-31 17:41")
        self.assertRegex(wake, r"^check: routine-due board: .*Look at the board\.$")
        self.assertEqual(self.sweep("2026-12-31 17:46"), [])
        self.assertEqual(self.queued(), [wake])
        self.assertIn("start it first", self.run_at("2026-12-31 17:47", "finish", "board", "2026-12-31", "ok", body="x", code=1).stderr)
        self.assertIn("Look at the board.", self.run_at("2026-12-31 17:47", "start", "board").stdout)
        self.assertIn("Already running", self.run_at("2026-12-31 17:48", "start", "board").stdout)
        self.run_at("2026-12-31 17:50", "finish", "board", "2026-12-31", "ok", body="", code=1)
        self.assertEqual(self.runs(), [("2026-12-31", "running")])
        self.run_at("2026-12-31 17:50", "finish", "board", "2026-12-31", "ok", body="All clear.")
        self.assertIn("Already finished", self.run_at("2026-12-31 17:51", "finish", "board", "2026-12-31", "ok",
                                                      body="All clear.").stdout)
        for result, body in (("failed", "No."), ("ok", "Something else.")):
            self.assertIn("already ended: ok", self.run_at("2026-12-31 17:51", "finish", "board", "2026-12-31", result,
                                                           body=body, code=1).stderr)
        self.assertIn("Nothing to start", self.run_at("2026-12-31 17:52", "start", "board").stdout)
        self.assertEqual(self.sweep("2027-01-01 17:39"), [])
        self.assertEqual(self.runs(), [("2026-12-31", "ok")])

    def test_starting_before_the_sweep_leaves_no_stale_wake(self):
        self.set_list(self.routine())
        self.run_at("2026-12-28 17:41", "start", "board")
        self.assertEqual(self.sweep("2026-12-28 17:42"), [])

    def test_a_long_gap_is_due_once_and_records_the_missed_days(self):
        self.set_list(self.routine())
        self.sweep("2026-12-28 17:41")
        self.run_at("2026-12-28 17:42", "start", "board")
        self.run_at("2026-12-28 17:50", "finish", "board", "2026-12-28", "ok", body="Fine.")
        # Closed from Monday night until Friday morning.
        self.assertEqual(len(self.sweep("2027-01-01 08:00")), 1)
        self.assertEqual(self.runs(), [("2026-12-28", "ok"), ("2026-12-29", "missed"),
                                       ("2026-12-30", "missed"), ("2026-12-31", "due")])
        # Never started, so the next one replaces it.
        self.assertEqual(len([w for w in self.sweep("2027-01-01 17:41") if "routine-due" in w]), 1)
        self.assertEqual(self.runs()[-2:], [("2026-12-31", "missed"), ("2027-01-01", "due")])

    def test_the_next_run_waits_for_one_still_within_its_time(self):
        self.set_list(self.routine())
        self.sweep("2026-12-28 17:41")
        self.run_at("2026-12-29 17:20", "start", "board")
        self.assertEqual(self.sweep("2026-12-29 17:45"), [])
        self.assertEqual(self.runs(), [("2026-12-28", "running")])
        self.assertIn("routine-due", self.sweep("2026-12-29 18:21")[0])
        self.assertEqual(self.runs(), [("2026-12-28", "unfinished"), ("2026-12-29", "due")])

    def command(self, name, day):
        return f"bin/fm-routines.sh finish {name} {day} ok|needs-you|failed"

    def test_a_late_result_never_lands_on_the_next_run(self):
        self.set_list(self.routine())
        self.sweep("2026-12-28 17:41")
        self.run_at("2026-12-29 17:20", "start", "board")
        # The finish itself can be what overtakes the run, or a gap that also
        # leaves missed days between the two, or a sweep before it.
        for moment, current in (("2026-12-29 18:22", "2026-12-29"), ("2027-01-01 08:00", "2026-12-31"),
                                ("2026-12-29 18:25", "2026-12-29")):
            if moment == "2026-12-29 18:25":
                self.sweep("2026-12-29 18:21")
            for result in ("failed", "ok", "needs-you"):
                with self.subTest(moment=moment, result=result):
                    error = self.run_at(moment, "finish", "board", "2026-12-28", result, body="Monday.", code=1).stderr
                    self.assertIn("2026-12-28 run of Review the board already ended: not finished in time", error)
                    self.assertIn(f"the open run is {current}", error)
        self.assertEqual(self.runs(), [("2026-12-28", "unfinished"), ("2026-12-29", "due")])
        # Its own date closes the next run, started or not.
        self.run_at("2026-12-29 18:26", "finish", "board", "2026-12-29", "failed", body="Offline.")
        self.assertEqual(self.runs(), [("2026-12-28", "unfinished"), ("2026-12-29", "failed")])
        error = self.run_at("2026-12-29 18:27", "finish", "board", "2026-12-27", "ok", body="x", code=1).stderr
        self.assertIn("no run dated 2026-12-27", error)
        self.assertNotIn("open run", error)

    def test_a_late_result_never_lands_on_the_next_check(self):
        self.set_list(self.routine("brew", kind="quiet", check="brew", at="09:00", minutes=30))
        self.check("brew", 'cat "$(dirname "$0")/brew.out"')
        out = self.state / "brew.out"
        for day, following, found, state in (("2026-12-29", "2026-12-30", "second", "running"),
                                             ("2026-12-31", "2027-01-01", "", "ok")):
            out.write_text("first\n")
            self.sweep(f"{day} 09:01")
            out.write_text(found)
            self.sweep(f"{following} 09:01")
            for result in ("ok", "failed"):
                with self.subTest(day=day, result=result):
                    error = self.run_at(f"{following} 09:05", "finish", "brew", day, result, body="Late.", code=1).stderr
                    self.assertIn("not finished in time", error)
                    self.assertEqual(f"the open run is {following}" in error, state == "running")
                    self.assertEqual(self.runs("brew")[-2:], [(day, "unfinished"), (following, state)])
            if state == "running":
                self.assertIn(found, self.run_at(f"{following} 09:06", "start", "brew").stdout)
                self.run_at(f"{following} 09:07", "finish", "brew", following, "ok", body="Seen.")

    def test_every_wake_and_start_give_the_command_for_their_run(self):
        self.set_list(self.routine(), self.routine("brew", kind="quiet", check="brew", at="17:40", minutes=30))
        self.check("brew", "echo news")
        board, brew = self.command("board", "2026-12-28"), self.command("brew", "2026-12-28")
        due, found = self.sweep("2026-12-28 17:41")
        self.assertIn(board, due)
        self.assertIn(brew, found)
        for moment in ("2026-12-28 18:12", "2026-12-28 18:43"):
            late = self.sweep(moment)
            self.assertEqual([board in late[0], brew in late[1]], [True, True])
        # Started after midnight, it is still the run of the day it was due.
        self.assertIn(board, self.run_at("2026-12-29 00:10", "start", "board").stdout)
        self.assertIn(board, self.run_at("2026-12-29 00:11", "start", "board").stdout)
        self.assertIn(board, self.sweep("2026-12-29 01:11")[0])
        self.assertIn(brew, self.run_at("2026-12-29 01:12", "start", "brew").stdout)

    def test_the_next_run_can_be_one_already_waiting(self):
        self.set_list(self.routine())
        self.sweep("2026-12-28 17:41")
        self.run_at("2026-12-29 17:20", "start", "board")
        self.assertIn("next: Tue Dec 29 at 5:40 PM", self.run_at("2026-12-29 17:45", "list").stdout)
        rendered = subprocess.run(
            [sys.executable, "-B", "-c", "import sys; sys.path.insert(0, sys.argv[1]); from pathlib import Path;"
             " import fm_routines; print(fm_routines.render(Path(sys.argv[2]), Path(sys.argv[3])))",
             str(BIN), str(self.config), str(self.state)], text=True, capture_output=True, check=True,
            env={**self.env, "FM_ROUTINES_NOW": str(at("2026-12-29 17:45"))}).stdout
        self.assertIn("| Running now | Tue Dec 29 at 5:40 PM |", rendered)
        finished = self.run_at("2026-12-29 17:50", "finish", "board", "2026-12-28", "ok", body="Fine.").stdout
        self.assertIn("Next due Tue Dec 29 at 5:40 PM.", finished)
        self.assertIn("routine-due board", self.sweep("2026-12-29 17:51")[0])
        self.assertIn("next: Wed Dec 30 at 5:40 PM", self.run_at("2026-12-29 17:52", "list").stdout)

    def test_clock_changes_run_each_day_once(self):
        for start, moments in (
            # 02:30 does not exist on 14 March 2027.
            ("02:30", ["2027-03-13 02:31", "2027-03-14 01:59", "2027-03-14 03:01", "2027-03-14 03:31",
                       "2027-03-14 04:31", "2027-03-15 02:29", "2027-03-15 02:31"]),
        ):
            self.set_list(self.routine(at=start), added="2027-03-12 12:00")
            days = [bool([w for w in self.sweep(moment) if "routine-due" in w]) for moment in moments]
            self.assertEqual(days, [True, False, False, True, False, False, True])
        # 01:30 happens twice on 7 November 2027; the first one counts.
        (self.state / "routines" / "runs.json").unlink()
        self.queue.unlink()
        self.set_list(self.routine(at="01:30"), added="2027-11-06 12:00")
        first = at("2027-11-07 01:31")
        seen = []
        for seconds in (first - 120, first, first + 3600, first + 7200):
            result = subprocess.run(["bash", str(BIN / "fm-routines.sh"), "sweep"], text=True, capture_output=True,
                                    env={**self.env, "FM_ROUTINES_NOW": str(seconds)}, check=True)
            seen.append("routine-due" in result.stdout)
        self.assertEqual(seen, [False, True, False, False])

    def test_weekly_and_monthly_schedules(self):
        self.set_list(self.routine("weekly", every="weekly", day="monday", at="09:00"),
                      self.routine("monthly", every="monthly", day=31, at="09:00"), added="2027-01-31 10:00")
        self.assertEqual(self.sweep("2027-01-31 12:00"), [])
        self.assertIn("weekly", self.sweep("2027-02-01 09:01")[0])
        self.run_at("2027-02-01 09:02", "finish", "weekly", "2027-02-01", "failed", body="Holiday.")
        self.assertEqual(self.sweep("2027-02-07 23:00"), [])
        self.run_at("2027-02-08 09:01", "finish", "weekly", "2027-02-08", "failed", body="Holiday.")
        self.assertIn("monthly", "".join(self.sweep("2027-02-28 09:01")))
        self.assertEqual(self.runs("monthly"), [("2027-02-28", "due")])

    def test_moving_a_time_never_repeats_a_day(self):
        self.set_list(self.routine(at="09:00"))
        self.sweep("2026-12-29 09:01")
        self.run_at("2026-12-29 09:02", "start", "board")
        self.run_at("2026-12-29 09:03", "finish", "board", "2026-12-29", "ok", body="Fine.")
        self.set_list(self.routine(at="17:00"))
        self.assertEqual(self.sweep("2026-12-29 17:01"), [])
        self.assertEqual(len(self.sweep("2026-12-30 17:01")), 1)

    def finish_board(self, day, moment="09:02"):
        self.sweep(f"{day} 09:01")
        self.run_at(f"{day} {moment}", "start", "board")
        self.run_at(f"{day} {moment}", "finish", "board", day, "ok", body="Fine.")

    def test_a_changed_schedule_does_not_reach_back(self):
        weekly = {"every": "weekly", "day": "monday", "at": "09:00"}
        for change, due, next_run in (
            ({"every": "daily", "day": None}, "2027-01-01 09:01", "Fri Jan 1 at 9:00 AM"),
            ({"day": "wednesday"}, "2027-01-06 09:01", "Wed Jan 6 at 9:00 AM"),
        ):
            with self.subTest(change=change):
                self.set_list(self.routine(**weekly), added="2026-12-27 12:00")
                self.finish_board("2026-12-28")
                self.set_list(self.routine(**{**weekly, **change}), added="2026-12-31 11:58")
                self.assertEqual(self.sweep("2026-12-31 12:00"), [])
                listed = self.run_at("2026-12-31 12:01", "list").stdout
                self.assertIn("now: OK: Fine.\n", listed)
                self.assertIn(f"next: {next_run}\n", listed)
                self.assertIn("routine-due board", "".join(self.sweep(due)))
                self.assertEqual(self.runs(), [("2026-12-28", "ok"), (due[:10], "due")])
                (self.state / "routines" / "runs.json").unlink()

    def test_changing_only_the_wording_keeps_missed_days(self):
        self.set_list(self.routine(at="09:00"), added="2026-12-27 12:00")
        self.finish_board("2026-12-28")
        self.set_list(self.routine(at="09:00", title="New", what="Other.", minutes=5), added="2026-12-31 11:58")
        self.sweep("2026-12-31 12:00")
        self.assertEqual(self.runs(), [("2026-12-28", "ok"), ("2026-12-29", "missed"),
                                       ("2026-12-30", "missed"), ("2026-12-31", "due")])

    def test_a_list_removed_and_restored_starts_afresh(self):
        # Saved again, or moved back with the save time it had before.
        for added in ("2027-01-05 11:58", "2026-12-27 12:00"):
            with self.subTest(added=added):
                self.set_list(self.routine(at="09:00"), added="2026-12-27 12:00")
                self.finish_board("2026-12-28")
                self.list.unlink()
                self.assertEqual(self.sweep("2026-12-28 12:00"), [])
                self.set_list(self.routine(at="09:00"), added=added)
                self.assertEqual(self.sweep("2027-01-05 12:00"), [])
                self.assertEqual(self.runs(), [("2026-12-28", "ok")])
                self.assertEqual(len(self.sweep("2027-01-06 09:01")), 1)
                self.assertEqual(self.runs(), [("2026-12-28", "ok"), ("2027-01-06", "due")])
                (self.state / "routines" / "runs.json").unlink()

    def test_the_next_run_is_never_a_day_already_used(self):
        self.set_list(self.routine(at="09:00"), added="2026-12-30 12:00")
        self.finish_board("2026-12-31")
        self.set_list(self.routine(at="20:00"), added="2026-12-31 17:58")
        self.assertEqual(self.sweep("2026-12-31 18:00"), [])
        self.assertIn("next: Fri Jan 1 at 8:00 PM", self.run_at("2026-12-31 18:00", "list").stdout)
        self.assertIn("next due Fri Jan 1 at 8:00 PM", self.run_at("2026-12-31 18:00", "start", "board").stdout)
        self.assertEqual(self.sweep("2026-12-31 20:01"), [])
        self.assertEqual(len(self.sweep("2027-01-01 20:01")), 1)

    def test_late_reminders_stop_after_two(self):
        self.set_list(self.routine())
        self.sweep("2026-12-28 17:41")
        self.assertEqual(self.sweep("2026-12-28 18:10"), [])
        first, = self.sweep("2026-12-28 18:12")
        self.assertRegex(first, "routine-late board: .* has not started\\. ")
        self.assertEqual(self.sweep("2026-12-28 18:30"), [])
        # A sleeping Mac must not run the remaining steps together.
        second, = self.sweep("2026-12-29 03:00")
        self.assertIn("the owner is told next", second)
        for moment in ("2026-12-29 03:20", "2026-12-29 03:31", "2026-12-29 05:00", "2026-12-29 09:00"):
            self.assertEqual(self.sweep(moment), [])
        # Starting begins the time to finish, with its own two reminders.
        self.run_at("2026-12-29 09:30", "start", "board")
        self.assertEqual(self.sweep("2026-12-29 10:29"), [])
        self.assertRegex(self.sweep("2026-12-29 10:31")[0], "routine-late board: .* has not finished\\. ")
        self.assertEqual(len(self.sweep("2026-12-29 11:02")), 1)
        self.assertEqual(self.sweep("2026-12-29 12:00"), [])

    def test_mistakes_are_named_once_and_leave_good_entries_running(self):
        bad = [self.routine("one", at="25:00"), self.routine("two", every="weekly"), self.routine("board"),
               self.routine("Bad Id"), self.routine("three", chek="x"), self.routine("four", minutes=0),
               self.routine("five", check="x"), self.routine("six", every="monthly", day=32), "text"]
        self.set_list(self.routine(), *bad)
        wakes = self.sweep("2026-12-28 17:41")
        self.assertEqual(len(wakes), 2)
        mistakes, = [wake for wake in wakes if wake.startswith("check: routines-list: ")]
        for part in ("entry 2 (one): at must", "entry 3 (two): a weekly", "entry 4 (board): id is already",
                     "entry 5: id must", "entry 6 (three): unknown field 'chek'", "entry 7 (four): minutes",
                     "entry 8 (five): only a quiet", "entry 9 (six): a monthly", "entry 10: must be an object"):
            self.assertIn(part, mistakes)
        self.assertEqual(self.sweep("2026-12-28 17:46"), [])
        listed = self.run_at("2026-12-28 17:47", "list", code=1)
        self.assertIn("Review the board", listed.stdout)
        self.assertIn("entry 2 (one): at must", listed.stderr)
        self.list.write_text("[")
        self.assertIn("cannot be read", self.sweep("2026-12-28 17:50")[0])
        self.assertEqual(self.runs(), [("2026-12-28", "due")])
        self.set_list(self.routine())
        self.assertEqual(self.sweep("2026-12-28 17:55"), [])

    def test_unreadable_records_are_reported_once_and_kept(self):
        self.set_list(self.routine())
        path = self.state / "routines" / "runs.json"
        path.parent.mkdir()
        path.write_text("{")
        self.assertRegex(self.sweep("2026-12-28 17:41")[0], "^check: routines-error: .*runs.json cannot be read")
        self.assertEqual(self.sweep("2026-12-28 17:46"), [])
        self.assertEqual(path.read_text(), "{")

    def test_an_interrupted_sweep_still_delivers_its_wake_once(self):
        self.set_list(self.routine())
        subprocess.run([sys.executable, str(BIN / "fm_routines.py"), "tick"], check=True, capture_output=True,
                       env={**self.env, "FM_ROUTINES_NOW": str(at("2026-12-28 17:41"))})
        before = (self.state / "routines" / "runs.json").read_text()
        self.assertEqual(self.queued(), [])
        self.assertEqual(len(self.sweep("2026-12-28 17:46")), 1)
        # Interrupted again after queueing, before recording that it had.
        (self.state / "routines" / "runs.json").write_text(before)
        self.sweep("2026-12-28 17:51")
        self.assertEqual(len(self.queued()), 1)

    def test_a_quiet_check_runs_itself_and_wakes_only_with_output(self):
        entry = self.routine("brew", kind="quiet", check="brew-updates", at="09:00", minutes=30)
        self.set_list(entry, self.routine("ci", kind="quiet", check="ci-run", at="09:00", minutes=30))
        # Its own files sit beside it in state/, as in the ordinary sweep.
        self.check("brew-updates", 'echo run >> "$(dirname "$0")/brew.log"\ncat "$(dirname "$0")/brew.out" 2>/dev/null\nexit 0')
        self.check("ci-run", "exit 3")
        self.assertEqual(self.sweep("2026-12-29 08:59"), [])
        self.assertFalse((self.state / "brew.log").exists())
        # One script a sweep.
        self.assertEqual(self.sweep("2026-12-29 09:01"), [])
        self.assertEqual(self.runs("brew"), [("2026-12-29", "ok")])
        self.assertEqual(self.runs("ci"), [("2026-12-29", "due")])
        self.assertIn("exit status 3", self.sweep("2026-12-29 09:06")[0])
        self.assertEqual((self.state / "brew.log").read_text(), "run\n")
        self.run_at("2026-12-29 09:07", "finish", "ci", "2026-12-29", "failed", body="Could not look.")
        (self.state / "brew.out").write_text("codex 2 is out\n")
        wake, = [wake for wake in self.sweep("2026-12-30 09:01") if "brew" in wake]
        self.assertRegex(wake, "^check: routine-due brew: .*codex 2 is out$")
        self.assertEqual(self.runs("brew")[-1], ("2026-12-30", "running"))
        self.assertIn("codex 2 is out", self.run_at("2026-12-30 09:02", "start", "brew").stdout)
        # Left alone, it is late like any other run.
        self.assertIn("routine-late brew", "".join(self.sweep("2026-12-30 09:35")))
        self.run_at("2026-12-30 09:36", "finish", "brew", "2026-12-30", "ok", body="Noted.")

    def test_undecodable_check_output_does_not_hold_up_the_others(self):
        self.set_list(self.routine("broken", kind="quiet", check="broken", at="09:00"),
                      self.routine("healthy", kind="quiet", check="healthy", at="09:00"))
        self.check("broken", r"printf 'cut \342\202'")
        self.check("healthy", "exit 0")
        for locale in ("C", "en_US.UTF-8"):
            with self.subTest(locale=locale):
                wake, = self.sweep("2026-12-29 09:01", LC_ALL=locale)
                self.assertRegex(wake, "broken needs a look\\. .* cut")
                self.assertEqual(self.sweep("2026-12-29 09:06", LC_ALL=locale), [])
                self.assertEqual(self.runs("healthy"), [("2026-12-29", "ok")])
                (self.state / "routines" / "runs.json").unlink()
                self.queue.unlink()

    def test_a_check_that_cannot_run_needs_a_look(self):
        self.set_list(self.routine("slow", kind="quiet", check="slow", at="09:00"),
                      self.routine("loose", kind="quiet", check="loose", at="09:05"))
        self.check("slow", "echo partial\nsleep 20")
        self.check("loose", f"touch {self.home}/ran", register=False)
        self.assertRegex(self.sweep("2026-12-29 09:01", FM_CHECK_TIMEOUT="1")[0], "ran out of time. partial")
        self.assertIn("not registered", self.sweep("2026-12-29 09:06")[0])
        self.assertFalse((self.home / "ran").exists())
        self.assertEqual(list(self.state.glob(".fm-*")), [])

    def test_a_removed_routine_starts_afresh_when_it_returns(self):
        self.set_list(self.routine(), self.routine("other"))
        self.sweep("2026-12-28 17:41")
        self.set_list(self.routine("other"))
        self.sweep("2026-12-28 17:46")
        self.assertEqual(self.runs(), [("2026-12-28", "skipped")])
        self.set_list(self.routine(), self.routine("other"), added="2027-01-05 12:00")
        self.assertNotIn("board", "".join(self.sweep("2027-01-05 12:01")))
        self.assertEqual(self.runs(), [("2026-12-28", "skipped")])

    def test_the_watcher_runs_the_sweep_and_leaves_its_checks_to_it(self):
        self.check("mine", 'echo run >> "$(dirname "$0")/mine.log"\necho noisy')
        self.check("ordinary", 'echo run >> "$(dirname "$0")/ordinary.log"')
        soon = datetime.fromtimestamp(time.time() - 120)
        later = datetime.fromtimestamp(time.time() - 3600)
        if soon.date() != later.date():
            self.skipTest("too close to midnight for a due time today")
        self.set_list(self.routine(at=soon.strftime("%H:%M")),
                      self.routine("own", kind="quiet", check="mine", at=soon.strftime("%H:%M"), every="weekly",
                                   day=["monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
                                        "sunday"][(soon.weekday() + 3) % 7]))
        os.utime(self.list, (time.time() - 3600,) * 2)
        watcher = subprocess.run(["bash", str(BIN / "fm-watch.sh")], text=True, capture_output=True, timeout=60,
                                 env={**self.env, "FM_POLL": "1", "FM_CHECK_INTERVAL": "1", "FM_SIGNAL_GRACE": "1"})
        self.assertIn("check: routine-due board", watcher.stdout, watcher.stderr)
        self.assertTrue((self.state / "ordinary.log").exists())
        self.assertFalse((self.state / "mine.log").exists())
        self.assertTrue(any("routine-due board" in payload for payload in self.queued()))

    def test_a_list_alone_needs_supervision(self):
        def needed():
            return subprocess.run(["bash", "-c", '. "$1/fm-supervision-lib.sh"; fm_supervision_needed "$2"', "_",
                                   str(BIN), str(self.state)], env=self.env).returncode == 0

        self.assertFalse(needed())
        self.set_list(self.routine())
        self.assertTrue(needed())


unittest.main(verbosity=2)
PY
pass "routines keep their schedule, records, reminders and checks"
