#!/usr/bin/env bash
# Drive fm-slack-post.py (including fm_slack_format.py and fm_slack_commands.py)
# through its command interface with a loopback Slack API and a new home for each case.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
python3 -B - "$ROOT/bin/fm-slack-post.py" <<'PY'
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import stat
import subprocess
import sys
import tempfile
from threading import Event, Thread
import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit


HELPER = sys.argv.pop()
BIN = Path(HELPER).parent
WRAPPER = str(BIN / "fm-claude-context.sh")
TRUNCATED = object()
NO_ANSWER = object()
# Slack documents these as taking query or form arguments only.
READ_METHODS = ("/api/files.info", "/api/conversations.info")
PAIRING = """SLACK_WORKSPACE_ID=TTEST
SLACK_APP_ID=ATEST
SLACK_OWNER_USER_ID=UTEST
SLACK_DM_CHANNEL_ID=DTEST
"""


def bounded(note):
    # fm-bearings-snapshot.sh projects in_flight[].doing through trunc(90).
    return note if len(note) <= 90 else note[:90] + "\u2026"


class PostingTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="fm-slack-post-")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.state = self.home / "state" / "slack"
        self.config = self.home / "config"
        self.marker = self.config / "slack-bridge.enabled"
        self.spool = self.state / "pending-posts"
        self.outbox = self.state / "outbox.jsonl"
        self.mirror = self.state.parent / ".host-mirror.jsonl"
        self.canvas = self.state / "bearings.json"
        self.snapshot = self.home / "bearings-fixture.json"
        self.calls = []
        self.behaviors = {}
        self.canvas_sections = {}
        self.canvas_titles = {}
        self.partial_canvas_replace = False
        fixture = self

        class FakeSlack(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                request = urlsplit(self.path)
                parameters = parse_qs(request.query)
                if request.path in READ_METHODS:
                    self.answer(request.path, {key: value for key, (value,) in parameters.items()})
                    return
                fixture.calls.append((request.path, parameters, self.headers["Authorization"]))
                channel, = parameters["channel"]
                timestamp, = parameters["message_ts"]
                if request.path != "/api/chat.getPermalink":
                    self.send_error(404)
                    return
                url = (f"https://test.slack.com/archives/{channel}/p{timestamp.replace('.', '')}"
                       f"?thread_ts={timestamp}&cid={channel}")
                raw = json.dumps({"ok": True, "channel": channel, "permalink": url}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_POST(self):
                payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                self.answer(self.path, payload)

            def answer(self, path, payload):
                fixture.calls.append((path, payload, self.headers["Authorization"]))
                index = len(fixture.calls)
                code, result = fixture.behaviors.get(index, (200, None))
                if path in READ_METHODS and self.command == "POST":
                    # Slack ignores a JSON body here, so the argument never arrives.
                    code, result = 200, {"ok": False, "error": "missing_argument"}
                if callable(result):
                    result = result()
                if result is NO_ANSWER:
                    fixture.released.wait(20)
                    return
                if result is TRUNCATED:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", "64")
                    self.end_headers()
                    self.wfile.write(b'{"ok": tr')
                    return
                if result is None:
                    if path.endswith("conversations.canvases.create"):
                        result = {"ok": True, "canvas_id": "FBEARINGS"}
                    elif path.endswith("files.info"):
                        result = {"ok": True, "file": {"id": payload.get("file")}}
                    else:
                        result = {"ok": True, "ts": f"2000.{index:06d}", "channel": "DTEST"}
                if code == 200 and isinstance(result, dict) and result.get("ok"):
                    if path == "/api/conversations.canvases.create":
                        canvas_id = result["canvas_id"]
                        fixture.canvas_sections[canvas_id] = [payload["document_content"]["markdown"]]
                    elif payload.get("changes", [{}])[0].get("operation") == "rename":
                        fixture.canvas_titles[payload["canvas_id"]] = \
                            payload["changes"][0]["title_content"]["markdown"]
                    elif path == "/api/canvases.edit":
                        canvas_id = payload["canvas_id"]
                        markdown = payload["changes"][0]["document_content"]["markdown"]
                        sections = [block for block in re.split(r"(?m)(?=^## )", markdown) if block]
                        previous = fixture.canvas_sections.get(canvas_id, [])
                        if fixture.partial_canvas_replace and len(previous) > 1 and len(sections) > 1:
                            # Model Slack accepting a structured replacement but retaining a stale
                            # section and moving the new first section's body into it.
                            heading, _, body = sections[0].partition("\n\n")
                            sections[:1] = [heading + "\n\n", previous[1] + body]
                        fixture.canvas_sections[canvas_id] = sections
                raw = json.dumps(result).encode()
                self.send_response(code)
                if code == 429:
                    self.send_header("Retry-After", "30")
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

        server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlack)
        self.addCleanup(server.server_close)
        self.released = Event()
        self.addCleanup(self.released.set)
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        self.addCleanup(worker.join)
        self.addCleanup(server.shutdown)
        self.env = dict(os.environ, FM_HOME=str(self.home),
                        FM_SLACK_TEST_BEARINGS_SNAPSHOT=str(self.snapshot),
                        FM_SLACK_TEST_API=f"http://127.0.0.1:{server.server_port}")

    def enable(self, generation=1, canvas=False):
        self.config.mkdir(exist_ok=True)
        (self.state / "inbox").mkdir(parents=True, exist_ok=True)
        (self.config / "slack-bridge.env").write_text(PAIRING)
        (self.state / "generation").write_text(f"{generation}\n")
        self.marker.touch()
        if not canvas:
            # Existing posting cases have no Bearings check due during them.
            self.canvas.write_text(json.dumps({
                "pairing": dict(line.split("=") for line in PAIRING.splitlines()),
                "next_check": time.time() + 3600,
                "next_event_check": time.time() + 3600,
            }))

    def message(self, n=1, **fields):
        record = {"n": n, "generation": 1, "slack_event_id": f"Ev{n}",
                  "slack_ts": f"1000.{n:06d}", "channel": "DTEST", "thread_ts": None,
                  "user": "UTEST", "text": "do the thing", "saved_at": 1000,
                  "state": "read", "refuse_reason": None, "bound_kind": None,
                  "bound_id": None}
        record.update(fields)
        (self.state / "inbox" / f"{n}.json").write_text(json.dumps(record))

    def command(self, *args, body="", success=True):
        result = subprocess.run([sys.executable, HELPER, *args], input=body, text=True,
                                capture_output=True, env=self.env, timeout=15)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
        return result

    def posts(self):
        return [payload for path, payload, _ in self.calls if path == "/api/chat.postMessage"]

    def reactions(self):
        return [payload for path, payload, _ in self.calls if path == "/api/reactions.add"]

    def removed_reactions(self):
        return [payload for path, payload, _ in self.calls if path == "/api/reactions.remove"]

    def shell(self, script, *args):
        return subprocess.run(["bash", str(BIN / script), *args], check=True,
                              text=True, capture_output=True, env=self.env, timeout=15)

    def drain_home(self):
        subprocess.run(["git", "-C", str(self.home), "init", "-q"], check=True, env=self.env)
        (self.home / "AGENTS.md").touch()
        (self.home / "bin").symlink_to(BIN)
        (self.config / "supervision-host-off").touch()

    def test_skydive_watch(self):
        sys.path.insert(0, str(BIN))
        self.addCleanup(sys.path.remove, str(BIN))
        self.enable()
        self.message(1, thread_ts="1000.000010")
        self.message(2)
        self.message(3, user="UOTHER")
        path = self.state / "skydive.json"
        queue = self.state.parent / ".wake-queue"
        display = [0, 0, 1920, 1080]
        idle = [[display], [[104, 8, 9, 509, 116]]]
        opening = [[display], [[104, 8, 9, 509, 150], [106, 1920, 0, 1920, 1080]]]
        work = [[display], [[104, 8, 9, 509, 199], [106, *display]]]
        tall = [[display], [[104, 8, 9, 509, 320], [106, *display]]]
        flat = [[display], idle[1] + [[106, *display]]]
        missing = [[display], []]
        double = [[display], work[1] + idle[1]]
        unknown = [[display], [[104, 8, 9, 510, 116]]]
        with patch.dict(os.environ, self.env, clear=True):
            def restart():
                module = runpy.run_path(str(BIN / "fm-skydive.py"))
                # Looks at a running job are tested in fm-screen.test.sh.
                module["tick"].__globals__["start_turn"] = lambda _: None
                return module, module["posting"].Slack(self.home)

            module, bridge = restart()
            for sample, expected in [(idle, "Stopped"), (opening, "Can't tell"),
                                     (work, "Working"), (tall, "Working"),
                                     (flat, "Can't tell"), (missing, "Can't tell"),
                                     (double, "Can't tell"), (False, "Can't tell"),
                                     (unknown, "Can't tell"), (None, "Not running")]:
                self.assertEqual(module["classify"](sample), expected)

            def command(action, dm=None):
                with patch.dict(module["command"].__globals__, sample=lambda _: idle,
                                start_runner=lambda _: None), patch("time.time", return_value=1000):
                    module["command"](bridge, SimpleNamespace(action=action, dm=dm, sent=False), None)
                if action == "watch":
                    tick(1000, idle)

            def tick(now, sample):
                watch = json.loads(path.read_text())
                module["tick"](bridge, path, watch, sample, now)

            command("watch", 1)
            self.assertEqual(self.posts()[0]["thread_ts"], "1000.000010")
            with self.assertRaises(module["posting"].Refusal):
                command("watch", 3)
            tick(1002, work)
            tick(1004, idle)
            tick(1006, work)
            tick(1008, idle)
            tick(1016, idle)
            self.assertFalse(queue.exists())
            module, bridge = restart()
            # Lose the runner after publication but before it clears its
            # pending transition, then drain the queue before recovery.
            real_publish = module["publish"]
            def interrupted(watch, path):
                pending = dict(watch)
                real_publish(watch, path)
                if "pending" in pending:
                    path.write_text(json.dumps(pending))
                    raise InterruptedError

            with patch.dict(module["tick"].__globals__, publish=interrupted):
                with self.assertRaises(InterruptedError):
                    tick(1018, idle)
            first = queue.read_text()
            queue.write_text("")
            module, bridge = restart()
            tick(1019, idle)
            self.assertEqual(queue.read_text(), "")
            tick(1020, idle)
            self.assertEqual(len(self.calls), 3)
            self.assertIn("looks stopped", self.calls[-1][1]["text"])
            self.assertIn("dm=1 thread=1000.000010 start=1002 stop=1008 detected=1018",
                          first)
            self.assertTrue((self.state.parent / ".watch-doorbell").exists())
            tick(1022, work)
            tick(1024, unknown)
            tick(1026, None)
            tick(1028, None)
            self.assertEqual(len(queue.read_text().splitlines()), 1)
            self.assertIn("skydive-quit", queue.read_text())
            self.assertEqual([call[1]["ts"] for call in self.calls[1:]], ["2000.000001"] * 4)
            tick(1326, None)
            self.assertEqual(len(self.calls), 6)
            command("watch", 2)
            self.assertIn("Watch moved", self.calls[-2][1]["text"])
            self.assertEqual(self.posts()[-1]["thread_ts"], "1000.000002")
            command("stop")
            self.assertIn("Watch ended", self.calls[-1][1]["text"])
            self.assertFalse(path.exists())
            command("watch", 2)
            tick(15400, idle)
            self.assertIn("4 hours", self.calls[-1][1]["text"])
            self.assertFalse(path.exists())

    def skydive(self):
        self.enable()
        self.message(1)
        self.message(2)
        sys.path.insert(0, str(BIN))
        self.addCleanup(sys.path.remove, str(BIN))
        environment = patch.dict(os.environ, self.env, clear=True)
        environment.start()
        self.addCleanup(environment.stop)
        module = runpy.run_path(str(BIN / "fm-skydive.py"))
        module["tick"].__globals__["start_turn"] = lambda _: None
        bridge = module["posting"].Slack(self.home)
        path = self.state / "skydive.json"
        display = [0, 0, 1920, 1080]
        idle = [[display], [[104, 8, 9, 509, 116]]]

        started = []

        def command(action, dm=None, sent=False, now=1000, sample=idle, runner=True):
            with patch.dict(module["command"].__globals__, sample=lambda _: sample,
                            start_runner=started.append), patch("time.time", return_value=now):
                module["command"](bridge, SimpleNamespace(action=action, dm=dm, sent=sent), None)
            # The runner's first check posts a requested watch's status message.
            if runner and action == "watch" and not sent and "ts" not in json.loads(path.read_text()):
                tick(now, sample)

        def tick(now, sample):
            return module["tick"](bridge, path, json.loads(path.read_text()), sample, now)

        return SimpleNamespace(
            command=command, tick=tick, path=path, started=started, module=module, bridge=bridge, queue=self.state.parent / ".wake-queue",
            idle=idle, missing=[[display], []],
            opening=[[display], [[104, 8, 9, 509, 170]]],
            flat=[[display], idle[1] + [[106, *display]]],
            work=[[display], [[104, 8, 9, 509, 320], [106, *display]]],
            double=[[display], idle[1] * 2],
            cards=lambda: [call[1]["text"].split(" · ")[0] for call in self.calls])

    def sent_message(self, n, outcome="sent", at=998.5, **fields):
        self.message(n, skydive={"text": "secret words", "outcome": outcome, "state": "done",
                                 "attempted_at": at,
                                 "detail": {"method": "insert", "probes": {"as_found": "passed"}}}, **fields)

    def test_skydive_sent_message_pings_for_a_job_no_sample_saw(self):
        for outcome, first in (("sent", "Skydive: Working"), ("unconfirmed", "Skydive: Can't tell")):
            with self.subTest(outcome):
                self.calls.clear()
                sky = self.skydive()
                sky.queue.unlink(missing_ok=True)
                self.sent_message(3, outcome)
                sky.command("watch", 3, sent=True)
                # Saved and running before Slack is contacted at all.
                self.assertEqual(([], [sky.path]), (self.calls, sky.started))
                self.assertTrue(sky.tick(1002, sky.idle))
                self.assertTrue(sky.tick(1010, sky.idle))
                self.assertFalse(sky.queue.exists())
                self.assertFalse(sky.tick(1012, sky.idle))
                wake, = sky.queue.read_text().splitlines()
                self.assertIn("skydive-stopped dm=3 thread=1000.000003 start=998 stop=1002 detected=1012", wake)
                self.assertNotIn("secret", wake + json.dumps(self.calls))
                # One status message, and the watch is over.
                self.assertEqual([first, "Skydive: Stopped (looks stopped)"], sky.cards())
                self.assertEqual(1, len(self.posts()))
                self.assertIn("Watch ended", self.calls[-1][1]["text"])
                self.assertFalse(sky.path.exists())

    def test_skydive_sent_watch_ends_after_an_interrupted_wake(self):
        sky = self.skydive()
        self.sent_message(3)
        sky.command("watch", 3, sent=True)
        sky.tick(1002, sky.idle)
        with patch.dict(sky.module["tick"].__globals__, finish=lambda *_: (_ for _ in ()).throw(InterruptedError)):
            with self.assertRaises(InterruptedError):
                sky.tick(1012, sky.idle)
        self.assertTrue(sky.path.exists())
        # Work the owner starts later is not this watch's job.
        self.assertFalse(sky.tick(1014, sky.work))
        self.assertFalse(sky.path.exists())
        self.assertEqual(1, len(sky.queue.read_text().splitlines()))

    def test_skydive_sent_watch_reports_a_quit(self):
        sky = self.skydive()
        self.sent_message(3)
        sky.command("watch", 3, sent=True)
        self.assertFalse(sky.tick(1002, None))
        self.assertIn("skydive-quit dm=3 thread=1000.000003 start=998", sky.queue.read_text())
        self.assertFalse(sky.path.exists())

    def test_skydive_unsent_message_starts_no_watch(self):
        sky = self.skydive()
        self.sent_message(3, "not-sent")
        for n in (1, 3):
            with self.assertRaises(sky.module["posting"].Refusal):
                sky.command("watch", n, sent=True)
        self.assertEqual((False, []), (sky.path.exists(), sky.started))

    def test_skydive_next_message_in_the_thread_keeps_the_status_message(self):
        sky = self.skydive()
        self.sent_message(3)
        self.sent_message(4, at=1005.5, thread_ts="1000.000003")
        sky.command("watch", 3, sent=True)
        sky.tick(1002, sky.work)
        sky.tick(1004, sky.idle)
        sky.command("watch", 4, sent=True, now=1006)
        # The first job's quiet does not count toward the second.
        self.assertTrue(sky.tick(1008, sky.idle))
        self.assertTrue(sky.tick(1016, sky.idle))
        self.assertFalse(sky.tick(1018, sky.idle))
        first, second = sky.queue.read_text().splitlines()
        self.assertTrue(first.endswith("skydive-stopped dm=3 thread=1000.000003 start=998 stop=1004"
                                       " detected=1006"), first)
        self.assertTrue(second.endswith("skydive-stopped dm=4 thread=1000.000003 start=1005 stop=1008"
                                        " detected=1018"), second)
        self.assertEqual(1, len(self.posts()))
        self.assertEqual({"2000.000001"}, {call[1]["ts"] for call in self.calls[1:]})

    def test_skydive_message_moves_a_watch_from_another_thread(self):
        sky = self.skydive()
        sky.command("watch", 1)
        self.sent_message(3)
        # Slack refusing the old status cannot stop the new watch.
        self.behaviors[2] = (429, {"ok": False})
        sky.command("watch", 3, sent=True)
        self.assertIn("Watch moved", self.calls[-1][1]["text"])
        self.assertEqual("2000.000001", self.calls[-1][1]["ts"])
        self.assertEqual(3, json.loads(sky.path.read_text())["dm"])
        sky.tick(1002, sky.idle)
        self.assertEqual("1000.000003", self.posts()[-1]["thread_ts"])
        self.assertFalse(sky.tick(1012, sky.idle))

    def test_skydive_message_in_another_thread_reports_the_job_before_it(self):
        sky = self.skydive()
        self.sent_message(3)
        self.sent_message(4, at=1005.5)
        sky.command("watch", 3, sent=True)
        sky.tick(1002, sky.work)
        with patch.dict(sky.module["command"].__globals__, publish=lambda *_: (_ for _ in ()).throw(InterruptedError)):
            with self.assertRaises(InterruptedError):
                sky.command("watch", 4, sent=True, now=1006)
        # The listener's next try reports the same job once.
        sky.command("watch", 4, sent=True, now=1007)
        wake, = sky.queue.read_text().splitlines()
        self.assertTrue(wake.endswith("skydive-stopped dm=3 thread=1000.000003 start=998 stop=1005"
                                      " detected=1006"), wake)
        self.assertRegex(self.calls[-1][1]["text"], "looks stopped.*Watch moved")
        sky.tick(1008, sky.idle)
        self.assertFalse(sky.tick(1018, sky.idle))
        self.assertIn("skydive-stopped dm=4 thread=1000.000004 start=1005 stop=1008",
                      sky.queue.read_text().splitlines()[1])

    def test_skydive_requested_watch_does_not_report_the_new_job_as_its_own(self):
        sky = self.skydive()
        sky.command("watch", 1)
        self.sent_message(3, at=1001.5)
        # The running watch can see the new job before the listener names it.
        sky.tick(1002, sky.work)
        sky.command("watch", 3, sent=True, now=1003)
        self.assertFalse(sky.queue.exists())
        sky.tick(1004, sky.idle)
        self.assertFalse(sky.tick(1014, sky.idle))
        wake, = sky.queue.read_text().splitlines()
        self.assertIn("skydive-stopped dm=3 thread=1000.000003 start=1001 stop=1004", wake)

    def test_skydive_message_reports_an_unreadable_job_before_it(self):
        for thread in ("1000.000003", "1000.000004"):
            for outcome, wake in (("sent", "skydive-stopped dm=3 thread=1000.000003 start=998 stop=1015"),
                                  ("unconfirmed", "skydive-unclear dm=3 thread=1000.000003 start=998 stop=1004")):
                with self.subTest(thread=thread, outcome=outcome):
                    sky = self.skydive()
                    sky.path.unlink(missing_ok=True)
                    sky.queue.unlink(missing_ok=True)
                    self.sent_message(3)
                    self.sent_message(4, outcome, at=1015.5, thread_ts=thread)
                    sky.command("watch", 3, sent=True)
                    sky.tick(1002, sky.work)
                    sky.tick(1004, sky.missing)
                    sky.tick(1012, sky.missing)
                    sky.command("watch", 4, sent=True, now=1016)
                    first, = sky.queue.read_text().splitlines()
                    self.assertTrue(first.endswith(wake + " detected=1016"), first)
                    sky.tick(1018, sky.idle)
                    self.assertFalse(sky.tick(1028, sky.idle))
                    self.assertIn(f"skydive-stopped dm=4 thread={thread} start=1015 stop=1018",
                                  sky.queue.read_text().splitlines()[1])

    def pressed(self, n, outcome, at, **fields):
        self.message(n, skydive={"continue": True, "outcome": outcome, "state": "done",
                                 "attempted_at": at}, **fields)

    def joined(self, n, outcome, at, **fields):
        self.sent_message(n, outcome, at, **fields)
        path = self.state / "inbox" / f"{n}.json"
        record = json.loads(path.read_text())
        record["skydive"]["detail"]["joined"] = True
        path.write_text(json.dumps(record))

    def check_carries_on_the_watched_job(self, outcome, save):
        for thread in ("1000.000003", "1000.000004"):
            for pause in ("idle", "missing"):
                with self.subTest(thread=thread, pause=pause):
                    self.calls.clear()
                    sky = self.skydive()
                    sky.queue.unlink(missing_ok=True)
                    self.sent_message(3)
                    save(4, outcome, 15399.5, thread_ts=thread)
                    sky.command("watch", 3, sent=True)
                    sky.tick(1002, sky.work)
                    sky.tick(15388, sky.work)
                    sky.tick(15391, getattr(sky, pause))
                    sky.tick(15398, getattr(sky, pause))
                    sky.command("watch", 4, sent=True, now=15400)
                    self.assertTrue(sky.tick(15402, getattr(sky, pause)))
                    self.assertTrue(sky.tick(15404, sky.work))
                    self.assertFalse(sky.queue.exists())
                    self.assertTrue(sky.tick(15500, sky.idle))
                    self.assertFalse(sky.tick(15510, sky.idle))
                    wake, = sky.queue.read_text().splitlines()
                    self.assertTrue(wake.endswith("skydive-stopped dm=3 thread=1000.000003 start=998 stop=15500"
                                                  " detected=15510"), wake)
                    self.assertEqual(["1000.000003"], [post["thread_ts"] for post in self.posts()])

    def test_skydive_confirmed_continue_carries_on_the_watched_job(self):
        self.check_carries_on_the_watched_job("sent", self.pressed)

    def test_skydive_unconfirmed_continue_carries_on_the_watched_job(self):
        self.check_carries_on_the_watched_job("unconfirmed", self.pressed)

    def test_skydive_message_into_a_running_job_carries_on_the_watched_job(self):
        self.check_carries_on_the_watched_job("sent", self.joined)

    def test_skydive_unconfirmed_message_into_a_running_job_carries_on_the_watched_job(self):
        self.check_carries_on_the_watched_job("unconfirmed", self.joined)

    def test_skydive_continue_or_joined_message_without_an_unreported_job_starts_its_own_watch(self):
        for before in ("no watch", "reported job", "resumed before the watch was named"):
            for outcome, save in (("sent", self.pressed), ("unconfirmed", self.pressed),
                                  ("sent", self.joined), ("unconfirmed", self.joined)):
                with self.subTest(before=before, outcome=outcome, save=save.__name__):
                    self.calls.clear()
                    sky = self.skydive()
                    sky.path.unlink(missing_ok=True)
                    sky.queue.unlink(missing_ok=True)
                    save(4, outcome, 1019.5)
                    if before != "no watch":
                        sky.command("watch", 1)
                        sky.tick(1002, sky.work)
                        sky.tick(1004, sky.idle)
                        sky.tick(1014, sky.idle)
                        self.assertIn("skydive-stopped dm=1", sky.queue.read_text())
                        sky.queue.unlink()
                    if before.startswith("resumed"):
                        sky.tick(1020, sky.work)
                    sky.command("watch", 4, sent=True, now=1021)
                    self.assertFalse(sky.queue.exists())
                    self.assertTrue(sky.tick(1022, sky.idle))
                    self.assertFalse(sky.tick(1032, sky.idle))
                    wake, = sky.queue.read_text().splitlines()
                    self.assertIn("skydive-stopped dm=4 thread=1000.000004 start=1019 stop=1022", wake)
                    self.assertEqual("1000.000004", self.posts()[-1]["thread_ts"])

    def test_skydive_new_request_in_the_thread_reports_an_unreadable_job(self):
        sky = self.skydive()
        self.message(5, thread_ts="1000.000001")
        sky.command("watch", 1)
        sky.tick(1002, sky.work)
        sky.command("watch", 5, now=1006, sample=False)
        wake, = sky.queue.read_text().splitlines()
        self.assertTrue(wake.endswith("skydive-unclear dm=1 thread=1000.000001 start=1002 stop=1006 detected=1006"),
                        wake)
        self.assertEqual(5, json.loads(sky.path.read_text())["dm"])

    def test_skydive_request_from_another_thread_reports_any_job_not_clearly_working(self):
        for name, seen, reading, stop in (("quiet", "idle", "idle", 1004), ("just ended", "work", "idle", 1006),
                                          ("quiet, then unreadable", "idle", "missing", 1004),
                                          ("unreadable", "work", "missing", 1006),
                                          ("still unreadable", "missing", "missing", 1004),
                                          ("working", "work", "work", None), ("resumed", "idle", "work", None)):
            with self.subTest(name):
                sky = self.skydive()
                sky.path.unlink(missing_ok=True)
                sky.queue.unlink(missing_ok=True)
                self.sent_message(3)
                sky.command("watch", 3, sent=True)
                sky.tick(1002, sky.work)
                sky.tick(1004, getattr(sky, seen))
                sky.command("watch", 1, now=1006, sample=getattr(sky, reading))
                if stop:
                    wake, = sky.queue.read_text().splitlines()
                    reason = "unclear" if "unreadable" in name and seen != "idle" else "stopped"
                    self.assertTrue(wake.endswith(f"skydive-{reason} dm=3 thread=1000.000003 start=998 stop={stop}"
                                                  " detected=1006"), wake)
                    continue
                self.assertFalse(sky.queue.exists())
                sky.tick(1008, sky.idle)
                sky.tick(1018, sky.idle)
                wake, = sky.queue.read_text().splitlines()
                self.assertIn("skydive-stopped dm=1 thread=1000.000001 start=1006 stop=1008", wake)

    def test_skydive_requested_watch_outlasts_a_sent_message(self):
        sky = self.skydive()
        sky.command("watch", 1)
        self.sent_message(3, thread_ts="1000.000001")
        sky.command("watch", 3, sent=True)
        sky.tick(1002, sky.idle)
        self.assertTrue(sky.tick(1012, sky.idle))
        self.assertTrue(sky.tick(1020, sky.work))
        self.assertTrue(sky.tick(1030, sky.idle))
        self.assertTrue(sky.tick(1040, sky.idle))
        first, second = sky.queue.read_text().splitlines()
        self.assertIn("skydive-stopped dm=3 thread=1000.000001 start=998", first)
        # Later work was not what message 3 asked for.
        self.assertIn("skydive-stopped dm=1 thread=1000.000001 start=1020", second)
        self.assertEqual(1, len(self.posts()))

    def test_skydive_request_keeps_the_running_job_and_stays_on(self):
        sky = self.skydive()
        self.sent_message(3)
        self.message(4, thread_ts="1000.000003")
        sky.command("watch", 3, sent=True)
        sky.tick(1002, sky.work)
        sky.command("watch", 4)
        sky.tick(1004, sky.idle)
        self.assertTrue(sky.tick(1014, sky.idle))
        self.assertIn("dm=3 thread=1000.000003 start=998", sky.queue.read_text())
        self.assertEqual(4, json.loads(sky.path.read_text())["dm"])
        self.assertEqual(1, len(self.posts()))

    def test_skydive_unconfirmed_status_is_not_posted_twice(self):
        for failure, posts in (((200, {"ok": False, "error": "internal_error"}), 1), ((429, {"ok": False}), 2)):
            with self.subTest(posts=posts):
                self.calls.clear()
                sky = self.skydive()
                sky.queue.unlink(missing_ok=True)
                self.sent_message(3)
                sky.command("watch", 3, sent=True)
                self.behaviors[1] = failure
                clock = iter(range(1002, 1100, 2))
                now = [1000]

                def step(_=None):
                    now[0] = next(clock)
                with patch.dict(sky.module["run"].__globals__, sample=lambda _: sky.work if now[0] < 1050 else sky.idle), \
                        patch("time.sleep", step), patch("time.time", lambda: now[0]):
                    sky.module["run"](sky.bridge, sky.path, None)
                self.assertEqual(posts, len(self.posts()))
                self.assertEqual(1, len(sky.queue.read_text().splitlines()))
                self.assertFalse(sky.path.exists())

    def test_skydive_requested_watch_survives_a_failed_status_message(self):
        for failure, posts in (((200, {"ok": False, "error": "internal_error"}), 1), ((429, {"ok": False}), 2)):
            for moved in (False, True):
                with self.subTest(posts=posts, moved=moved):
                    self.calls.clear()
                    self.behaviors.clear()
                    sky = self.skydive()
                    sky.path.unlink(missing_ok=True)
                    sky.queue.unlink(missing_ok=True)
                    if moved:
                        self.sent_message(3)
                        sky.command("watch", 3, sent=True)
                        sky.tick(1002, sky.work)
                    before = len(self.posts())
                    sky.command("watch", 1, now=1006, sample=sky.work, runner=False)
                    self.assertEqual((1, before), (json.loads(sky.path.read_text())["dm"], len(self.posts())))
                    self.assertEqual(sky.path, sky.started[-1])
                    self.behaviors[len(self.calls) + 1] = failure
                    clock = iter(range(1008, 1100, 2))
                    now = [1006]

                    def step(_=None):
                        now[0] = next(clock)
                    with patch.dict(sky.module["run"].__globals__, sample=lambda _: sky.work if now[0] < 1050 else sky.idle), \
                            patch("time.sleep", step), patch("time.time", lambda: now[0]):
                        with self.assertRaises(StopIteration):
                            sky.module["run"](sky.bridge, sky.path, None)
                    wake, = sky.queue.read_text().splitlines()
                    self.assertIn("skydive-stopped dm=1 thread=1000.000001 start=1006 stop=1050", wake)
                    self.assertEqual(posts, len(self.posts()) - before)

    def test_skydive_final_edit_never_holds_the_watch(self):
        sky = self.skydive()
        refused = (200, {"ok": False, "error": "message_not_found"})
        sky.command("watch", 1)
        self.behaviors[2] = refused
        sky.command("watch", 2)
        self.assertEqual(json.loads(sky.path.read_text())["dm"], 2)
        self.assertEqual(len(self.posts()), 2)
        self.behaviors[4] = refused
        sky.command("stop")
        self.assertFalse(sky.path.exists())
        sky.command("watch", 1)
        self.behaviors[6] = (429, {"ok": False})
        self.assertFalse(sky.tick(15400, sky.idle))
        self.assertFalse(sky.path.exists())
        self.assertEqual(len(self.calls), 6)

    def test_skydive_limit_waits_for_the_running_job(self):
        sky = self.skydive()
        sky.command("watch", 1)
        self.assertTrue(sky.tick(15398, sky.opening))
        self.assertTrue(sky.tick(15400, sky.opening))
        self.assertTrue(sky.tick(15402, sky.work))
        self.assertTrue(sky.tick(15500, sky.idle))
        self.assertTrue(sky.tick(15508, sky.idle))
        self.assertFalse(sky.queue.exists())
        self.assertFalse(sky.tick(15510, sky.idle))
        self.assertIn("skydive-stopped dm=1 thread=1000.000001 start=15402 stop=15500",
                      sky.queue.read_text())
        self.assertIn("Watch ended after 4 hours", self.calls[-1][1]["text"])
        self.assertFalse(sky.path.exists())

    def test_skydive_limit_applies_when_signs_stay_unclear(self):
        for job_seen in (True, False):
            with self.subTest(job_seen=job_seen):
                self.calls.clear()
                sky = self.skydive()
                sky.queue.unlink(missing_ok=True)
                sky.command("watch", 1)
                if job_seen:
                    self.assertTrue(sky.tick(1002, sky.work))
                self.assertTrue(sky.tick(15000, sky.missing))
                self.assertTrue(sky.tick(15006, sky.missing))
                self.assertFalse(sky.queue.exists())
                self.assertFalse(sky.tick(15400, sky.missing))
                self.assertFalse(sky.path.exists())
                self.assertIn("Watch ended after 4 hours", self.calls[-1][1]["text"])
                if job_seen:
                    wake, = sky.queue.read_text().splitlines()
                    self.assertIn("skydive-unclear dm=1 thread=1000.000001 "
                                  "start=1002 stop=15000 detected=15400", wake)
                else:
                    self.assertFalse(sky.queue.exists())

    def test_skydive_idle_after_unclear_signs_is_not_working(self):
        sky = self.skydive()
        sky.command("watch", 1)
        sky.tick(1002, sky.work)
        sky.tick(15380, sky.missing)
        before = len(self.calls)
        sky.tick(15386, sky.missing)
        self.assertTrue(sky.tick(15396, sky.idle))
        self.assertTrue(sky.tick(15400, sky.idle))
        self.assertFalse(sky.queue.exists())
        self.assertFalse(sky.tick(15406, sky.idle))
        self.assertEqual(sky.cards()[before:],
                         ["Skydive: Can't tell", "Skydive: Stopped (looks stopped)"])
        wake, = sky.queue.read_text().splitlines()
        self.assertIn("skydive-stopped dm=1 thread=1000.000001 "
                      "start=1002 stop=15396 detected=15406", wake)

    def test_skydive_unclear_signs_get_a_short_grace(self):
        sky = self.skydive()
        sky.command("watch", 1)
        sky.tick(1002, sky.opening)
        sky.tick(1004, sky.opening)
        sky.tick(1006, sky.work)
        for now, sample in [(1008, sky.missing), (1010, sky.double), (1012, sky.flat)]:
            sky.tick(now, sample)
        sky.tick(1013, sky.work)
        stopped = "Skydive: Stopped (looks stopped)"
        self.assertEqual(sky.cards(), [stopped, "Skydive: Working"])
        sky.tick(1020, sky.idle)
        sky.tick(1024, sky.opening)
        sky.tick(1026, sky.idle)
        sky.tick(1030, sky.idle)
        self.assertIn("start=1006 stop=1020 detected=1030", sky.queue.read_text())
        self.assertEqual(sky.cards(), [stopped, "Skydive: Working", stopped])
        for sample in (sky.flat, sky.missing, sky.double, sky.opening):
            with self.subTest(sample=sample):
                now = json.loads(sky.path.read_text())["checked"] + 2
                sky.tick(now, sky.idle)
                before = len(self.calls)
                sky.tick(now + 2, sample)
                sky.tick(now + 6, sample)
                self.assertEqual(len(self.calls), before)
                sky.tick(now + 8, sample)
                self.assertEqual(sky.cards()[before:], ["Skydive: Can't tell"])
        now += 10
        sky.tick(now, None)
        quits = sky.queue.read_text().count("skydive-quit")
        self.assertEqual(quits, 1)
        sky.tick(now + 2, sky.missing)
        sky.tick(now + 4, sky.missing)
        self.assertEqual(sky.queue.read_text().count("skydive-quit"), 1)

    def test_skydive_disables_on_generation_change(self):
        self.enable()
        self.message()
        path = self.state / "skydive.json"
        sys.path.insert(0, str(BIN))
        self.addCleanup(sys.path.remove, str(BIN))
        with patch.dict(os.environ, self.env, clear=True):
            module = runpy.run_path(str(BIN / "fm-skydive.py"))
            bridge = module["posting"].Slack(self.home)
            with patch.dict(module["command"].__globals__, sample=lambda _: None,
                            start_runner=lambda _: None):
                module["command"](bridge, SimpleNamespace(action="watch", dm=1, sent=False), None)
                module["tick"](bridge, path, json.loads(path.read_text()), None, int(time.time()))
                self.enable(generation=2)
                self.assertFalse(module["current"](bridge, path))
                self.assertFalse(path.exists())
                with self.assertRaises(module["posting"].Refusal):
                    module["command"](bridge, SimpleNamespace(action="watch", dm=1, sent=False), None)
            self.assertEqual(len(self.calls), 1)

    def test_wake_ack_leaves_unanswered_messages_visible(self):
        self.enable()
        self.drain_home()
        ts = f"{time.time() + 0.1:.6f}"
        self.message(45, state="saved", slack_ts=ts, text="please recover\n" + "x" * 200)
        self.message(46, state="read", text="Können\twir\x1bdas 🙏 verschieben?")
        self.message(47, state="refused")
        self.message(48, generation=0)
        # The sweep never retires a still-saved live record, so age alone must
        # not stop listing one.
        self.message(49, state="saved")
        expired = time.time() - 31 * 86400
        os.utime(self.state / "inbox" / "49.json", (expired, expired))
        self.message(50, state="saved", text="",
                     attachment_notices=[f"[Slack image: {self.state}/slack/images/a.png]"])

        self.shell("fm-procevent-slack.sh", "wake", "45")
        first = self.shell("fm-wake-drain.sh")
        self.assertIn("check: slack-message 45", first.stdout)
        self.assertIn("UNANSWERED SLACK DMS:", first.stdout)
        self.assertRegex(first.stdout, r'Slack DM 45 \(saved, age \d+s\): please recover x+ \[truncated\]\n')
        self.assertNotIn("x" * 200, first.stdout)
        # One readable line of owner text: no escapes, no control characters.
        line, = [row for row in first.stdout.splitlines() if row.startswith("Slack DM 46 ")]
        self.assertRegex(line, r"^Slack DM 46 \(read, age \d+s\): Können wir das 🙏 verschieben\?$")
        self.assertIn("Slack DM 49 (saved,", first.stdout)
        # An image DM reads as one, and its local path stays out of the drain.
        line, = [row for row in first.stdout.splitlines() if row.startswith("Slack DM 50 ")]
        self.assertRegex(line, r"^Slack DM 50 \(saved, age \d+s\): \[Slack attachment\]$")
        for number in (47, 48):
            self.assertNotIn(f"Slack DM {number} ", first.stdout)
        cutoff, generation = re.search(
            r"--ack-through (\d+) --recovery-generation (\S+)", first.stderr
        ).groups()
        ack = self.shell("fm-wake-drain.sh", "--ack-through", cutoff, "--recovery-generation", generation)
        self.assertNotIn("UNANSWERED SLACK DMS", ack.stdout)
        second = self.shell("fm-wake-drain.sh").stdout
        self.assertNotIn("check: slack-message 45", second)
        self.assertIn("Slack DM 45 (saved,", second)
        self.assertIn("Slack DM 46 (read,", second)
        self.assertEqual([], self.calls)
        self.shell("fm-slack.sh", "read", "45")
        # The listed read record stays recoverable in full after the turn ends.
        self.assertEqual(json.loads(self.shell("fm-slack.sh", "show", "45").stdout)["text"],
                         "please recover\n" + "x" * 200)
        self.assertIn("Slack DM 45 (read,", self.shell("fm-wake-drain.sh").stdout)

        self.marker.unlink()
        self.assertNotIn("UNANSWERED SLACK DMS", self.shell("fm-wake-drain.sh").stdout)

    def test_only_confirmed_reply_or_check_clears_a_message(self):
        self.enable()
        self.drain_home()
        for number in range(1, 6):
            self.message(number, thread_ts="999.000001")
        # The old outbox format did not name reactions.
        legacy = [
            {"kind": "reaction", "target": "msg:5", "ts": "1000.000005"},
            {"kind": "post", "target": "msg:4", "ts": "2000.000004"},
        ]
        self.outbox.write_text("".join(json.dumps(row) + "\n" for row in legacy))
        self.command("react", "1", "eyes")
        self.command("react", "1", "warning")
        # A warning clears the eyes it supersedes, so count calls rather than guess.
        self.behaviors[len(self.calls) + 1] = (503, {})
        self.command("react", "1", "check", success=False)
        self.behaviors[len(self.calls) + 1] = (503, {})
        self.command("post", "reply", "2", body="Answer", success=False)
        out = self.shell("fm-wake-drain.sh").stdout
        for number in (1, 2, 3, 5):
            self.assertIn(f"Slack DM {number} (read,", out)
        self.assertNotIn("Slack DM 4 ", out)

        self.command("react", "1", "check")
        self.behaviors[len(self.calls) + 2] = (503, {})
        self.command("post", "reply", "2", "--covers", "3", body="Answer", success=False)
        out = self.shell("fm-wake-drain.sh").stdout
        for number in (1, 2, 3, 4):
            self.assertNotIn(f"Slack DM {number} ", out)
        self.assertIn("Slack DM 5 (read,", out)

    def test_check_clears_only_a_dm_the_session_collected(self):
        self.enable()
        self.drain_home()
        self.message(11, state="saved", slack_ts=f"{time.time() + 0.1:.6f}")
        self.message(12)
        self.command("react", "11", "check")
        self.command("react", "12", "check")
        out = self.shell("fm-wake-drain.sh").stdout
        self.assertIn("Slack DM 11 (saved,", out)
        self.assertNotIn("Slack DM 12 ", out)
        self.shell("fm-slack.sh", "read", "11")
        self.assertIn("Slack DM 11 (read,", self.shell("fm-wake-drain.sh").stdout)
        self.behaviors[len(self.calls) + 1] = (200, {"ok": False, "error": "already_reacted"})
        self.command("react", "11", "check")
        self.assertNotIn("Slack DM 11 ", self.shell("fm-wake-drain.sh").stdout)

    def test_retry_does_not_turn_a_premature_check_into_an_answer(self):
        self.enable()
        self.drain_home()
        self.message(11, state="saved", slack_ts=f"{time.time() + 0.1:.6f}")
        self.behaviors[1] = (503, {})
        self.command("react", "11", "check", success=False)
        self.shell("fm-slack.sh", "read", "11")
        self.elapse_backoff()
        self.command("drain")
        self.assertIn("Slack DM 11 (read,", self.shell("fm-wake-drain.sh").stdout)

    def test_legacy_covered_receipts_distinguish_standalone_reactions(self):
        self.enable()
        self.drain_home()
        for number in range(1, 6):
            self.message(number, thread_ts="999.000001")
        self.command("post", "reply", "1", "--covers", "2,3", body="Answered three")
        self.command("react", "4", "eyes")
        # Before answer attribution, the receipt retained its primary target
        # and reaction timestamp but did not record the kind of reaction.
        legacy = []
        for line in self.outbox.read_text().splitlines():
            receipt = json.loads(line)
            legacy.append({key: value for key, value in receipt.items()
                           if key not in {"reply_to", "reaction", "checked_after_read"}})
        self.outbox.write_text("".join(json.dumps(row) + "\n" for row in legacy))
        out = self.shell("fm-wake-drain.sh").stdout
        for number in (1, 2, 3):
            self.assertNotIn(f"Slack DM {number} ", out)
        for number in (4, 5):
            self.assertIn(f"Slack DM {number} (read,", out)

    def test_an_answered_suggestion_click_leaves_the_listing(self):
        self.enable()
        self.drain_home()
        # A click's record carries the bot message that held the button, which
        # is the target fm-slack-post.py replies to and reacts on, so the
        # listing has to recognise an answer recorded against it.
        for number, text in ((21, "merge 66"), (22, "ship it")):
            self.message(number, source="button", button=["a" * 32, 0], text=text,
                         reaction_ts=f"1000.{number + 900:06d}", thread_ts=f"999.{number:06d}")
        out = self.shell("fm-wake-drain.sh").stdout
        for number in (21, 22):
            self.assertIn(f"Slack DM {number} (read,", out)
        self.command("post", "reply", "21", body="Merged.")
        self.command("react", "22", "check")
        out = self.shell("fm-wake-drain.sh").stdout
        for number in (21, 22):
            self.assertNotIn(f"Slack DM {number} ", out)

    def test_a_refused_click_explanation_leaves_a_live_click_listed(self):
        self.enable()
        self.drain_home()
        # Every click on one offer is replied to on the same bot message, so an
        # explanation posted for a refused click answers no other click.
        for number, state in ((31, "refused"), (32, "read")):
            self.message(number, source="button", button=["a" * 32, 0], text="merge 66",
                         reaction_ts="1000.000900", thread_ts="999.000031", state=state,
                         refuse_reason="no-session" if state == "refused" else None)
        self.command("post", "reply", "31", body="No Firstmate session is running.")
        self.assertIn("Slack DM 32 (read,", self.shell("fm-wake-drain.sh").stdout)
        self.command("post", "reply", "32", body="Merged.")
        self.assertNotIn("Slack DM 32 ", self.shell("fm-wake-drain.sh").stdout)

    def test_a_reply_waiting_on_retry_is_marked_in_the_listing(self):
        self.enable()
        self.drain_home()
        self.message(13, thread_ts="999.000013")
        self.behaviors[1] = (503, {})
        self.command("post", "reply", "13", body="Answer", success=False)
        self.assertRegex(self.shell("fm-wake-drain.sh").stdout,
                         r"Slack DM 13 \(read, reply queued, age \d+s\)")
        self.elapse_backoff()
        self.command("drain")
        self.assertNotIn("Slack DM 13 ", self.shell("fm-wake-drain.sh").stdout)

    def test_task_update_answers_the_dm_it_is_bound_to(self):
        self.enable()
        self.drain_home()
        self.message(7, thread_ts="999.000007")
        self.message(8, thread_ts="999.000008")
        self.command("post", "update", "task:T", "--from", "7", body="on it")
        self.command("post", "update", "task:T", "--from", "8", body="more")
        out = self.shell("fm-wake-drain.sh").stdout
        self.assertEqual([post.get("thread_ts") for post in self.posts()],
                         ["999.000007", "999.000007"])
        self.assertNotIn("Slack DM 7 ", out)
        self.assertIn("Slack DM 8 (read,", out)
        # A bound key keeps posting whatever became of the origin record.
        self.message(9, generation=0, thread_ts="999.000009")
        self.command("post", "update", "task:T", "--from", "9", body="stale")
        (self.state / "inbox" / "7.json").unlink()
        self.command("post", "update", "task:T", "--from", "7", body="gone")
        self.assertEqual([post.get("thread_ts") for post in self.posts()], ["999.000007"] * 4)
        # Binding a new key still needs a collected message of this generation.
        self.command("post", "update", "task:U", "--from", "9", body="no", success=False)
        self.assertEqual(len(self.posts()), 4)

    def test_unanswered_section_is_bounded_with_an_omission_line(self):
        self.enable()
        self.drain_home()
        for number in range(1, 26):
            self.message(number, state="saved", text="grüße " * 80)
        out = self.shell("fm-wake-drain.sh").stdout
        listed = [line for line in out.splitlines() if line.startswith("Slack DM ")]
        # A cut owner line stays valid readable text, never a split character.
        self.assertTrue(all(len(line.encode()) <= 219 and line.endswith(" [truncated]")
                            for line in listed))
        self.assertNotIn("\ufffd", out)
        self.assertIn(f"UNANSWERED SLACK DMS: {25 - len(listed)} more omitted (byte cap)", out)
        # Oldest first, so overflow drops the newest and the next drain lists it.
        numbers = [int(line.split()[2]) for line in listed]
        self.assertEqual(numbers, sorted(numbers))
        self.assertEqual(numbers[0], 1)
        self.assertLess(len(numbers), 25)
        self.assertGreater(len(numbers), 0)

    def test_byte_cap_omits_a_contiguous_newest_suffix(self):
        self.enable()
        self.drain_home()
        # Mixed lengths: a short newer entry must not slip past the cap after a
        # longer older one was already refused, or the session would handle a
        # correction before the turn it corrects.
        for number in range(1, 19):
            self.message(number, state="saved", text="grüße " * 80)
        for number in range(19, 22):
            self.message(number, state="saved", text="short")
        out = self.shell("fm-wake-drain.sh").stdout
        listed = [int(line.split()[2]) for line in out.splitlines()
                  if line.startswith("Slack DM ")]
        self.assertEqual(listed, list(range(1, len(listed) + 1)))
        self.assertLess(len(listed), 21)
        self.assertIn(f"UNANSWERED SLACK DMS: {21 - len(listed)} more omitted (byte cap)", out)

    def test_unanswered_entries_are_listed_oldest_first(self):
        self.enable()
        self.drain_home()
        self.message(4, state="saved", text="do X")
        self.message(5, state="saved", text="actually, do Y")
        # Reconnect recovery admits a page of history newest first, so the
        # admission number can invert send order.
        self.message(10, state="saved", slack_ts="1000.000030", text="actually, do W")
        self.message(11, state="saved", slack_ts="1000.000020", text="do W")
        # A suggestion click reacts on the much older bot message that carried
        # the button; the click's own send time is what orders it.
        self.message(12, state="saved", slack_ts="1000.000040",
                     reaction_ts="1000.000010", text="hold off")
        out = self.shell("fm-wake-drain.sh").stdout
        listed = [line for line in out.splitlines() if line.startswith("Slack DM ")]
        self.assertEqual([int(line.split()[2]) for line in listed], [4, 5, 11, 10, 12])
        self.assertIn("UNANSWERED SLACK DMS: handle oldest first", out)

    def context_epoch(self):
        path = self.state / "claude-context.epoch"
        return path.read_text().strip() if path.exists() else ""

    def sample_context(self, percent, session="session-a", epoch=None):
        epoch = self.context_epoch() if epoch is None else epoch
        self.command("context-sample", "--epoch", epoch, str(self.home), body=json.dumps({
            "session_id": session, "context_window": {"used_percentage": percent},
        }))

    def test_context_crossings_stay_standalone_and_rearm_after_compaction(self):
        self.enable()
        self.sample_context(None)
        self.sample_context(89.9)
        self.sample_context(95)
        self.sample_context(94.9)
        with ThreadPoolExecutor(max_workers=6) as pool:
            list(pool.map(self.sample_context, [99] * 6))
        self.assertEqual(self.posts(), [])
        self.command("drain")
        self.command("drain")
        self.assertEqual([p["text"] for p in self.posts()], [
            f"Context is at {mark}%. Good time to !stow." for mark in (95, 99)
        ])
        self.assertTrue(all(p["channel"] == "DTEST" and "thread_ts" not in p for p in self.posts()))
        self.assertFalse((self.state / "threads.json").exists())
        self.assertEqual(self.reactions(), [])
        self.command("context-reset", str(self.home), body=json.dumps({
            "session_id": "other-session", "hook_event_name": "PostCompact",
        }))
        self.sample_context(99)
        self.command("drain")
        self.assertEqual(len(self.posts()), 2)
        self.command("context-reset", str(self.home), body=json.dumps({
            "session_id": "session-a", "hook_event_name": "PostCompact",
            "compact_summary": "keep this out of the record",
        }))
        self.sample_context(25)
        settled = (self.state / "claude-context.json").stat().st_ino
        self.sample_context(26)
        self.sample_context(89.9)
        self.assertEqual((self.state / "claude-context.json").stat().st_ino, settled)
        self.sample_context(91)
        self.command("context-reset", str(self.home), body=json.dumps({
            "session_id": "session-a", "hook_event_name": "PostCompact",
        }))
        self.command("drain")
        self.assertEqual(len(self.posts()), 2)
        self.sample_context(90, session="session-b")
        self.command("drain")
        self.assertEqual([p["text"] for p in self.posts()[2:]],
                         ["Context is at 90%. Good time to !stow."])
        record = json.loads((self.state / "claude-context.json").read_text())
        self.assertEqual(record, {"session_id": "session-b", "fired": [90], "pending": {}})

    def test_context_compaction_fences_a_stale_sample_before_rearming(self):
        self.enable()
        self.sample_context(95)
        self.command("drain")
        self.assertEqual([p["text"] for p in self.posts()],
                         ["Context is at 95%. Good time to !stow."])
        in_flight = self.context_epoch()
        self.command("context-reset", str(self.home), body=json.dumps({
            "session_id": "session-a", "hook_event_name": "PostCompact",
        }))
        self.sample_context(99, epoch=in_flight)
        self.command("drain")
        self.assertEqual(len(self.posts()), 1)
        self.assertEqual(json.loads((self.state / "claude-context.json").read_text()),
                         {"session_id": "session-a", "fired": [], "pending": {}})
        self.sample_context(91)
        self.command("drain")
        self.assertEqual([p["text"] for p in self.posts()[1:]],
                         ["Context is at 90%. Good time to !stow."])
        self.assertEqual(json.loads((self.state / "claude-context.json").read_text()),
                         {"session_id": "session-a", "fired": [90], "pending": {}})
        in_flight = self.context_epoch()
        self.command("context-reset", str(self.home), body=json.dumps({
            "session_id": "session-b", "hook_event_name": "PostCompact",
        }))
        self.sample_context(99, epoch=in_flight)
        self.command("drain")
        self.assertEqual(len(self.posts()), 2)

    def test_context_compaction_fences_a_sample_older_than_the_first_record(self):
        self.enable()
        in_flight = self.context_epoch()
        self.command("context-reset", str(self.home), body=json.dumps({
            "session_id": "session-a", "hook_event_name": "PostCompact",
        }))
        self.assertFalse((self.state / "claude-context.json").exists())
        self.sample_context(99, epoch=in_flight)
        self.command("drain")
        self.assertEqual(self.posts(), [])
        self.assertFalse((self.state / "claude-context.json").exists())
        self.sample_context(99)
        self.command("drain")
        self.assertEqual([p["text"] for p in self.posts()],
                         ["Context is at 99%. Good time to !stow."])

    def test_context_config_disable_and_retry_use_the_existing_outbox(self):
        self.sample_context(99)
        self.assertFalse(self.state.exists())
        self.enable()
        config = self.config / "slack-context-watermarks.json"
        config.write_text("[]")
        self.sample_context(98)
        self.command("drain")
        self.assertEqual(self.posts(), [])
        config.write_text("[true, 80]")
        self.sample_context(85)
        self.command("drain")
        self.assertEqual(self.posts(), [])
        config.write_text("[85, 80, 85]")
        self.sample_context(85)
        self.marker.unlink()
        self.sample_context(100)
        self.command("drain")
        self.enable(generation=2)
        self.command("drain")
        self.assertEqual([p["text"] for p in self.posts()],
                         ["Context is at 85%. Good time to !stow."])
        self.sample_context(85)
        self.command("drain")
        self.assertEqual(len(self.posts()), 1)
        self.sample_context(80, session="session-b")
        self.behaviors[len(self.calls) + 1] = (429, {"ok": False, "error": "ratelimited"})
        self.command("drain", success=False)
        self.elapse_backoff()
        self.sample_context(84, session="session-b")
        self.command("drain")
        self.command("drain")
        self.assertEqual([p["text"] for p in self.posts()], [
            "Context is at 85%. Good time to !stow.",
            "Context is at 80%. Good time to !stow.",
            "Context is at 80%. Good time to !stow.",
        ])
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_context_wrapper_preserves_chain_and_requires_local_lock_owner(self):
        self.enable()
        subprocess.run(["git", "init", "-q", str(self.home)], env=self.env, check=True)
        (self.home / "AGENTS.md").touch()
        (self.home / "bin").mkdir()
        for harness in ("claude", "pi"):
            (self.home / harness).symlink_to(shutil.which("bash"))
        raw = b'{"session_id":"s","context_window":{"used_percentage":90}}\n\n'
        chain = [WRAPPER, "--", "bash", "-c", 'cat; printf "kept" >&2; exit 17']

        def wrap(command):
            result = subprocess.run(command, env=self.env, input=raw, capture_output=True, timeout=15)
            self.assertEqual((result.returncode, result.stdout, result.stderr), (17, raw, b"kept"))

        def as_harness(harness):
            wrap([str(self.home / harness), "-c",
                  'printf "%s\\n" "$$" > "$FM_HOME/state/.lock"; "$@"; exit $?',
                  "fixture", *chain])

        wrap(chain)
        self.assertFalse((self.state / "claude-context.json").exists())
        as_harness("pi")
        self.assertFalse((self.state / "claude-context.json").exists())
        as_harness("claude")
        self.assertTrue((self.state / "claude-context.json").exists())
        (self.state / "claude-context.json").unlink()
        (self.home / ".fm-secondmate-home").write_text("mate\n")
        as_harness("claude")
        self.assertFalse((self.state / "claude-context.json").exists())
        self.marker.unlink()
        wrap(chain)
        self.assertFalse((self.state / "claude-context.json").exists())

    def elapse_backoff(self):
        queued, = self.spool.iterdir()
        job = json.loads(queued.read_text())
        self.assertGreater(job["not_before"], time.time())
        job["not_before"] = 0
        queued.write_text(json.dumps(job))
        return job

    def test_off_and_secondmate_leave_state_untouched(self):
        self.command("drain")
        self.command("bearings")
        self.command("post", "update", "task:t", body="text", success=False)
        self.command("react", "1", "eyes", success=False)
        self.command("mirror", "on", success=False)
        self.command("ask", "open", "decision:example", body="Review the result")
        self.assertEqual(list(self.home.iterdir()), [])
        self.enable()
        (self.home / ".fm-secondmate-home").write_text("mate\n")
        self.command("drain", success=False)
        self.command("bearings", success=False)
        self.command("post", "update", "decision:d", body="text", success=False)
        self.assertFalse(self.spool.exists())
        self.assertEqual(self.calls, [])

    def test_suggestions_attach_to_final_part_with_a_text_fallback(self):
        self.enable()
        self.message(thread_ts="999.000001")
        self.command("post", "reply", "1", "--suggest-reply", "merge 66",
                     "--suggest-reply", "approve r2", "--confirm-reply", "pay invoice 7",
                     body="x" * 3500 + "\nReply in this thread.")
        first, last = self.posts()
        self.assertNotIn("blocks", first)
        section, actions = last["blocks"]
        self.assertEqual(section["text"]["text"], last["text"])
        self.assertEqual(first["text"] + last["text"], "x" * 3500 + "\nReply in this thread.")
        self.assertEqual(last["thread_ts"], "999.000001")
        buttons = actions["elements"]
        self.assertEqual([item["text"]["text"] for item in buttons],
                         ["merge 66", "approve r2", "pay invoice 7"])
        # A merge and a review approval stay one click; only the caller's own
        # --confirm-reply wording asks the owner to confirm.
        for button in buttons[:2]:
            self.assertNotIn("confirm", button)
        self.assertEqual(buttons[2]["confirm"]["title"]["text"], "Are you sure?")
        self.assertEqual(buttons[2]["confirm"]["text"], buttons[2]["text"])
        self.assertEqual(self.reactions()[0]["name"], "white_check_mark")

    def test_late_button_updates_cannot_reopen_a_spent_offer(self):
        self.enable()
        self.command("post", "update", "decision:test", "--suggest-reply", "yes",
                     "--suggest-reply", "no", body="Choose.")
        offer, = (self.state / "suggested-replies").glob("*.json")
        receipt = json.loads(offer.read_text())
        def stage(number, state):
            self.message(number, source="button", state=state, button=[offer.stem, number - 1],
                         reaction_ts=receipt["ts"], slack_ts=f"{time.time():.6f}")
            job = {"button_record": number, "button_state": state, "target": f"button:{number}",
                   "channel": "DTEST", "generation": 1, "pairing": receipt["pairing"]}
            (self.spool / f"button-{number:024d}-{state}.json").write_text(json.dumps(job))

        stage(1, "saved")
        self.command("drain")
        stage(1, "refused")
        self.behaviors[len(self.calls) + 1] = (500, {})
        self.command("drain", success=False)
        stage(2, "read")
        self.command("drain")
        delayed, = self.spool.iterdir()
        job = json.loads(delayed.read_text())
        job["not_before"] = 0
        delayed.write_text(json.dumps(job))
        self.command("drain")
        updates = [payload for path, payload, _ in self.calls if path == "/api/chat.update"]
        self.assertEqual(len(updates), 3)
        self.assertEqual(updates[0]["blocks"][-1]["elements"][0]["text"], "yes — clicked")
        self.assertEqual(updates[1]["blocks"][-1]["type"], "actions")
        self.assertEqual(updates[2]["blocks"][-1]["elements"][0]["text"], "✅ no — sent by you")
        self.assertFalse(list(self.spool.iterdir()))

    def test_unusable_suggestions_are_refused_before_posting(self):
        self.enable()
        for text in ("", " \n ", "a" * 76, "merge\n66"):
            rejected = self.command("post", "update", "decision:test", "--suggest-reply", text,
                                    body="update", success=False)
            self.assertIn("must be one printable line", rejected.stderr)
        repeated = self.command("post", "update", "decision:test", "--suggest-reply", "merge 66",
                                "--confirm-reply", "merge 66", body="update", success=False)
        self.assertIn("must be distinct", repeated.stderr)
        self.assertEqual(self.calls, [])

    def test_reply_uses_parent_and_only_answer_reacts_to_original(self):
        self.enable()
        self.message(thread_ts="999.000001")
        self.command("react", "1", "eyes")
        self.command("post", "reply", "1", body=(
            "## Finished\n**Ready** for [review](https://example.test/pr/42?x=1&y=2).\n"
            "- `--flag user_name`\n- <@UOTHER> & text\n"
            "```sh\necho '**literal**'\n```\n"
        ))
        self.assertEqual([path for path, _, _ in self.calls],
                         ["/api/reactions.add", "/api/chat.postMessage",
                          "/api/reactions.add", "/api/reactions.remove", "/api/reactions.remove"])
        post, = self.posts()
        self.assertEqual(post["channel"], "DTEST")
        self.assertEqual(post["thread_ts"], "999.000001")
        self.assertEqual(post["text"], (
            "*Finished*\n*Ready* for <https://example.test/pr/42?x=1&amp;y=2|review>.\n"
            "- `--flag user_name`\n- &lt;@UOTHER&gt; &amp; text\n"
            "```\necho '**literal**'\n```\n"
        ))
        for flag in ("unfurl_links", "unfurl_media", "link_names"):
            self.assertIs(post[flag], False)
        self.assertNotIn("username", post)
        self.assertTrue(all(auth == "Bearer xoxb-fixture" for _, _, auth in self.calls))
        self.assertEqual([(r["name"], r["timestamp"]) for r in self.reactions()],
                         [("eyes", "1000.000001"), ("white_check_mark", "1000.000001")])
        self.assertEqual([item["name"] for item in self.removed_reactions()], ["eyes", "warning"])
        self.assertTrue(all(item["timestamp"] == "1000.000001" for item in self.removed_reactions()))
        self.assertFalse((self.state / "threads.json").exists())
        logs = [json.loads(line) for line in self.outbox.read_text().splitlines()]
        self.assertEqual([record["kind"] for record in logs], ["reaction", "post", "reaction"])
        self.assertEqual([record["target"] for record in logs], ["msg:1"] * 3)
        self.assertNotIn("Ready", self.outbox.read_text())
        self.assertEqual(stat.S_IMODE(self.outbox.stat().st_mode), 0o600)

    def test_removal_waits_for_confirmed_check_and_never_retries(self):
        self.enable()
        removal_responses = [
            (200, {"ok": False, "error": "no_reaction"}),
            (200, {"ok": False, "error": "missing_scope"}),
            (429, {}),
        ]
        for n, removal_response in enumerate(removal_responses, start=1):
            with self.subTest(removal_response=removal_response):
                self.calls.clear()
                self.behaviors = {
                    2: (503, {}),
                    3: (200, {"ok": False, "error": "already_reacted"}),
                    4: removal_response,
                }
                self.message(n)
                self.command("post", "reply", str(n), body="Answered", success=False)
                self.assertEqual([path for path, _, _ in self.calls],
                                 ["/api/chat.postMessage", "/api/reactions.add"])
                self.elapse_backoff()
                result = self.command("drain")
                self.assertEqual(result.stderr, "")
                self.assertEqual(list(self.spool.iterdir()), [])
                self.command("drain")
                self.assertEqual([path for path, _, _ in self.calls], [
                    "/api/chat.postMessage", "/api/reactions.add",
                    "/api/reactions.add", "/api/reactions.remove", "/api/reactions.remove",
                ])
                self.assertEqual(self.command("status").stdout, "")

    def test_confirmed_check_cancels_a_queued_eyes_add(self):
        self.enable()
        self.message()
        self.behaviors[1] = (503, {})
        self.command("react", "1", "eyes", success=False)
        self.assertEqual(len(list(self.spool.iterdir())), 1)
        self.command("post", "reply", "1", body="Answered")
        self.assertEqual(list(self.spool.iterdir()), [])
        self.command("drain")
        self.assertEqual([path for path, _, _ in self.calls], [
            "/api/reactions.add", "/api/chat.postMessage",
            "/api/reactions.add", "/api/reactions.remove", "/api/reactions.remove",
        ])
        self.assertEqual([r["name"] for r in self.reactions()],
                         ["eyes", "white_check_mark"])
        self.assertEqual([item["name"] for item in self.removed_reactions()], ["eyes", "warning"])

    def test_reply_covers_other_messages_and_retries_only_unconfirmed_checks(self):
        self.enable()
        self.drain_home()
        self.message(thread_ts="999.000001")
        self.message(2, thread_ts="999.000001")
        self.message(3, thread_ts="999.000001")
        self.behaviors.update({1: (503, {}), 7: (429, {}), 9: (503, {})})
        self.command("react", "2", "eyes", success=False)
        result = self.command("post", "reply", "1", "--covers", "2,3,2,1",
                              body="Answered all three", success=False)
        self.assertIn("http_503; queued for retry", result.stderr)
        self.elapse_backoff()
        self.command("drain")
        self.command("drain")
        post, = self.posts()
        self.assertEqual(post["thread_ts"], "999.000001")
        self.assertEqual(post["text"], "Answered all three")
        self.assertFalse(any(path in {"/api/chat.getPermalink", "/api/chat.update"}
                             for path, _, _ in self.calls))
        self.assertEqual(
            [(path.rsplit(".", 1)[-1], payload["name"], payload["timestamp"])
             for path, payload, _ in self.calls if path.startswith("/api/reactions.")],
            [
                ("add", "eyes", "1000.000002"),
                ("add", "white_check_mark", "1000.000001"),
                ("remove", "eyes", "1000.000001"),
                ("remove", "warning", "1000.000001"),
                ("add", "white_check_mark", "1000.000002"),
                ("remove", "eyes", "1000.000002"),
                ("remove", "warning", "1000.000002"),
                ("add", "white_check_mark", "1000.000003"),
                ("add", "white_check_mark", "1000.000003"),
                ("remove", "eyes", "1000.000003"),
                ("remove", "warning", "1000.000003"),
            ],
        )
        self.assertEqual(list(self.spool.iterdir()), [])
        self.assertNotIn("UNANSWERED SLACK DMS", self.shell("fm-wake-drain.sh").stdout)

    def test_cross_thread_reply_links_confirmed_copies_and_retries_unconfirmed_thread(self):
        self.enable()
        self.drain_home()
        self.message(1, thread_ts="999.000001")
        self.message(2, thread_ts="999.000002")
        self.message(3, thread_ts="999.000001")
        self.message(4, thread_ts="999.000003")
        self.behaviors[8] = (503, {})
        self.command("post", "reply", "1", "--covers", "2,3,4,2", body="Shared answer", success=False)
        # An unconfirmed copy stops neither the later threads nor the reaction
        # swap of every thread whose own reply is already confirmed.
        self.assertEqual([p["thread_ts"] for p in self.posts()],
                         ["999.000001", "999.000002", "999.000003"])
        self.assertEqual({p["timestamp"] for p in self.reactions()},
                         {"1000.000001", "1000.000003", "1000.000004"})
        unanswered = self.shell("fm-slack.sh", "unanswered").stdout
        for number in (1, 3, 4):
            self.assertNotIn(f"Slack DM {number} ", unanswered)
        self.assertIn("Slack DM 2 (read, reply queued,", unanswered)
        self.elapse_backoff()
        # Fail the second link update after every copy has posted and reacted.
        # The retry must preserve the first update and avoid reposting any copy,
        # and the reaction swap must already stand on every covered message.
        self.behaviors[len(self.calls) + 9] = (503, {})
        self.command("drain", success=False)
        self.assertEqual([p["thread_ts"] for p in self.posts()],
                         ["999.000001", "999.000002", "999.000003", "999.000002"])
        self.assertEqual({p["timestamp"] for p in self.reactions()},
                         {f"1000.{number:06d}" for number in range(1, 5)})
        self.assertEqual(self.shell("fm-slack.sh", "unanswered").stdout, "")
        self.elapse_backoff()
        self.command("drain")
        self.assertEqual(len(self.posts()), 4)
        updates = [payload for path, payload, _ in self.calls if path == "/api/chat.update"]
        self.assertEqual([p["ts"] for p in updates],
                         ["2000.000001", "2000.000013", "2000.000009", "2000.000013"])
        for update in updates:
            self.assertTrue(update["text"].startswith("Shared answer\n\nAlso posted in "))
            for timestamp in ("2000.000001", "2000.000013", "2000.000009"):
                link = f"https://test.slack.com/archives/DTEST/p{timestamp.replace('.', '')}"
                self.assertEqual(link in update["text"], timestamp != update["ts"])
        self.assertEqual({p["timestamp"] for p in self.reactions()},
                         {f"1000.{number:06d}" for number in range(1, 5)})
        self.assertEqual(len(self.reactions()), 4)
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_cross_thread_reply_posts_every_thread_when_a_reaction_fails(self):
        self.enable()
        self.drain_home()
        self.message(1, thread_ts="999.000001")
        self.message(2, thread_ts="999.000002")
        self.behaviors[2] = (503, {})
        self.command("post", "reply", "1", "--covers", "2", body="Shared answer", success=False)
        self.assertEqual([p["thread_ts"] for p in self.posts()], ["999.000001", "999.000002"])
        self.assertEqual([p["timestamp"] for p in self.reactions()], ["1000.000001", "1000.000002"])
        self.assertEqual(self.shell("fm-slack.sh", "unanswered").stdout, "")
        self.elapse_backoff()
        self.command("drain")
        self.assertEqual(len(self.posts()), 2)
        self.assertEqual([p["timestamp"] for p in self.reactions()],
                         ["1000.000001", "1000.000002", "1000.000001"])
        self.assertEqual(len([payload for path, payload, _ in self.calls
                              if path == "/api/chat.update"]), 2)
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_cross_thread_links_land_while_a_reaction_keeps_failing(self):
        self.enable()
        self.drain_home()
        self.message(1, thread_ts="999.000001")
        self.message(2, thread_ts="999.000002")
        self.behaviors.update({number: (200, {"ok": False, "error": "message_not_found"})
                               for number in (2, 11)})
        self.command("post", "reply", "1", "--covers", "2", body="Shared answer", success=False)
        # A reaction nothing can confirm must not withhold the cross-thread links.
        updates = [payload for path, payload, _ in self.calls if path == "/api/chat.update"]
        self.assertEqual([p["ts"] for p in updates], ["2000.000001", "2000.000003"])
        for update in updates:
            self.assertTrue(update["text"].startswith("Shared answer\n\nAlso posted in "))
        self.assertEqual(self.shell("fm-slack.sh", "unanswered").stdout, "")
        self.elapse_backoff()
        self.command("drain", success=False)
        self.assertEqual(len([p for path, p, _ in self.calls if path == "/api/chat.update"]), 2)
        self.assertEqual(len(self.posts()), 2)
        self.assertTrue(list(self.spool.iterdir()))

    def test_cross_thread_note_keeps_every_link_within_the_message_budget(self):
        self.enable()
        self.drain_home()
        for number in range(1, 13):
            self.message(number)
        self.command("post", "reply", "1", "--covers", ",".join(str(n) for n in range(2, 13)),
                     body="lorem ipsum dolor " * 194)
        threads = {}
        for index, (path, payload, _) in enumerate(self.calls, 1):
            self.assertLessEqual(len(payload.get("text", "")), 3900)
            if path == "/api/chat.postMessage":
                threads.setdefault(payload["thread_ts"], []).append((f"2000.{index:06d}",
                                                                     payload["text"]))
        self.assertEqual(len(threads), 12)
        permalinks = {thread: f"https://test.slack.com/archives/DTEST/p{sent[0][0].replace('.', '')}"
                      for thread, sent in threads.items()}
        for thread, sent in threads.items():
            # The reply itself has no room for the note, so it continues in the thread.
            self.assertEqual(len(sent), 2)
            for other, link in permalinks.items():
                self.assertEqual(link in sent[1][1], other != thread)
        self.assertFalse([path for path, _, _ in self.calls if path == "/api/chat.update"])
        self.assertEqual(self.shell("fm-slack.sh", "unanswered").stdout, "")
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_cross_thread_reply_links_the_confirmed_final_part_of_a_multipart_copy(self):
        self.enable()
        self.drain_home()
        self.message(1, thread_ts="999.000001")
        self.message(2, thread_ts="999.000002")
        self.behaviors[2] = (503, {})
        self.command("post", "reply", "1", "--covers", "2",
                     body="lorem ipsum dolor " * 300, success=False)
        # Nothing may be linked while a copy still owes a part of its reply.
        self.assertFalse([path for path, _, _ in self.calls
                          if path in {"/api/chat.getPermalink", "/api/chat.update"}])
        self.elapse_backoff()
        self.command("drain")
        posted = {}
        for index, (path, payload, _) in enumerate(self.calls, 1):
            if path == "/api/chat.postMessage":
                posted.setdefault(payload["thread_ts"], []).append((f"2000.{index:06d}",
                                                                    payload["text"]))
        finals = {thread: sent[-1] for thread, sent in posted.items()}
        self.assertEqual([parameters["message_ts"][0] for path, parameters, _ in self.calls
                          if path == "/api/chat.getPermalink"],
                         [finals["999.000001"][0], finals["999.000002"][0]])
        updates = [payload for path, payload, _ in self.calls if path == "/api/chat.update"]
        self.assertEqual([p["ts"] for p in updates],
                         [finals["999.000001"][0], finals["999.000002"][0]])
        for update, thread in zip(updates, ("999.000001", "999.000002")):
            self.assertTrue(update["text"].startswith(finals[thread][1] + "\n\nAlso posted in "))
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_cross_thread_links_reach_later_copies_when_a_middle_update_fails(self):
        self.enable()
        self.drain_home()
        for number in range(1, 4):
            self.message(number)
        self.behaviors.update({number: (200, {"ok": False, "error": "message_not_found"})
                               for number in (17, 19)})
        self.command("post", "reply", "1", "--covers", "2,3", body="Shared answer", success=False)
        # The copy that cannot be updated must not cost the later copies their note.
        updates = [payload for path, payload, _ in self.calls if path == "/api/chat.update"]
        self.assertEqual([p["ts"] for p in updates],
                         ["2000.000001", "2000.000005", "2000.000009"])
        for update in (updates[0], updates[2]):
            self.assertTrue(update["text"].startswith("Shared answer\n\nAlso posted in "))
            self.assertEqual(update["text"].count("https://test.slack.com/archives/DTEST/p"), 2)
        self.elapse_backoff()
        self.command("drain", success=False)
        self.assertEqual([p["ts"] for path, p, _ in self.calls if path == "/api/chat.update"][-1],
                         "2000.000005")
        self.assertEqual(len([p for path, p, _ in self.calls if path == "/api/chat.update"]), 4)
        self.assertTrue(list(self.spool.iterdir()))

    def test_cross_thread_note_splits_into_parts_and_resumes_without_duplicates(self):
        self.enable()
        self.drain_home()
        for number in range(1, 46):
            self.message(number)
        self.behaviors[227] = (503, {})
        self.command("post", "reply", "1", "--covers", ",".join(str(n) for n in range(2, 46)),
                     body="Shared answer", success=False)
        self.elapse_backoff()
        self.command("drain")
        posted = []
        for index, (path, payload, _) in enumerate(self.calls, 1):
            self.assertLessEqual(len(payload.get("text", "")), 3900)
            if path == "/api/chat.postMessage":
                posted.append((f"2000.{index:06d}", payload))
        replies = {}
        for ts, payload in posted:
            replies.setdefault(payload["thread_ts"], ts)
        self.assertEqual(len(replies), 45)
        thread = posted[0][1]["thread_ts"]
        carried = [payload["text"] for ts, payload in posted
                   if payload["thread_ts"] == thread and ts != replies[thread]]
        # One note too long for a single message, resumed at the part that failed.
        self.assertEqual(len(carried), 3)
        self.assertEqual(carried.count(carried[0]), 1)
        self.assertEqual(carried.count(carried[1]), 2)
        for other, ts in replies.items():
            link = f"https://test.slack.com/archives/DTEST/p{ts.replace('.', '')}"
            self.assertEqual(link in "".join(carried), other != thread)
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_cross_thread_reply_offers_one_actionable_button_group(self):
        self.enable()
        self.drain_home()
        self.message(1)
        self.message(2)
        self.command("post", "reply", "1", "--covers", "2", "--confirm-reply", "pay invoice 7",
                     body="Reply pay invoice 7 to send")
        primary, secondary = self.posts()
        self.assertEqual(primary["blocks"][-1]["elements"][0]["confirm"]["title"]["text"], "Are you sure?")
        self.assertNotIn("blocks", secondary)
        updates = [payload for path, payload, _ in self.calls if path == "/api/chat.update"]
        self.assertEqual(len(updates), 2)
        self.assertEqual(updates[0]["blocks"][-1]["type"], "actions")
        self.assertEqual(updates[0]["blocks"][-2]["type"], "context")
        self.assertNotIn("blocks", updates[1])
        # Simulate the accepted owner's click record produced by Socket Mode.
        # Collection must update the original message even before any answer
        # is posted to that click, retaining the cross-thread links.
        button = primary["blocks"][-1]["elements"][0]
        offer_id, index = button["value"].split(":")
        self.message(3, source="button", button=[offer_id, int(index)],
                     text="pay invoice 7", reaction_ts=updates[0]["ts"],
                     thread_ts=primary["thread_ts"], state="saved", slack_ts=f"{time.time():.6f}")
        self.shell("fm-slack.sh", "read", "3")
        self.command("drain")
        updated = [payload for path, payload, _ in self.calls if path == "/api/chat.update"][-1]
        self.assertEqual(updated["ts"], updates[0]["ts"])
        self.assertEqual([block["type"] for block in updated["blocks"]], ["section", "context", "context"])
        self.assertEqual(updated["blocks"][1], updates[0]["blocks"][1])
        self.assertEqual(updated["blocks"][-1]["elements"][0]["text"], "✅ pay invoice 7 — sent by you")
        self.assertEqual(updated["text"], updates[0]["text"])
        self.assertEqual(len(self.posts()), 2)
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_invalid_covered_messages_are_refused_before_posting(self):
        self.enable()
        self.message()
        self.message(2, state="refused")
        self.message(3, generation=0)
        self.message(4, user="UOTHER")
        self.message(5, channel="DOTHER")
        self.message(7, state="saved")
        for primary, covers in (("1", "2"), ("1", "3"), ("1", "4"), ("1", "5"),
                                ("1", "6"), ("1", "7"), ("7", "1"), ("1", "1,"),
                                ("2", "1")):
            with self.subTest(primary=primary, covers=covers):
                self.command("post", "reply", primary, "--covers", covers,
                             body="Do not post", success=False)
        self.assertEqual(self.calls, [])
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_truncated_api_response_is_queued_not_crashed(self):
        self.enable()
        self.message()
        self.behaviors[1] = (200, TRUNCATED)
        result = self.command("post", "reply", "1", body="Answered", success=False)
        self.assertEqual(result.stderr,
                         "fm-slack-post: unconfirmed_response; queued for retry\n")
        self.elapse_backoff()
        self.command("drain")
        self.assertEqual([p["text"] for p in self.posts()[1:]], ["Answered"])
        self.assertEqual([r["name"] for r in self.reactions()], ["white_check_mark"])
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_refused_reply_and_duplicate_eyes(self):
        self.enable()
        self.message(state="refused", refuse_reason="no-session")
        self.behaviors[1] = (200, {"ok": False, "error": "already_reacted"})
        self.command("react", "1", "eyes")
        self.command("post", "reply", "1", "--notice", body="No Firstmate session is running. Send it again.")
        self.command("react", "1", "warning")
        self.assertEqual([r["name"] for r in self.reactions()], ["eyes", "warning"])
        self.assertEqual([item["name"] for item in self.removed_reactions()], ["eyes"],
                         "a refused turn stops wearing the acceptance mark")
        self.assertEqual(len(self.calls), 4)
        self.assertEqual(self.posts()[0]["thread_ts"], "1000.000001")
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_answer_and_manual_repair_both_clear_refusal_warning(self):
        self.enable()
        self.message(80, state="refused", refuse_reason="unreachable")
        self.behaviors[1] = (503, {})
        self.command("react", "80", "warning", success=False)
        self.command("post", "reply", "80", body="Answered")
        self.assertEqual([item["name"] for item in self.removed_reactions()], ["eyes", "warning"])
        self.assertEqual(list(self.spool.iterdir()), [])
        self.command("react", "80", "check")
        self.assertEqual([item["name"] for item in self.reactions()],
                         ["warning", "white_check_mark", "white_check_mark"])
        self.assertEqual([item["name"] for item in self.removed_reactions()], ["eyes", "warning"] * 2)
        self.assertEqual(len(self.posts()), 1, "repair must not send another reply")
        # A repair only ever acts on the enable that admitted the record.
        self.enable(2)
        self.command("react", "80", "check", success=False)

    def test_ask_survives_retry_and_deduplicates_confirmed_delivery(self):
        self.enable()
        key = "review:firstmate/42"
        text = "Please review https://example.test/firstmate/pull/42."
        self.command("ask", "open", key, "--top-level", body=text)
        self.command("ask", "open", key, "--top-level", body="Duplicate")
        self.assertEqual(self.posts(), [])
        self.behaviors[1] = (503, {})
        self.command("drain", success=False)
        path, = (self.state / "asks").glob("*.json")
        job = json.loads(path.read_text())
        self.assertGreater(job["not_before"], time.time())
        path.write_text(json.dumps({**job, "not_before": 0}))
        self.command("drain")
        self.command("ask", "open", key, "--top-level", body="Duplicate again")
        self.command("drain")
        self.assertEqual([item["text"] for item in self.posts()], [text, text])
        self.assertTrue(all("thread_ts" not in item for item in self.posts()))
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertNotIn(text, path.read_text())
        self.command("ask", "close", key)
        self.command("ask", "open", key, "--top-level", body="Already answered")
        self.command("drain")
        self.assertEqual(len(self.posts()), 2)

    def test_delivered_ask_reopens_once_the_enable_generation_advances(self):
        self.enable()
        key = "review:firstmate/42"
        text = "Please review https://example.test/firstmate/pull/42."
        self.command("ask", "open", key, "--top-level", body=text)
        self.command("drain")
        self.command("ask", "open", key, "--top-level", body=text)
        self.command("drain")
        self.assertEqual([item["text"] for item in self.posts()], [text],
                         "a delivered ask stays deduplicated within its enable")
        # A re-enable retires the thread the receipt deduplicates against, so a
        # reply there no longer binds; the ask has to reach the owner again.
        self.enable(2)
        self.command("ask", "open", key, "--top-level", body=text)
        self.command("drain")
        self.assertEqual([item["text"] for item in self.posts()], [text, text])
        self.command("ask", "close", key)
        self.enable(3)
        self.command("ask", "open", key, "--top-level", body=text)
        self.command("drain")
        self.assertEqual(len(self.posts()), 2, "a closed ask stays quiet across a re-enable")

    def test_ask_posts_in_the_explicit_thread_and_keeps_it_on_retry(self):
        self.enable()
        key = "decision:task/7"
        root = "1000.000001"
        options = ("--slack-thread", root)
        self.behaviors[1] = (200, {"ok": False, "error": "thread_not_found"})
        self.command("ask", "open", key, *options, body="Which option?")
        self.command("drain", success=False)
        # A failed post to an invalid or unavailable thread never falls back
        # to a new top-level message.
        path, = (self.state / "asks").glob("*.json")
        job = json.loads(path.read_text())
        self.assertGreater(job["not_before"], time.time())
        path.write_text(json.dumps({**job, "not_before": 0}))
        self.command("drain")
        self.command("ask", "open", key, *options, body="Duplicate")
        self.command("drain")
        self.assertEqual([(post["text"], post["thread_ts"]) for post in self.posts()],
                         [("Which option?", root)] * 2)

    def test_adopting_an_existing_question_cancels_its_pending_copy(self):
        self.enable()
        key = "hold:task/1"
        options = ("--slack-thread", "1000.000001", "--already-posted")
        self.command("ask", "open", key, "--already-posted", success=False)
        self.command("ask", "open", key, "--slack-thread", "not-a-root", body="Invalid", success=False)
        # Placement is never inferred: an ask that states neither is refused,
        # and no record is written for it.
        self.command("ask", "open", key, body="Unplaced", success=False)
        self.command("ask", "open", key, "--top-level", "--slack-thread", "1000.000001",
                     body="Both", success=False)
        self.assertEqual(list((self.state / "asks").glob("*.json")), [])
        self.command("ask", "open", key, "--top-level", body="Which option?")
        self.command("ask", "open", key, *options)
        self.command("ask", "open", key, *options)
        self.command("drain")
        self.enable(2)
        self.command("ask", "open", key, *options)
        self.command("drain")
        self.assertEqual(self.posts(), [], "binding an existing question must never post")

    def test_undelivered_ask_reopens_after_terminal_failure_or_discard(self):
        self.enable()
        key = "review:firstmate/42"
        self.behaviors[1] = (200, {"ok": False, "error": "channel_not_found"})
        self.command("ask", "open", key, "--top-level", body="Review the PR")
        self.command("drain", success=False)
        self.command("drain")
        self.assertEqual(len(self.posts()), 1, "a terminal failure stops retrying")
        self.assertIn(f"owner ask not delivered: {key}; open it again to post it",
                      self.command("status").stdout)
        self.command("ask", "open", key, "--top-level", body="Review the PR")
        self.command("drain")
        self.assertEqual([item["text"] for item in self.posts()],
                         ["Review the PR", "Review the PR"])
        self.assertEqual(self.command("status").stdout, "")
        self.command("ask", "open", "decision:task/7", "--top-level", body="Which option?")
        self.enable(2)
        self.command("drain")
        self.assertEqual(len(self.posts()), 2, "a discarded ask sends nothing by itself")
        self.command("ask", "open", "decision:task/7", "--top-level", body="Which option?")
        self.command("drain")
        self.assertEqual([item["text"] for item in self.posts()][-1], "Which option?")

    def test_unsent_asks_stay_quiet_once_answered_or_switched_off(self):
        self.enable()
        self.command("ask", "open", "decision:task/answered", "--top-level", body="Which option?")
        self.command("ask", "close", "decision:task/answered")
        self.command("drain")
        self.assertEqual(self.posts(), [])
        self.command("ask", "open", "credential:forge", "--top-level", body="Sign in at the terminal.")
        self.marker.unlink()
        self.command("drain")
        self.enable(2)
        self.command("drain")
        self.assertEqual(self.posts(), [])
        for path in (self.state / "asks").glob("*.json"):
            data = json.loads(path.read_text())
            path.write_text(json.dumps({**data, "expires": time.time() - 1}))
        self.marker.unlink()
        self.command("sweep-asks")
        self.assertEqual(list((self.state / "asks").glob("*.json")), [])

    def test_retiring_a_sent_ask_postpones_it_in_its_own_thread(self):
        self.enable()
        key = "hold:task/1"
        self.command("ask", "open", key, "--top-level", body="Choose a route")
        self.command("drain")
        record, = (self.state / "asks").glob("*.json")
        root = json.loads(record.read_text())["thread_ts"]
        self.command("ask", "retire", key, "2099-03-01")
        self.assertEqual(list((self.state / "asks").glob("*.json")), [])
        self.command("drain")
        self.assertEqual(self.posts()[-1]["text"],
                         "Postponed to 2099-03-01. I'll ask again then; nothing needed now.")
        self.assertEqual(self.posts()[-1]["thread_ts"], root)
        self.command("drain")
        self.assertEqual(len(self.posts()), 2, "the postponement is posted once")
        self.command("ask", "open", key, "--top-level", body="Still deciding")
        self.command("drain")
        self.assertEqual([item["text"] for item in self.posts()][-1], "Still deciding")
        self.assertNotIn("thread_ts", self.posts()[-1],
                         "the fresh ask opens its own thread")

    def test_a_titled_retirement_names_the_decision_in_a_shared_thread(self):
        self.enable()
        root = "1000.000001"
        for key, text in (("hold:task/1", "Choose a route"), ("hold:other/1", "Pick a vendor")):
            self.command("ask", "open", key, "--slack-thread", root, body=text)
        self.command("drain")
        self.command("ask", "retire", "hold:task/1", "2099-03-01",
                     "--title=Choose <north> & <south>")
        self.command("drain")
        self.assertEqual(self.posts()[-1]["text"],
                         "Choose &lt;north&gt; &amp; &lt;south&gt;: postponed to 2099-03-01."
                         " I'll ask again then; nothing needed now.")
        self.assertEqual(self.posts()[-1]["thread_ts"], root,
                         "the named postponement stays in the shared thread")
        self.command("ask", "open", "hold:other/1", "--slack-thread", root, body="Pick a vendor")
        self.command("drain")
        self.assertEqual(len(self.posts()), 3, "the sibling ask is untouched by the postponement")

    def test_retiring_an_unsent_ask_cancels_it_without_posting(self):
        self.enable()
        key = "decision:task/9"
        self.command("ask", "retire", key, "2099-03-01")
        self.assertEqual(list((self.state / "asks").glob("*.json")), [])
        self.command("ask", "open", key, "--top-level", body="Which option?")
        self.command("ask", "retire", key, "2099-03-01")
        self.assertEqual(list((self.state / "asks").glob("*.json")), [])
        self.command("ask", "retire", key, "2099-03-01")
        self.command("drain")
        self.assertEqual(self.posts(), [])
        self.command("ask", "open", key, "--top-level", body="Which option now?")
        self.command("drain")
        self.assertEqual([item["text"] for item in self.posts()], ["Which option now?"])

    def test_retiring_a_pending_threaded_ask_cancels_it_silently(self):
        self.enable()
        key = "hold:task/5"
        self.command("ask", "open", key, "--slack-thread", "1000.000001",
                     body="Choose a route")
        self.command("ask", "retire", key, "2099-03-01")
        self.assertEqual(list((self.state / "asks").glob("*.json")), [])
        self.command("drain")
        self.assertEqual(self.posts(), [],
                         "a threaded ask the owner never saw is cancelled unsent")

    def test_retiring_an_undelivered_threaded_ask_posts_no_postponement(self):
        self.enable()
        key = "hold:task/7"
        self.behaviors[1] = (200, {"ok": False, "error": "channel_not_found"})
        self.command("ask", "open", key, "--slack-thread", "1000.000001",
                     body="Choose a route")
        self.command("drain", success=False)
        record, = (self.state / "asks").glob("*.json")
        self.assertEqual(json.loads(record.read_text())["state"], "failed")
        self.command("ask", "retire", key, "2099-03-01")
        self.assertEqual(list((self.state / "asks").glob("*.json")), [])
        self.command("drain")
        self.assertEqual(len(self.posts()), 1,
                         "an undelivered question is never postponed to the owner")

    def test_ask_sweep_retires_a_corrupt_record_without_stalling(self):
        self.enable()
        self.command("ask", "open", "decision:task/expired", "--top-level", body="Which option?")
        expired, = (self.state / "asks").glob("*.json")
        data = json.loads(expired.read_text())
        expired.write_text(json.dumps({**data, "expires": time.time() - 1}))
        corrupt = self.state / "asks" / f"{'c' * 64}.json"
        corrupt.write_text(json.dumps({**data, "expires": "whenever"}))
        old = time.time() - 31 * 24 * 60 * 60
        os.utime(corrupt, (old, old))
        self.command("sweep-asks")
        self.assertEqual(list((self.state / "asks").glob("*.json")), [],
                         "a record with a non-numeric expiry must not stall the sweep")

    def test_invalid_saved_destination_and_generation_are_refused(self):
        self.enable()
        self.message(channel="DOTHER")
        self.message(2, generation=0)
        self.message(3, user="UOTHER")
        self.message(4, thread_ts="opaque")
        for n in range(1, 5):
            self.command("post", "reply", str(n), body="private", success=False)
        self.assertEqual(self.calls, [])
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_task_origin_and_new_decision_thread_survive_process_restart(self):
        self.enable()
        self.message(thread_ts="999.000001")
        self.message(2, thread_ts="999.000002")
        self.command("post", "update", "task:ship", "--from", "1", body="Started")
        self.command("post", "update", "task:ship", "--from", "2", body="Done")
        self.command("post", "update", "decision:ship", body="Merge?")
        self.command("post", "update", "decision:ship", body="Ready for review")
        self.assertEqual([p.get("thread_ts") for p in self.posts()],
                         ["999.000001", "999.000001", None, "2000.000003"])
        self.assertEqual(json.loads((self.state / "threads.json").read_text()),
                         {"task:ship": "999.000001", "decision:ship": "2000.000003"})
        self.assertEqual(self.reactions(), [])

    def test_concurrent_first_updates_start_one_thread(self):
        self.enable()
        with ThreadPoolExecutor(2) as workers:
            calls = [workers.submit(self.command, "post", "update", "task:parallel", body=body)
                     for body in ("first", "second")]
            for call in calls:
                call.result()
        self.assertEqual([p.get("thread_ts") for p in self.posts()], [None, "2000.000001"])
        self.assertEqual({p["text"] for p in self.posts()}, {"first", "second"})

    def test_multipart_retry_keeps_confirmed_parts_and_waits_to_react(self):
        self.enable()
        self.drain_home()
        self.message()
        body = "\n\n".join(letter * 3500 for letter in "ABC")
        self.behaviors[2] = (503, {})
        result = self.command("post", "reply", "1", body=body, success=False)
        self.assertIn("queued for retry", result.stderr)
        self.assertEqual(self.reactions(), [])
        self.assertIn("Slack DM 1 (read,", self.shell("fm-wake-drain.sh").stdout)
        pending, = self.spool.iterdir()
        self.assertEqual(stat.S_IMODE(pending.stat().st_mode), 0o600)
        self.command("drain")
        self.assertEqual(len(self.calls), 2)
        self.assertEqual(self.elapse_backoff()["sent"], 1)
        self.command("drain")
        first, failed, retry, last = self.posts()
        self.assertEqual(failed, retry)
        self.assertEqual("".join(p["text"] for p in (first, retry, last)), body)
        self.assertTrue(all(len(p["text"]) <= 3900 and p["thread_ts"] == "1000.000001"
                            for p in self.posts()))
        self.assertEqual([r["name"] for r in self.reactions()], ["white_check_mark"])
        self.assertEqual(list(self.spool.iterdir()), [])
        self.assertNotIn("UNANSWERED SLACK DMS", self.shell("fm-wake-drain.sh").stdout)
        self.assertIn('"error": "http_503"', self.outbox.read_text())

    def test_long_fenced_code_has_complete_fences_in_every_part(self):
        self.enable()
        body = "```text\n" + ("content <&>\n" * 800) + "```"
        self.command("post", "update", "task:code", body=body)
        posts = self.posts()
        self.assertGreater(len(posts), 1)
        self.assertTrue(all(p["text"].startswith("```\n") and p["text"].endswith("```")
                            and len(p["text"]) <= 3900 for p in posts))
        self.assertEqual([p.get("thread_ts") for p in posts],
                         [None] + ["2000.000001"] * (len(posts) - 1))
        self.assertEqual(sum(p["text"].count("content &lt;&amp;&gt;") for p in posts), 800)

    def test_switch_is_checked_again_between_parts_and_fences_stale_jobs(self):
        self.enable()
        self.message()
        self.behaviors[1] = (200, self.marker.unlink)
        self.command("post", "reply", "1", body="s" * 5000, success=False)
        count = len(self.calls)
        self.assertEqual(count, 1)
        self.command("drain")
        self.assertEqual(len(self.calls), count)
        self.enable(generation=2)
        self.command("drain")
        self.assertEqual(len(self.calls), count)
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_status_is_quiet_and_writes_nothing_while_slack_is_off(self):
        self.assertEqual(self.command("status").stdout, "")
        self.assertEqual(list(self.home.iterdir()), [])
        self.enable()
        self.assertEqual(self.command("status").stdout, "")
        self.assertEqual(self.calls, [])

    def test_terminal_slack_error_is_given_up_and_reported_by_status(self):
        self.enable()
        self.behaviors[1] = (200, {"ok": False, "error": "invalid_auth"})
        result = self.command("post", "update", "task:ship", body="Started", success=False)
        self.assertIn("invalid_auth; failed, no longer queued", result.stderr)
        self.assertNotIn("queued for retry", result.stderr)
        self.assertEqual(list(self.spool.iterdir()), [])
        self.assertEqual(self.command("status").stdout, "posting failing: invalid_auth\n")
        self.command("drain")
        self.assertEqual(len(self.calls), 1)
        given_up = json.loads(self.outbox.read_text().splitlines()[-1])
        self.assertEqual((given_up["kind"], given_up["target"], given_up["error"]),
                         ("failed", "task:ship", "invalid_auth"))
        self.assertNotIn("Started", self.outbox.read_text())
        self.command("post", "update", "task:ship", body="Retry")
        self.assertEqual(self.command("status").stdout, "")

    def test_a_private_click_note_does_not_mask_a_failing_reply(self):
        self.enable()
        self.message()
        self.behaviors[1] = (200, {"ok": False, "error": "invalid_auth"})
        self.command("post", "reply", "1", body="Answer", success=False)
        self.assertEqual(self.command("status").stdout, "posting failing: invalid_auth\n")
        # The listener leaves a click explanation for the outbox to send; it is
        # not a reply outcome, so it reports nothing about a failing reply.
        (self.spool / f"note-{1:024d}.json").write_text(json.dumps({
            "generation": 1, "channel": "DTEST", "target": "note", "user": "UTEST",
            "pairing": dict(line.split("=") for line in PAIRING.splitlines()),
            "note_text": "That suggestion was already used.",
        }))
        self.behaviors[len(self.calls) + 1] = (200, {"ok": True, "message_ts": "3000.000001"})
        self.command("drain")
        self.assertEqual([path for path, _, _ in self.calls[1:]], ["/api/chat.postEphemeral"])
        self.assertEqual(json.loads(self.outbox.read_text().splitlines()[-1])["kind"], "note")
        self.assertEqual(self.command("status").stdout, "posting failing: invalid_auth\n")

    def test_a_given_up_click_note_is_not_reported_as_a_failing_reply(self):
        self.enable()
        # Giving up on a click explanation says nothing about whether the
        # replies this status reports on are posting.
        self.spool.mkdir(parents=True)
        (self.spool / f"note-{1:024d}.json").write_text(json.dumps({
            "generation": 1, "channel": "DTEST", "target": "note", "user": "UTEST",
            "pairing": dict(line.split("=") for line in PAIRING.splitlines()),
            "note_text": "That suggestion was already used.",
        }))
        self.behaviors.update({n: (200, {"ok": False, "error": "message_not_found"})
                               for n in range(1, 11)})
        self.command("drain", success=False)
        for attempt in range(1, 10):
            self.assertEqual(self.elapse_backoff()["attempts"], attempt)
            self.command("drain", success=False)
        self.assertEqual(list(self.spool.iterdir()), [])
        given_up = json.loads(self.outbox.read_text().splitlines()[-1])
        self.assertEqual((given_up["kind"], given_up["target"], given_up["error"]),
                         ("failed", "note", "message_not_found"))
        self.assertEqual(self.command("status").stdout, "")

    def test_a_42_character_posting_error_reaches_status(self):
        self.enable()
        code = "free_teams_cannot_edit_standalone_canvases"
        self.behaviors.update({n: (200, {"ok": False, "error": code}) for n in range(1, 12)})
        self.command("post", "update", "task:ship", body="Started", success=False)
        for _ in range(9):
            self.elapse_backoff()
            self.command("drain", success=False)
        self.assertEqual(self.command("status").stdout, f"posting failing: {code}\n")

    def test_transient_failures_are_given_up_after_the_retry_budget(self):
        self.enable()
        self.behaviors.update({n: (503, {}) for n in range(1, 12)})
        self.command("post", "update", "task:ship", body="Started", success=False)
        self.command("drain")
        self.assertEqual(len(self.calls), 1)
        for attempt in range(1, 10):
            self.assertEqual(self.elapse_backoff()["attempts"], attempt)
            result = self.command("drain", success=False)
        self.assertIn("http_503; failed, no longer queued", result.stderr)
        self.assertEqual(list(self.spool.iterdir()), [])
        self.assertEqual(len(self.calls), 10)
        self.assertEqual(self.command("status").stdout, "posting failing: http_503\n")

    def test_long_reply_keeps_posting_through_repeated_throttling(self):
        self.enable()
        self.message()
        body = "\n\n".join(letter * 3500 for letter in "ABCDE")
        self.behaviors.update({2: (429, {}), 4: (429, {})})
        result = self.command("post", "reply", "1", body=body, success=False)
        self.assertIn("http_429; queued for retry", result.stderr)
        for throttles in range(2):
            self.assertEqual(self.elapse_backoff()["attempts"], 0)
            self.command("drain", success=throttles == 1)
        self.assertEqual(len(self.posts()), 7)
        self.assertEqual("".join(dict.fromkeys(p["text"] for p in self.posts())), body)
        self.assertEqual([r["name"] for r in self.reactions()], ["white_check_mark"])
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_rate_limit_defers_the_job_instead_of_waiting_under_the_lock(self):
        self.enable()
        self.behaviors[1] = (429, {})
        start = time.time()
        self.command("post", "update", "task:ship", body="Started", success=False)
        queued, = self.spool.iterdir()
        job = json.loads(queued.read_text())
        self.assertGreater(job["not_before"], time.time() + 20)
        self.assertEqual(job.get("attempts", 0), 0)
        self.command("drain")
        self.assertLess(time.time() - start, 20)
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(len(list(self.spool.iterdir())), 1)

    def mirror_entry(self, seq, tag, text, *, key="main-session", identifier=""):
        entry = {"seq": seq, "key": key, "tag": tag, "text": text, "id": identifier}
        with self.mirror.open("a") as stream:
            stream.write(json.dumps(entry) + "\n")

    def test_mirror_samples_new_complete_terminal_turns_only(self):
        self.enable()
        self.mirror_entry(1, "captain", "old terminal prompt")
        self.command("drain")
        self.command("mirror", "on")
        self.mirror_entry(2, "main", "old terminal answer")
        self.mirror_entry(3, "main", "an operational or Slack wake response")
        self.mirror_entry(4, "captain", "terminal question", identifier="turn-4")
        self.command("drain")
        self.assertEqual(self.calls, [])
        self.mirror_entry(5, "main", "terminal answer", identifier="turn-4")
        self.mirror_entry(6, "captain", "interrupted prompt", identifier="turn-6")
        self.mirror_entry(7, "main", "other response", identifier="turn-7")
        self.command("drain")
        self.command("drain")
        post, = self.posts()
        self.assertEqual(post["text"], "*Terminal*\nterminal question\n\n*Firstmate*\nterminal answer")
        self.assertNotIn("thread_ts", post)
        self.command("mirror", "off")
        self.mirror_entry(8, "captain", "private while off")
        self.mirror_entry(9, "main", "private answer")
        self.command("drain")
        self.command("mirror", "on")
        self.command("drain")
        self.assertEqual(len(self.calls), 1)
        self.assertFalse((self.state.parent / ".host-mirror-cursor").exists())

    def test_mirror_resumes_when_the_host_recreates_its_dialog_mirror(self):
        self.enable()
        self.mirror_entry(1, "captain", "old terminal prompt")
        self.mirror_entry(2, "main", "old terminal answer")
        self.command("mirror", "on")
        self.mirror.write_text("")
        self.mirror_entry(1, "captain", "half turn after the host restarted")
        self.command("drain")
        self.assertEqual(self.calls, [])
        self.mirror_entry(2, "captain", "terminal question", identifier="turn-2")
        self.mirror_entry(3, "main", "terminal answer", identifier="turn-2")
        self.command("drain")
        post, = self.posts()
        self.assertEqual(post["text"], "*Terminal*\nterminal question\n\n*Firstmate*\nterminal answer")

    def test_queued_mirror_turn_is_retried_after_the_host_recreates_its_mirror(self):
        self.enable()
        self.command("mirror", "on")
        self.mirror_entry(1, "captain", "terminal question", identifier="turn-1")
        self.mirror_entry(2, "main", "terminal answer", identifier="turn-1")
        self.behaviors[1] = (503, {})
        self.command("drain", success=False)
        self.assertEqual(len(list(self.spool.iterdir())), 1)
        self.elapse_backoff()
        self.mirror.write_text("")
        self.mirror_entry(1, "captain", "half turn after the host restarted")
        self.command("drain")
        posts = self.posts()
        self.assertEqual(len(posts), 2)
        self.assertEqual(posts[-1]["text"],
                         "*Terminal*\nterminal question\n\n*Firstmate*\nterminal answer")
        self.assertEqual(list(self.spool.iterdir()), [])

    def test_mirror_retry_is_discarded_after_toggle_off(self):
        self.enable()
        self.command("mirror", "on")
        self.mirror_entry(1, "captain", "question")
        self.mirror_entry(2, "main", "answer")
        self.behaviors[1] = (503, {})
        self.command("drain", success=False)
        self.command("mirror", "off")
        self.command("mirror", "on")
        self.command("drain")
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(list(self.spool.iterdir()), [])

    def set_snapshot(self, **fields):
        snapshot = {"schema": "fm-bearings.v1", "generated": "initial", "decisions_open": [],
                    "in_flight": [], "landed": [], "recorded_prs": [], "gates": [],
                    "secondmates": [], "contributions": {"proven_clear": True}}
        snapshot.update(fields)
        self.snapshot.write_text(json.dumps(snapshot))

    def elapse_canvas_check(self, *, periodic=False):
        receipt = json.loads(self.canvas.read_text())
        if periodic:
            receipt["next_check"] = 0
        receipt["next_event_check"] = 0
        self.canvas.write_text(json.dumps(receipt))

    def canvas_body(self):
        return self.calls[-1][1]["changes"][0]["document_content"]["markdown"]

    def test_canvas_refresh_clears_sections_retained_by_partial_replace(self):
        self.enable(canvas=True)
        self.partial_canvas_replace = True
        self.set_snapshot(decisions_open=[{"id": "old-item", "owner": "(main)",
                                           "title": "Choose the old release window"}])
        self.command("bearings")
        initial = "".join(self.canvas_sections["FBEARINGS"])
        self.assertIn("Choose the old release window", initial)

        self.set_snapshot(
            workers=[{"id": "active-item", "title": "Check the release", "tier": "2",
                      "model": "example-model", "effort": "high"}],
            worker_tiers=[{"tier": "2", "count": 1}],
            decisions_open=[{"id": "new-item", "owner": "(main)", "title": "Confirm the new release window"}],
        )
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        markdown = "".join(self.canvas_sections["FBEARINGS"])
        self.assertEqual(markdown, self.canvas_body())
        self.assertEqual([line for line in markdown.splitlines() if line.startswith("## ")],
                         ["## Running Workers", "## Captain's Call", "## Recently Landed",
                          "## Underway", "## Charted Next", "## Firstmate commands"])
        workers, calls = markdown.split("## Captain's Call", 1)
        self.assertEqual(workers, "## Running Workers\n\nTier 2: 1\n\n"
                                  "- Check the release · Tier 2 · example-model · high effort\n\n")
        self.assertIn("- Confirm the new release window\n", calls)
        self.assertNotIn("Choose the old release window", markdown)

        # An old receipt can match the input Markdown even though Slack kept extra sections.
        receipt = json.loads(self.canvas.read_text())
        receipt["digest"] = sha256(markdown.encode()).hexdigest()
        self.canvas.write_text(json.dumps(receipt))
        sections = self.canvas_sections["FBEARINGS"]
        sections.insert(1, sections[1])
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertEqual("".join(self.canvas_sections["FBEARINGS"]), markdown)

        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertEqual(self.calls[-1][0], "/api/files.info")
        self.assertEqual("".join(self.canvas_sections["FBEARINGS"]), markdown)

    def routines(self, *args, moment, body=""):
        result = subprocess.run(["bash", str(BIN / "fm-routines.sh"), *args], input=body, text=True,
                                capture_output=True, timeout=30,
                                env={**self.env, "TZ": "UTC", "FM_ROUTINES_NOW": str(moment)})
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def set_routines(self, *entries, added=0):
        path = self.config / "routines.json"
        path.write_text(json.dumps([{
            "id": "board", "title": "Skill board review", "what": "Look over the skill board.",
            "every": "daily", "at": "17:40", "minutes": 30, "kind": "working", **entry} for entry in entries]))
        os.utime(path, (added, added))

    # 2026-12-28 is a Monday; 17:41 UTC is one minute after the board is due.
    MONDAY = 1798479660
    DAY = 86400

    def test_a_working_routine_posts_its_start_and_result_in_one_thread(self):
        self.enable()
        self.set_routines({}, added=self.MONDAY - 3600)
        self.routines("sweep", moment=self.MONDAY)
        self.command("drain")
        self.assertEqual(self.posts(), [])
        self.routines("start", "board", moment=self.MONDAY)
        self.routines("start", "board", moment=self.MONDAY + 5)
        self.command("drain")
        self.command("drain")
        start, = self.posts()
        self.assertNotIn("thread_ts", start)
        self.assertEqual(start["text"], "*Running now: Skill board review*\n\nLook over the skill board.\n\n"
                                        "It can take up to 30 minutes. I'll post the result in this thread.")
        root = json.loads((self.state / "threads.json").read_text())["routine:board:2026-12-28"]
        self.routines("finish", "board", "2026-12-28", "ok", moment=self.MONDAY + 60, body="Two fixes accepted.\n")
        self.routines("finish", "board", "2026-12-28", "ok", moment=self.MONDAY + 65, body="Two fixes accepted.")
        self.command("drain")
        self.command("drain")
        _, result = self.posts()
        self.assertEqual((result["thread_ts"], result["text"]),
                         (root, "*Done: Skill board review*\n\nTwo fixes accepted."))

    def test_work_that_will_not_be_done_is_posted_without_a_start(self):
        self.enable()
        self.set_routines({}, added=self.MONDAY - 3600)
        self.routines("sweep", moment=self.MONDAY)
        self.routines("finish", "board", "2026-12-28", "failed", moment=self.MONDAY + 60, body="The board is offline.")
        self.routines("finish", "board", "2026-12-28", "failed", moment=self.MONDAY + 65, body="The board is offline.")
        self.command("drain")
        self.command("drain")
        post, = self.posts()
        self.assertEqual(post["text"], "*Failed: Skill board review*\n\nThe board is offline.")

    def test_a_result_waits_for_a_start_slack_has_not_taken(self):
        self.enable()
        self.set_routines({}, added=self.MONDAY - 3600)
        self.behaviors = {1: (500, {})}
        self.routines("start", "board", moment=self.MONDAY)
        self.routines("finish", "board", "2026-12-28", "needs-you", moment=self.MONDAY + 60, body="Pick one.")
        self.command("drain", success=False)
        self.command("drain")
        self.assertEqual(len(self.calls), 1)
        job = min(self.spool.glob("*.json"))
        job.write_text(json.dumps({**json.loads(job.read_text()), "not_before": 0}))
        self.command("drain")
        _, start, result = self.posts()
        self.assertIn("Running now", start["text"])
        self.assertIn("Needs you", result["text"])
        self.assertEqual(result["thread_ts"], "2000.000002")

    def test_an_interrupted_handover_never_posts_a_routine_twice(self):
        self.enable()
        self.set_routines({}, added=self.MONDAY - 3600)
        self.routines("start", "board", moment=self.MONDAY)
        records = self.state.parent / "routines" / "runs.json"
        recorded = records.read_text()
        sys.path.insert(0, str(BIN))
        self.addCleanup(sys.path.remove, str(BIN))
        with patch.dict(os.environ, self.env, clear=True):
            module = runpy.run_path(HELPER)
            bridge = module["Slack"](self.home)
            self.spool.mkdir()
            # Fail after the job is written but before the message is cleared.
            with patch.object(Path, "replace", autospec=True, side_effect=self.stop_at(records)):
                with self.assertRaises(module["Refusal"]):
                    bridge.drain()
        self.assertEqual(self.posts(), [])
        self.assertEqual(records.read_text(), recorded)
        self.assertEqual(len(list(self.spool.glob("*.json"))), 1)
        self.command("drain")
        self.command("drain")
        self.assertEqual(len(self.posts()), 1)

    @staticmethod
    def stop_at(target, replace=Path.replace):
        def interrupted(source, destination):
            if Path(destination) == target:
                raise InterruptedError
            return replace(source, destination)
        return interrupted

    def test_a_quiet_routine_messages_only_when_the_owner_is_needed(self):
        self.enable()
        self.set_routines({"kind": "quiet"}, added=self.MONDAY - 3600)
        for day, result in enumerate(("ok", "failed", "needs-you")):
            moment = self.MONDAY + day * self.DAY
            self.routines("start", "board", moment=moment)
            self.routines("finish", "board", f"2026-12-{28 + day}", result, moment=moment + 60, body=f"Result {day}.")
            self.command("drain")
        post, = self.posts()
        self.assertEqual(post["text"], "*Needs you: Skill board review*\n\nResult 2.")
        self.assertNotIn("thread_ts", post)

    def test_a_late_routine_tells_the_owner_once_in_its_own_thread(self):
        self.enable()
        self.set_routines({"kind": "quiet"}, added=self.MONDAY - 3600)
        for minutes in (0, 31, 62):
            self.routines("sweep", moment=self.MONDAY + minutes * 60)
        self.command("drain")
        self.assertEqual(self.posts(), [])
        for minutes in (93, 130, 300):
            self.routines("sweep", moment=self.MONDAY + minutes * 60)
        self.command("drain")
        late, = self.posts()
        self.assertEqual(late["text"], "*Late: Skill board review*\n\nThis was due Mon Dec 28 at 5:40 PM and has not"
                                       " started. I'll post here when it's done.")
        self.routines("start", "board", moment=self.MONDAY + 301 * 60)
        self.routines("finish", "board", "2026-12-28", "ok", moment=self.MONDAY + 302 * 60, body="Caught up.")
        self.command("drain")
        self.assertEqual(self.posts()[1]["thread_ts"], "2000.000001")

    def test_routine_messages_follow_the_switch(self):
        self.enable()
        self.set_routines({}, added=self.MONDAY - 3600)
        self.routines("start", "board", moment=self.MONDAY)
        self.enable(2)
        self.command("drain")
        self.marker.unlink()
        self.routines("finish", "board", "2026-12-28", "ok", moment=self.MONDAY + 60, body="Fine.")
        self.enable(3)
        self.command("drain")
        self.assertEqual(self.calls, [])

    def canvas_edits(self):
        return [payload["changes"][0]["operation"] for path, payload, _ in self.calls
                if path == "/api/canvases.edit"]

    def test_the_canvas_is_renamed_in_place_and_gains_the_routines(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.env["TZ"] = "UTC"
        self.env["FM_ROUTINES_NOW"] = str(self.MONDAY)
        self.command("bearings")
        self.assertEqual(self.calls[0][1]["title"], "Firstmate")
        before = self.canvas_body()
        self.assertNotIn("Routines", before)
        # A receipt from an earlier version records no title.
        receipt = json.loads(self.canvas.read_text())
        self.assertEqual(receipt.pop("title"), "Firstmate")
        self.canvas.write_text(json.dumps(receipt))
        self.calls.clear()

        self.set_routines({"title": "Board | review"}, {"id": "brew", "title": "App updates", "kind": "quiet",
                          "every": "weekly", "day": "sunday", "at": "09:00"}, added=self.MONDAY - 3 * self.DAY)
        self.elapse_canvas_check()
        self.command("bearings")
        self.assertEqual(self.canvas_edits(), ["replace", "replace", "rename"])
        self.assertEqual({payload["canvas_id"] for _, payload, _ in self.calls}, {"FBEARINGS"})
        self.assertEqual(self.canvas_titles, {"FBEARINGS": "Firstmate"})
        body = "".join(self.canvas_sections["FBEARINGS"])
        current, commands = before.split("## Firstmate commands")
        self.assertTrue(body.startswith(current))
        self.assertTrue(body.endswith(commands))
        # Nothing has run a sweep: the canvas works out the missed days itself.
        self.assertIn(
            "| Routine | When it runs | Last run | How it went | Next run |\n| --- | --- | --- | --- | --- |\n"
            "| Board / review | Every day at 5:40 PM | Not yet | Due now. **Missed 2 before that**, latest"
            " Sun Dec 27 at 5:40 PM | Tue Dec 29 at 5:40 PM |\n"
            "| App updates | Every Sunday at 9:00 AM | Not yet | **Late**: due Sun Dec 27 at 9:00 AM, not started"
            " | Sun Jan 3 at 9:00 AM |\n", body)
        self.assertFalse((self.state.parent / "routines").exists())

        # A result is a change of state, so the next check publishes it.
        self.routines("start", "board", moment=self.MONDAY)
        self.routines("finish", "board", "2026-12-28", "needs-you", moment=self.MONDAY + 60,
                      body="**Pick** a fix: https://example.com/a token=abc\nDetails.")
        self.calls.clear()
        self.elapse_canvas_check()
        self.command("bearings")
        self.assertEqual(self.canvas_edits(), ["replace", "replace"])
        self.assertIn("| Mon Dec 28 at 5:41 PM | **Needs you**: Pick a fix\\: (link) \\[private\\]. ",
                      self.canvas_body())
        self.assertNotIn("Details", self.canvas_body())

        # Without the list the content is what it was before, under the same name.
        (self.config / "routines.json").unlink()
        self.calls.clear()
        self.elapse_canvas_check()
        self.command("bearings")
        self.assertEqual(self.canvas_edits(), ["replace", "replace"])
        self.assertEqual("".join(self.canvas_sections["FBEARINGS"]), before)

    def test_a_refused_rename_still_updates_the_content_and_is_tried_again(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.command("bearings")
        receipt = json.loads(self.canvas.read_text())
        receipt.pop("title")
        self.canvas.write_text(json.dumps(receipt))
        self.set_routines({}, added=time.time())
        self.behaviors = {5: (200, {"ok": False, "error": "canvas_editing_failed"})}
        self.elapse_canvas_check()
        self.command("bearings")
        self.assertEqual(self.canvas_edits()[1:], ["replace", "replace", "rename"])
        self.assertIn("## Routines", "".join(self.canvas_sections["FBEARINGS"]))
        self.assertIn("did not accept its new name", self.command("status").stdout)
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertEqual(self.canvas_titles, {"FBEARINGS": "Firstmate"})
        self.assertEqual([path for path, _, _ in self.calls[5:]], ["/api/files.info", "/api/canvases.edit"])
        self.assertEqual(self.command("status").stdout, "")

    def test_unreadable_routine_records_leave_the_rest_of_the_canvas(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.set_routines({}, added=time.time())
        records = self.state.parent / "routines" / "runs.json"
        records.parent.mkdir()
        records.write_text("{")
        self.command("bearings")
        self.assertEqual(self.calls[0][1]["title"], "Firstmate")
        self.assertIn("can't be read right now", self.canvas_body())
        self.assertIn("## Captain's Call", self.canvas_body())

    def wait_for_canvas_receipt(self):
        for _ in range(150):
            if self.canvas.exists() and json.loads(self.canvas.read_text()).get("digest"):
                return
            time.sleep(0.05)
        self.fail("the outbox sweep did not publish a Bearings receipt")

    def test_drain_creates_tab_with_digest_full_links_and_commands(self):
        self.enable(canvas=True)
        merge = "https://github.com/org/repo/pull/42"
        contribution = "https://github.com/org/other/issues/8"
        self.set_snapshot(
            decisions_open=[{"id": "held-id", "key": "held-id", "owner": "(main)",
                             "title": "Rollout: approve the staged plan",
                             "summary": "Rollout: approve the staged plan: options discussed privately",
                             "question": "private question"}],
            in_flight=[{"id": "busy-id", "name": "Stabilize the import", "state": "working",
                        "doing": "validating (fixing) internal status xoxb-secret"},
                       {"id": "ready-id", "name": "Ship the import", "state": "done",
                        "ready": True, "doing": "checks green: PR ready for review"},
                       {"id": "bare-id", "name": "Draft the change", "state": "working"},
                       {"id": "open-id", "name": "Close the migration", "state": "done",
                        "doing": "run passed: PR state unknown (unreadable)"},
                       {"id": "merged-id", "name": "Land the reader", "state": "done",
                        "doing": "run passed: PR merged"},
                       {"id": "fallback-id", "name": "fallback-id", "state": "paused"}],
            landed=[{"id": "landed-id", "what": "Fixed the build", "artifact": merge},
                    {"id": "scout-id", "what": "Reviewed the model", "artifact": "/Users/test/private.md"}],
            gates=[{"id": "future-id", "title": "Migrate the data", "reason": "until 2027-01-02: private note"},
                   {"id": "gate-id", "title": 'Stage the release token: "never ship this"', "blocked_by": "busy-id"},
                   {"id": "(main-inventory)", "title": "raw internal error"}],
            recorded_prs=[{"id": "ready-id", "url": "https://github.com/org/repo/pull/43"},
                          {"id": "bare-id", "url": "https://github.com/org/repo/pull/44"},
                          {"id": "open-id", "url": "https://github.com/org/repo/pull/45"},
                          {"id": "merged-id", "url": merge}],
            secondmates=[{"id": "mate-id", "state": "unknown", "reason": "details"}],
            contributions={"checked": 1, "known": 2, "stale_verdicts": 1, "unmeasured_homes": 1,
                           "counts": {"captain": 1, "fleet": 2, "maintainer": 1, "nobody": 3},
                           "captain": [{"task": "held-id", "owner": "(main)", "url": contribution},
                                       {"task": "help-id", "owner": "(main)", "url": contribution}]},
        )
        self.command("drain")
        self.wait_for_canvas_receipt()
        create, edit = self.calls
        self.assertEqual(create[0], "/api/conversations.canvases.create")
        self.assertEqual(create[1]["channel_id"], "DTEST")
        self.assertEqual(create[1]["title"], "Firstmate")
        self.assertNotIn(merge, create[1]["document_content"]["markdown"])
        self.assertEqual(edit[0], "/api/canvases.edit")
        self.assertEqual(edit[1]["canvas_id"], "FBEARINGS")
        self.assertEqual(len(edit[1]["changes"]), 1)
        self.assertEqual(edit[1]["changes"][0]["operation"], "replace")
        self.assertEqual(set(edit[1]["changes"][0]), {"operation", "document_content"})
        self.assertTrue(all(call[2] == "Bearer xoxb-fixture" for call in self.calls))
        markdown = self.canvas_body()
        self.assertEqual([line for line in markdown.splitlines() if line.startswith("## ")],
                         ["## Running Workers", "## Captain's Call", "## Recently Landed", "## Underway",
                          "## Charted Next", "## Firstmate commands"])
        commands = markdown.split("## Firstmate commands\n")[1]
        self.assertIn("plain language", commands)
        for name in ("afk", "ahoy", "bearings", "quiet", "stow", "updatefirstmate"):
            self.assertIn(f"`!{name}` - ", commands)
        self.assertIn("`!lavish-url <url>` - ", commands)
        for local in ("`!help` - ", "`!status` - ", "`!mirror on` - ", "`!mirror off` - "):
            self.assertIn(local, commands)
        self.assertNotIn("`!firstmate-coding-guidelines`", commands)
        # Skill descriptions are the harness's trigger index, not owner copy.
        self.assertNotIn("Use when the captain invokes", commands)
        calls, remaining = markdown.split("## Recently Landed")
        self.assertIn(r"Rollout\: approve the staged plan", calls)
        self.assertIn("Review Ship the import", calls)
        self.assertNotIn("Close the migration", calls)
        self.assertEqual(calls.count(f"({contribution})"), 1)
        self.assertIn("1 of 2", calls)
        self.assertIn("Reviews out of date: 1", calls)
        for actor in ("with the team", "with maintainers", "with no action"):
            self.assertNotIn(actor, calls)
        self.assertNotIn("pull/44", calls)
        self.assertIn(f"[{merge}]({merge})", remaining)
        self.assertIn("Stabilize the import · Running checks", remaining)
        self.assertIn("Close the migration · PR recorded", remaining)
        self.assertNotIn("Land the reader", markdown)
        self.assertIn("Work item · Waiting", remaining)
        self.assertIn("Waiting until 2027-01-02", remaining)
        self.assertIn("Waiting on other work", remaining)
        self.assertIn("Team status unavailable", remaining)
        for private in ("held-id", "busy-id", "fallback-id", "mate-id", "private question", "private note",
                        "raw internal error", "internal status", "xoxb-secret", "/Users/test", "never ship this",
                        "options discussed privately"):
            self.assertNotIn(private, markdown)
        self.assertEqual(stat.S_IMODE(self.canvas.stat().st_mode), 0o600)
        self.assertNotIn("Stabilize the import", self.canvas.read_text())

    def test_skydive_commands_follow_typing_switch_at_periodic_check(self):
        self.enable(canvas=True)
        self.set_snapshot()
        switch = self.home / "config" / "skydive-typing"
        self.command("bearings")
        self.assertNotIn("!skydive", self.canvas_body())
        switch.touch()
        self.command("bearings")
        self.assertEqual(len(self.calls), 2)
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        rows = self.canvas_body().splitlines()
        self.assertIn("- `!skydive <text>` - Type your words into Skydive on the Mac, even while it's working.", rows)
        self.assertIn("- `!skydive-continue` - Press Skydive's Continue button when it has paused for usage.", rows)
        switch.unlink()
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertNotIn("!skydive", self.canvas_body())

    def test_skill_changes_update_only_the_existing_canvas_after_debounce(self):
        self.enable(canvas=True)
        self.set_snapshot()
        skills = self.home / "skills"
        self.env["FM_SLACK_TEST_SKILLS"] = str(skills)

        def skill(name, frontmatter):
            path = skills / name / "SKILL.md"
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"---\n{frontmatter}\n---\n")
            return path

        old = skill("old-command", "name: old-command\ndescription: Sweep old work.\n"
                                  "user-invocable: true")
        skill("agent-only", "name: agent-only\ndescription: Use a private trigger.\n"
                            "user-invocable: false")
        self.command("bearings")
        # A bundled skill with no owner wording in the bridge is listed by name
        # alone; its description is trigger text and never reaches the canvas.
        self.assertIn("- `!old-command`", self.canvas_body())
        self.assertNotRegex(self.canvas_body(), r"agent-only|Sweep old work")

        old.unlink()
        skill("new-command", "name: new-command\ndescription: See your work.\n"
                             "user-invocable: true")
        self.command("bearings")
        self.assertEqual(len(self.calls), 2)
        self.elapse_canvas_check()
        self.command("bearings")
        self.assertIn("- `!new-command`", self.canvas_body())
        self.assertNotIn("old-command", self.canvas_body())
        self.assertEqual(self.calls[-1][1]["canvas_id"], "FBEARINGS")

        # An unparseable skill loses its own row only, never the digest, and a
        # skill readable apart from undecodable bytes keeps its row.
        skill("broken", "description: Nameless.\nuser-invocable: true")
        skill("late-command", "name: late-command\ndescription: See late work.\n"
                              "user-invocable: true")
        skill("latin-command", "").write_bytes(
            b"---\nname: latin-command\ndescription: Caf\xe9 notes.\nuser-invocable: true\n---\n")
        self.elapse_canvas_check()
        self.command("bearings")
        self.assertIn("- `!late-command`", self.canvas_body())
        self.assertIn("- `!latin-command`", self.canvas_body())
        self.assertIn("## Captain's Call", self.canvas_body())
        self.assertNotIn("broken", self.canvas_body())
        self.assertNotIn("error", json.loads(self.canvas.read_text()))
        self.assertEqual([call[0] for call in self.calls],
                         ["/api/conversations.canvases.create"] + ["/api/canvases.edit"] * 5)

    def test_the_snapshot_verdict_decides_review_versus_a_neutral_pr_row(self):
        self.enable(canvas=True)
        green = "https://github.com/org/repo/pull/42"
        amber = "https://github.com/org/repo/pull/43"
        landed = "https://github.com/org/repo/pull/44"
        # fm-bearings-snapshot.sh bounds in_flight[].doing, so these two rows
        # are indistinguishable by their note and only ready separates them.
        note = bounded("PR https://github.com/my-company-platform-team/billing/pull/12345 checks green")
        self.set_snapshot(
            in_flight=[{"id": "green-id", "name": "Ship the billing fix", "state": "done",
                        "ready": True, "doing": note},
                       {"id": "amber-id", "name": "Ship the reader fix", "state": "done",
                        "ready": False, "doing": note},
                       {"id": "merged-id", "name": "Land the billing docs", "state": "done",
                        "ready": True, "merged": True, "doing": note},
                       {"id": "unregistered-id", "name": "Ship the inbox fix", "state": "done",
                        "ready": True, "doing": note},
                       {"id": "local-id", "name": "Finish the notes", "state": "done",
                        "ready": False, "doing": "merged locally"}],
            recorded_prs=[{"id": "green-id", "url": green}, {"id": "amber-id", "url": amber},
                          {"id": "merged-id", "url": landed}],
        )
        self.command("bearings")
        calls, remaining = self.canvas_body().split("## Recently Landed")
        self.assertIn(f"Review Ship the billing fix · [{green}]({green})", calls)
        self.assertNotIn("Ship the reader fix", calls)
        self.assertIn(f"Ship the reader fix · PR recorded · [{amber}]({amber})", remaining)
        self.assertNotIn("Land the billing docs", calls)
        self.assertIn(f"Land the billing docs · Merged · [{landed}]({landed})", remaining)
        self.assertIn("Ship the inbox fix · Ready for your review", calls)
        self.assertNotIn("Ship the inbox fix", remaining)
        self.assertIn("Finish the notes · Complete", remaining)

    def test_canvas_renders_full_durable_titles_from_the_snapshot(self):
        self.enable(canvas=True)
        self.env.pop("FM_SLACK_TEST_BEARINGS_SNAPSHOT")
        self.env["FM_BEARINGS_NOW"] = "2026-07-11T18:00:00Z"
        data = self.home / "data"
        data.mkdir()
        work = self.home / "projects" / "work"
        work.mkdir(parents=True)
        state = self.state.parent
        prefix = ("Review the subscription and release workflow for the reporting migration "
                  "after the compatibility updates are available")
        underway = f"{prefix} while the new checks are running"
        decision = f"{prefix} before choosing a release route"
        queued = f"{prefix} ahead of the next scheduled release"
        landed = f"{prefix} after landing the final patch"
        (data / "backlog.md").write_text(f"""## In flight
- [ ] active-item - {underway} (repo: sample) (kind: ship) (since 2026-07-11)
- [ ] scout-item - Inspect the queue (repo: sample) (kind: scout)
- [ ] reader-item - Fix the reader (repo: sample) (kind: ship)
- [ ] legacy-item - Stabilize the import (repo: sample) (kind: ship)
- [ ] missing-item - Repair an old job (repo: sample) (kind: ship)
- [ ] long-item - Backfill the ledger (repo: sample) (kind: ship)
- [ ] collide-item - Sort the manifest (repo: sample) (kind: ship)

## Queued
- [ ] held-item - {decision} (repo: sample) (kind: captain) (hold: private decision context) (hold-kind: captain)
- [ ] next-item - {queued} (repo: sample) (kind: ship)

## Done
- [x] landed-item - {landed} (repo: sample) (kind: ship) (done 2026-07-10)
""")
        (state / "active-item.meta").write_text(
            f"window=firstmate:fm-active-item\nworktree={work}\nproject=sample\n"
            "harness=claude\nkind=ship\nmode=local-only\ntier=3a\nmodel=opus\neffort=high\n"
            "quota_substitution=private routing note\n")
        (state / "active-item.status").write_text("working: private progress context\n")
        for ident, settings in (
            ("scout-item", "kind=scout\nharness=codex\ntier=3a\nmodel=gpt-6\neffort=xhigh\n"),
            ("reader-item", "kind=ship\nharness=codex\ntier=Tier 2\nmodel=gpt-6\neffort=medium\n"),
            ("legacy-item", "kind=ship\nharness=codex\n"),
            ("missing-item", "kind=ship\nharness=codex\ntier=4\nmodel=gpt-6\neffort=high\n"),
            ("long-item", "kind=ship\nharness=codex\neffort=high\nmodel=gpt-6\ntier=overnight-backfill-crew-for-the-reporting-migration\n"),
            ("collide-item", "kind=ship\nharness=codex\ntier= 3a\nmodel=gpt-6\neffort=low\n"),
        ):
            (state / f"{ident}.meta").write_text(
                f"window=firstmate:fm-{ident}\nworktree={work}\nproject=sample\n{settings}")
        fakebin = self.home / "fakebin"
        fakebin.mkdir()
        for name, script in (
            ("tmux", 'case "$1" in display-message) echo %1;; list-windows) '
                     "printf '%s\\n' fm-active-item fm-scout-item fm-reader-item fm-legacy-item fm-long-item fm-collide-item;; esac"),
            ("no-mistakes", "exit 0"),
        ):
            stub = fakebin / name
            stub.write_text(f"#!/bin/sh\n{script}\n")
            stub.chmod(0o755)
        self.env["PATH"] = f"{fakebin}:{self.env['PATH']}"
        busy_event = str(Path(HELPER).with_name("fm-busy-event.sh"))
        generation = subprocess.check_output(
            [busy_event, "arm", state, "active-item"], env=self.env, text=True).strip()
        subprocess.run(
            [busy_event, "apply", state, "active-item", "busy", "--gen", generation,
             "--source", "claude-hook", "--event", "user-prompt-submit"],
            env=self.env, check=True, capture_output=True)

        self.command("bearings")
        markdown = self.canvas_body()
        workers, _ = markdown.split("## Captain's Call", 1)
        long_tier = "Tier overnight-backfill-crew-for-the-reportin…"
        self.assertEqual(workers.splitlines(), [
            "## Running Workers", "",
            f"Tier 3a: 3 · Tier Tier 2: 1 · {long_tier}: 1 · untiered: 1", "",
            f"- {underway} · Tier 3a · opus · high effort",
            "- Sort the manifest · Tier 3a · gpt-6 · low effort",
            "- Inspect the queue · Tier 3a · gpt-6 · xhigh effort",
            "- Fix the reader · Tier Tier 2 · gpt-6 · medium effort",
            f"- Backfill the ledger · {long_tier} · gpt-6 · high effort",
            "- Stabilize the import · untiered · codex default model · default effort",
            "",
        ])
        calls, remaining = markdown.split("## Recently Landed")
        landed_section, remaining = remaining.split("## Underway")
        underway_section, charted_section = remaining.split("## Charted Next")
        for section, title in ((calls, decision), (landed_section, landed),
                               (underway_section, underway), (charted_section, queued)):
            self.assertIn(f"- {title}", section)
        self.assertNotIn("private decision context", markdown)
        self.assertNotIn("private progress context", markdown)
        self.assertNotIn("private routing note", markdown)

    def test_stopped_lanes_leave_the_running_worker_counts_and_rows(self):
        self.enable(canvas=True)
        self.env.pop("FM_SLACK_TEST_BEARINGS_SNAPSHOT")
        self.env["FM_BEARINGS_NOW"] = "2026-07-11T18:00:00Z"
        data = self.home / "data"
        data.mkdir()
        work = self.home / "projects" / "work"
        work.mkdir(parents=True)
        state = self.state.parent
        (data / "backlog.md").write_text("""## In flight
- [ ] runner - Keep the lane moving (repo: sample) (kind: ship)
- [ ] parked-a - Hold for review A (repo: sample) (kind: ship)
- [ ] parked-b - Hold for review B (repo: sample) (kind: ship)
- [ ] gone-item - Torn down lane (repo: sample) (kind: ship)
- [ ] codex-done - Finished codex lane (repo: sample) (kind: ship)
- [ ] codex-paused - Wait on the release decision (repo: sample) (kind: ship)
- [ ] codex-live - Busy codex lane (repo: sample) (kind: ship)
- [ ] captain-held - Approve the release window (repo: sample) (kind: ship) (hold: owner decision pending) (hold-kind: captain)
""")
        for ident in ("runner", "parked-a", "parked-b"):
            (state / f"{ident}.meta").write_text(
                f"window=firstmate:fm-{ident}\nworktree={work}\nproject=sample\n"
                "harness=claude\nkind=ship\nmode=local-only\ntier=3a\nmodel=opus\neffort=high\n")
        for ident in ("parked-a", "parked-b"):
            (state / f"{ident}.review-park").write_text(
                f"pr=42\nhead=deadbeef\nparked_at={int(time.time())}\n")
        (state / "gone-item.meta").write_text(
            f"window=firstmate:fm-gone-item\nworktree={self.home / 'vanished'}\nproject=sample\n"
            "harness=claude\nkind=ship\nmode=local-only\ntier=3a\nmodel=opus\neffort=high\n")
        for ident, last in (("codex-done", "done: shipped PR 42"),
                            ("codex-paused", "paused: awaiting captain"),
                            ("captain-held", "working: staging the release"),
                            ("codex-live", "working: still editing")):
            (state / f"{ident}.meta").write_text(
                f"window=firstmate:fm-{ident}\nworktree={work}\nproject=sample\n"
                "harness=codex\nkind=ship\nmode=local-only\ntier=3a\nmodel=gpt-6\neffort=high\n")
            (state / f"{ident}.status").write_text(f"{last}\n")
        (state / "runner.status").write_text("working: step one\n")
        fakebin = self.home / "fakebin"
        fakebin.mkdir()
        for name, script in (
            ("tmux", 'case "$1" in display-message) echo %1;; list-windows) '
                     "printf '%s\\n' fm-runner fm-parked-a fm-parked-b fm-gone-item"
                     " fm-codex-done fm-codex-paused fm-codex-live fm-captain-held;; "
                     'capture-pane) echo "esc to interrupt";; esac'),
            ("no-mistakes", "exit 0"),
        ):
            stub = fakebin / name
            stub.write_text(f"#!/bin/sh\n{script}\n")
            stub.chmod(0o755)
        self.env["PATH"] = f"{fakebin}:{self.env['PATH']}"
        busy_event = str(Path(HELPER).with_name("fm-busy-event.sh"))
        generation = subprocess.check_output(
            [busy_event, "arm", state, "runner"], env=self.env, text=True).strip()
        subprocess.run(
            [busy_event, "apply", state, "runner", "busy", "--gen", generation,
             "--source", "claude-hook", "--event", "user-prompt-submit"],
            env=self.env, check=True, capture_output=True)

        self.command("bearings")
        markdown = self.canvas_body()
        self.assertEqual([line for line in markdown.splitlines() if line.startswith("## ")],
                         ["## Running Workers", "## Captain's Call", "## Recently Landed",
                          "## Underway", "## Charted Next", "## Firstmate commands"])
        workers, rest = markdown.split("## Captain's Call", 1)
        self.assertEqual(workers.splitlines(), [
            "## Running Workers", "",
            "Tier 3a: 2", "",
            "- Busy codex lane \u00b7 Tier 3a \u00b7 gpt-6 \u00b7 high effort",
            "- Keep the lane moving \u00b7 Tier 3a \u00b7 opus \u00b7 high effort",
            "",
        ])
        calls = rest.split("## Recently Landed", 1)[0]
        self.assertEqual(calls.count("- Approve the release window\n"), 1)
        underway = rest.split("## Underway", 1)[1]
        self.assertIn("- Hold for review A \u00b7 Waiting", underway)
        self.assertIn("- Hold for review B \u00b7 Waiting", underway)
        self.assertIn("- Torn down lane \u00b7 Status unavailable", underway)
        self.assertIn("- Finished codex lane \u00b7 Status unavailable", underway)

    def test_a_label_keeps_words_that_only_match_another_rows_id(self):
        self.enable(canvas=True)
        self.set_snapshot(
            secondmates=[{"id": "billing", "state": "active_child_work"}],
            decisions_open=[{"id": "billing/choose-plan", "key": "choose-plan", "owner": "billing",
                             "title": "Billing rollout: choose the plan"},
                            {"id": "billing/nameless", "key": "nameless", "owner": "billing",
                             "title": "nameless"}],
            in_flight=[{"id": "billing/rework-import", "name": "Fix the billing reconciliation",
                        "state": "working", "doing": "editing"},
                       {"id": "digest", "name": "Post the slack digest", "state": "working",
                        "doing": "editing"},
                       {"id": "billing/bare-child", "name": "billing/bare-child", "state": "blocked"},
                       {"id": "bare-id", "name": "bare-id", "state": "paused"}],
            landed=[{"id": "old-export", "what": "Shipped the billing export",
                     "artifact": "-", "owner": "(main)"}],
        )
        self.command("bearings")
        markdown = self.canvas_body()
        self.assertIn("Fix the billing reconciliation · In progress", markdown)
        self.assertIn(r"Billing rollout\: choose the plan", markdown)
        self.assertIn("Decision awaiting your input", markdown)
        self.assertIn("Shipped the billing export", markdown)
        self.assertIn("Post the slack · In progress", markdown)
        self.assertIn("Work item · Blocked", markdown)
        self.assertIn("Work item · Waiting", markdown)
        for private in ("bare-id", "bare-child", "nameless", "choose-plan", "rework-import"):
            self.assertNotIn(private, markdown)

    def test_debounces_events_and_uses_periodic_backstop_without_rewriting_unchanged(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.command("bearings")
        for empty in ("No workers running", "Nothing needs your action right now",
                      "No recent completions", "Nothing is underway",
                      "Nothing is queued"):
            self.assertIn(empty, self.canvas_body())
        self.set_snapshot(generated="later")
        self.elapse_canvas_check(periodic=True)
        started_at = time.time()
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls[2:]], ["/api/files.info"])
        self.assertEqual(self.calls[-1][1], {"file": "FBEARINGS"})
        receipt = json.loads(self.canvas.read_text())
        self.assertGreaterEqual(receipt["next_check"], started_at + 1800)
        self.assertGreaterEqual(receipt["next_event_check"], started_at + 300)

        self.set_snapshot(gates=[{"id": "new-id", "title": "Add an import"}])
        (self.state / "bearings-changed").touch()
        self.command("bearings")
        self.assertEqual(len(self.calls), 3)
        self.elapse_canvas_check()
        with ThreadPoolExecutor(2) as workers:
            list(workers.map(lambda _: self.command("bearings"), range(2)))
        self.assertEqual(len(self.calls), 5)
        self.assertEqual(self.calls[-1][1]["canvas_id"], "FBEARINGS")
        self.assertIn("Add an import", self.canvas_body())
        self.assertNotIn("new-id", self.canvas_body())

        self.set_snapshot(generated="even later", gates=[{"id": "other-id", "title": "Build the reader"}])
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertEqual(len(self.calls), 7)
        self.assertIn("Build the reader", self.canvas_body())

        self.set_snapshot(landed=[{"id": "other-id", "what": "Built the reader"}])
        self.elapse_canvas_check()
        self.command("bearings")
        self.assertEqual(len(self.calls), 7)
        (self.home / "data").mkdir()
        (self.home / "data" / "backlog.md").touch()
        self.command("bearings")
        self.assertEqual(len(self.calls), 9)
        self.assertIn("Built the reader", self.canvas_body())

    def test_missing_scope_is_reported_once_and_suspends_checks_until_reenable(self):
        self.enable(canvas=True)
        self.set_snapshot(contributions={"proven_clear": False, "checked": 0, "known": 1})
        self.behaviors[1] = (200, {"ok": False, "error": "missing_scope"})
        self.command("bearings")
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.command("drain")
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(self.command("status").stdout.count("canvases:write"), 1)
        self.enable(2, canvas=True)
        self.command("bearings")
        self.assertEqual(len(self.calls), 3)
        self.assertEqual(self.command("status").stdout, "")
        self.assertIn("No decision is recorded", self.canvas_body())
        self.assertIn("0 of 1", self.canvas_body())

    UNATTACHED = {"ok": True, "canvas_id": "FSTRAY", "warning": "failed_adding_canvas_to_tab"}
    CANVAS_EXISTS = {"ok": False, "error": "channel_canvas_already_exists"}
    DM_CANVAS = {"ok": True, "channel": {"id": "DTEST", "properties": {"canvas": {"file_id": "FOWNER"}}}}

    def test_a_refused_lookup_never_makes_a_second_canvas_in_its_own_generation(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.behaviors = {1: (200, self.UNATTACHED), 2: (503, {})}
        self.command("bearings")
        self.assertIn("did not confirm", self.command("status").stdout)
        self.assertEqual(json.loads(self.canvas.read_text())["created"], "FSTRAY")
        self.behaviors = {3: (200, {"ok": True, "channel": {"id": "DTEST", "properties": {}}})}
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls[2:]], ["/api/conversations.info"])
        self.assertEqual(json.loads(self.canvas.read_text())["created"], "FSTRAY")
        self.assertIn("no canvas on the paired DM", self.command("status").stdout)

    def test_a_canvas_slack_never_names_on_the_dm_is_remade_on_the_next_enable(self):
        self.enable(canvas=True)
        self.set_snapshot()
        bare = {"ok": True, "channel": {"id": "DTEST", "properties": {}}}
        self.behaviors = {1: (200, self.UNATTACHED), 2: (200, bare)}
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls],
                         ["/api/conversations.canvases.create", "/api/conversations.info"])
        self.assertEqual(json.loads(self.canvas.read_text())["created"], "FSTRAY")
        self.assertIn("no canvas on the paired DM", self.command("status").stdout)
        self.behaviors = {3: (200, bare)}
        self.enable(2, canvas=True)
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls[2:]],
                         ["/api/conversations.info", "/api/conversations.canvases.create",
                          "/api/canvases.edit"])
        self.assertEqual(self.calls[-1][1]["canvas_id"], "FBEARINGS")
        self.assertIn("Nothing is underway", self.canvas_body())
        self.assertEqual(self.command("status").stdout, "")

    def test_a_canvas_firstmate_did_not_create_is_left_alone(self):
        self.enable(canvas=True)
        self.set_snapshot()
        for create in (self.UNATTACHED, self.CANVAS_EXISTS):
            with self.subTest(create=create):
                self.canvas.unlink(missing_ok=True)
                self.calls.clear()
                self.behaviors = {1: (200, create), 2: (200, self.DM_CANVAS)}
                self.command("bearings")
                self.assertEqual([call[0] for call in self.calls],
                                 ["/api/conversations.canvases.create", "/api/conversations.info"])
                self.assertEqual(self.calls[1][1], {"channel": "DTEST"})
                self.assertNotIn("canvas_id", self.canvas.read_text())
                self.assertIn("not Firstmate's", self.command("status").stdout)
                self.elapse_canvas_check(periodic=True)
                self.command("bearings")
                self.assertEqual(len(self.calls), 2)

    def test_a_dm_with_no_canvas_of_its_own_waits_for_the_next_enable(self):
        self.enable(canvas=True)
        self.set_snapshot()
        for generation, info in enumerate((
                {"ok": True, "channel": {"id": "DTEST", "properties": {}}},
                {"ok": True, "channel": {"id": "DOTHER", "properties": {"canvas": {"file_id": "FOWNER"}}}}), start=2):
            with self.subTest(info=info):
                self.canvas.unlink(missing_ok=True)
                self.calls.clear()
                self.behaviors = {1: (200, self.CANVAS_EXISTS), 2: (200, info)}
                self.command("bearings")
                self.elapse_canvas_check(periodic=True)
                self.command("bearings")
                self.assertEqual(len(self.calls), 2)
                self.assertNotIn("canvas_id", self.canvas.read_text())
                self.assertIn("no canvas on the paired DM", self.command("status").stdout)
                # Nothing blocks the DM now, so Slack makes Firstmate's own.
                self.behaviors = {}
                self.enable(generation, canvas=True)
                self.command("bearings")
                self.assertEqual([call[0] for call in self.calls[2:]],
                                 ["/api/conversations.canvases.create", "/api/canvases.edit"])
                self.assertEqual(self.calls[-1][1]["canvas_id"], "FBEARINGS")
                self.assertEqual(self.command("status").stdout, "")

    def test_a_refused_lookup_reuses_the_canvas_slack_already_made(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.behaviors = {1: (200, self.UNATTACHED), 2: (503, {})}
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls],
                         ["/api/conversations.canvases.create", "/api/conversations.info"])
        self.assertIn("did not confirm", self.command("status").stdout)
        self.assertEqual(json.loads(self.canvas.read_text())["created"], "FSTRAY")
        self.behaviors = {3: (200, {"ok": True, "channel": {"id": "DTEST", "properties": {
            "canvas": {"file_id": "FSTRAY"}}}})}
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls[2:]],
                         ["/api/conversations.info", "/api/canvases.edit", "/api/canvases.edit"])
        self.assertEqual(self.calls[-1][1]["canvas_id"], "FSTRAY")
        self.assertEqual(self.command("status").stdout, "")

    def test_a_canvas_slack_no_longer_resolves_is_made_again(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.command("bearings")
        self.set_snapshot(gates=[{"id": "new-id", "title": "Add an import"}])
        self.behaviors = {3: (200, {"ok": False, "error": "canvas_not_found"})}
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertNotIn("canvas_id", self.canvas.read_text())
        self.assertIn("did not confirm", self.command("status").stdout)
        self.behaviors = {}
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls[3:]],
                         ["/api/conversations.canvases.create", "/api/canvases.edit"])
        self.assertIn("Add an import", self.canvas_body())
        self.assertEqual(self.command("status").stdout, "")

    def test_a_deleted_canvas_is_remade_on_a_check_with_nothing_new_to_write(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.command("bearings")
        self.behaviors = {3: (200, {"ok": False, "error": "file_not_found"})}
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls[2:]],
                         ["/api/files.info", "/api/conversations.canvases.create",
                          "/api/canvases.edit"])
        self.assertEqual(self.calls[2][1], {"file": "FBEARINGS"})
        self.assertEqual(self.calls[-1][1]["canvas_id"], "FBEARINGS")
        self.assertIn("Nothing is underway", self.canvas_body())
        self.assertEqual(self.command("status").stdout, "")

    def test_a_file_slack_calls_deleted_is_remade_too(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.command("bearings")
        self.behaviors = {3: (200, {"ok": False, "error": "file_deleted"})}
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls[2:]],
                         ["/api/files.info", "/api/conversations.canvases.create",
                          "/api/canvases.edit"])
        self.assertEqual(self.command("status").stdout, "")

    def test_a_failed_existence_check_keeps_slacks_code_and_claims_no_update(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.command("bearings")
        published = json.loads(self.canvas.read_text())
        failures = (((200, {"ok": False, "error": "access_denied"}), "access_denied"),
                    ((503, {}), "http_503"),
                    ((200, {"ok": False, "error": "Refused: xoxb-secret"}), "api_refused"),
                    ((200, TRUNCATED), "unconfirmed_response"),
                    ((200, NO_ANSWER), "timeout"))
        for behavior, code in failures:
            with self.subTest(code=code):
                self.calls.clear()
                self.behaviors = {1: behavior}
                self.elapse_canvas_check(periodic=True)
                self.command("bearings")
                self.assertEqual([call[0] for call in self.calls], ["/api/files.info"])
                receipt = json.loads(self.canvas.read_text())
                self.assertEqual((receipt["error"], receipt["error_code"]), ("check_failed", code))
                # The published canvas is kept, so the next check can clear this.
                for key in ("canvas_id", "digest"):
                    self.assertEqual(receipt[key], published[key])
                self.assertNotIn("secret", self.canvas.read_text())
                status = self.command("status").stdout
                self.assertIn(f"canvas is still there; its content had not changed ({code})", status)
                self.assertNotIn("update", status)
        self.behaviors = {}
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertEqual(self.command("status").stdout, "")
        self.assertNotIn("error_code", json.loads(self.canvas.read_text()))

    def test_status_names_the_canvas_step_that_failed(self):
        self.enable(canvas=True)
        self.set_snapshot()
        refused = (200, {"ok": False, "error": "ratelimited"})
        for behaviors, step in (({1: refused}, "the new canvas"),
                                ({1: (200, self.UNATTACHED), 2: refused}, "which canvas the paired DM carries"),
                                ({2: refused}, "the canvas update")):
            with self.subTest(step=step):
                self.canvas.unlink(missing_ok=True)
                self.calls.clear()
                self.behaviors = behaviors
                self.command("bearings")
                self.assertEqual(self.command("status").stdout,
                                 f"Firstmate canvas: Slack did not confirm {step} (ratelimited)\n")

    def test_a_42_character_canvas_error_reaches_status(self):
        self.enable(canvas=True)
        self.set_snapshot()
        # Listed on Slack's canvases.edit reference page.
        code = "free_teams_cannot_edit_standalone_canvases"
        self.behaviors = {2: (200, {"ok": False, "error": code})}
        self.command("bearings")
        self.assertEqual(json.loads(self.canvas.read_text())["error_code"], code)
        self.assertEqual(self.command("status").stdout,
                         f"Firstmate canvas: Slack did not confirm the canvas update ({code})\n")

    def test_a_missing_credential_is_not_reported_as_slacks_answer(self):
        self.enable(canvas=True)
        stubs = self.home / "stubs"
        stubs.mkdir()
        (stubs / "security").write_text("#!/bin/sh\nexit 44\n")
        (stubs / "security").chmod(0o755)
        # Without the fixture API the helper asks Keychain, which refuses before any request.
        del self.env["FM_SLACK_TEST_API"]
        self.env["PATH"] = f"{stubs}:{self.env['PATH']}"
        self.command("bearings")
        self.assertEqual(self.calls, [])
        self.assertEqual(json.loads(self.canvas.read_text())["error_code"], "credential_unavailable")
        self.assertIn("(credential_unavailable)", self.command("status").stdout)

    def test_a_record_from_before_codes_were_kept_still_reports(self):
        self.enable()
        receipt = json.loads(self.canvas.read_text())
        self.canvas.write_text(json.dumps({**receipt, "error": "update_failed"}))
        self.assertEqual(self.command("status").stdout,
                         "Firstmate canvas: Slack did not confirm the canvas update\n")

    def test_disable_between_create_and_edit_fences_the_body_and_keeps_the_canvas(self):
        self.enable(canvas=True)
        self.set_snapshot()

        def turn_off():
            self.marker.unlink()
            return {"ok": True, "canvas_id": "FBEARINGS"}

        self.behaviors[1] = (200, turn_off)
        self.command("bearings")
        self.assertEqual(len(self.calls), 1)
        self.command("bearings")
        self.assertEqual(self.command("status").stdout, "")
        self.enable(2, canvas=True)
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls],
                         ["/api/conversations.canvases.create", "/api/canvases.edit", "/api/canvases.edit"])
        self.assertEqual(self.calls[1][1]["canvas_id"], "FBEARINGS")

    def test_ambiguous_edit_rechecks_the_same_canvas_even_when_the_digest_reverts(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.command("bearings")
        initial = self.canvas_body()
        self.set_snapshot(gates=[{"id": "new-id", "title": "Add an import"}])
        self.behaviors[4] = (503, {})
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertIn("did not confirm", self.command("status").stdout)
        self.assertEqual(len(self.canvas_sections["FBEARINGS"]), 1)
        receipt = json.loads(self.canvas.read_text())
        self.assertNotIn("digest", receipt)
        self.assertLessEqual(receipt["next_check"], time.time())
        self.assertLessEqual(receipt["next_event_check"], time.time())
        self.set_snapshot()
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls],
                         ["/api/conversations.canvases.create"] + ["/api/canvases.edit"] * 5)
        self.assertEqual(self.canvas_body(), initial)
        self.assertEqual("".join(self.canvas_sections["FBEARINGS"]), initial)
        self.assertEqual(self.command("status").stdout, "")

    def test_a_failed_reset_leaves_the_published_body_on_the_normal_cadence(self):
        self.enable(canvas=True)
        self.set_snapshot()
        self.command("bearings")
        initial = self.canvas_body()
        self.set_snapshot(gates=[{"id": "new-id", "title": "Add an import"}])
        self.behaviors[3] = (503, {})
        self.elapse_canvas_check(periodic=True)
        self.command("bearings")
        self.assertIn("did not confirm", self.command("status").stdout)
        self.assertEqual("".join(self.canvas_sections["FBEARINGS"]), initial)
        self.assertGreater(json.loads(self.canvas.read_text())["next_check"], time.time() + 60)
        self.command("bearings")
        self.assertEqual([call[0] for call in self.calls],
                         ["/api/conversations.canvases.create"] + ["/api/canvases.edit"] * 2)


unittest.main(verbosity=2)
PY
