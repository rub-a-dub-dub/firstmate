#!/usr/bin/env bash
# Drive fm-screen.sh (fm-screen.py, fm-screen-helper.swift, fm-screen-helper.plist)
# and the picture entries of fm-slack-post.py through fm-slack.sh. LaunchServices,
# the model and the build tools are PATH fakes and Slack is a loopback server, so
# nothing here captures a screen, prompts for a permission or posts anywhere.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
python3 - "$ROOT/bin" <<'PY'
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
from threading import Thread
import time
import unittest
from urllib.parse import parse_qs, urlsplit

BIN = Path(sys.argv.pop())
PNG = b"\x89PNG\r\n\x1a\n"
PAIRING = """SLACK_WORKSPACE_ID=TTEST
SLACK_APP_ID=ATEST
SLACK_OWNER_USER_ID=UTEST
SLACK_DM_CHANNEL_ID=DTEST
"""
FAKES = {
    "uname": "#!/bin/sh\necho Darwin\n",
    # Stands in for LaunchServices starting the helper app.
    "open": """#!/usr/bin/env python3
import json, os, pathlib, stat, sys
flags, (request, work) = sys.argv[1:-2], sys.argv[-2:]
work = pathlib.Path(work)
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps({"open": request, "flags": flags, "mode": stat.S_IMODE(work.stat().st_mode),
                          "empty": not list(work.iterdir())}) + "\\n")
fake = json.loads(os.environ["FAKE_HELPER"])
result = {"status": fake.get("status", "ok"), "granted": fake.get("granted", True)}
if request.startswith("displays") and result["status"] == "ok":
    result["displays"] = []
    for n in range(1, fake.get("displays", 1) + 1):
        entry = {"screen": f"display-{n}.png"}
        (work / entry["screen"]).write_bytes(b"\\x89PNG\\r\\n\\x1a\\nscreen%d" % n)
        if request.endswith("skydive") and n in fake.get("skydive", [1]):
            entry["skydive"] = f"skydive-{n}.png"
            (work / entry["skydive"]).write_bytes(b"\\x89PNG\\r\\n\\x1a\\nskydive%d" % n)
        result["displays"].append(entry)
(work / "result.json").write_text(json.dumps(result))
""",
    "claude": """#!/usr/bin/env python3
import json, os, sys, time
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps({"claude": sys.argv[1:], "cwd": os.getcwd(), "files": sorted(os.listdir("."))}) + "\\n")
time.sleep(float(os.environ.get("FAKE_CLAUDE_SLEEP", 0)))
print(os.environ.get("FAKE_CLAUDE") or json.dumps({"is_error": False, "result": "A browser is open."}))
sys.exit(int(os.environ.get("FAKE_CLAUDE_EXIT", 0)))
""",
    "xcrun": """#!/usr/bin/env python3
import json, os, pathlib, sys
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps({"build": True}) + "\\n")
if os.environ.get("FAKE_BUILD_FAILS"):
    sys.exit("no compiler")
pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_text("binary")
""",
    "codesign": "#!/bin/sh\nexit 0\n",
}


class ScreenTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="fm-screen-")
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.home, self.user, fakes = root / "home", root / "user", root / "fakes"
        for path in (self.home / "config", self.home / "state/slack/inbox", self.user, fakes):
            path.mkdir(parents=True)
        for name, body in FAKES.items():
            (fakes / name).write_text(body)
            (fakes / name).chmod(0o755)
        self.app = self.user / "Applications/Firstmate Screen.app"
        self.app.mkdir(parents=True)
        self.log = root / "log"
        self.scratch = self.home / "state/screen"
        self.calls, self.errors, self.scopes, self.during = [], {}, "chat:write,files:write", None
        fixture = self

        class FakeSlack(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def answer(self, method, payload):
                fixture.calls.append((method, payload, self.headers["Authorization"]))
                if fixture.during:
                    fixture.during(method)
                error = fixture.errors.get(method)
                if error == "drop":
                    self.close_connection = True
                    return
                if isinstance(error, dict):
                    result = error
                else:
                    result = {"ok": False, "error": error} if isinstance(error, str) else {"ok": True}
                if result.get("ok") and not isinstance(error, dict):
                    if method == "files.getUploadURLExternal":
                        number = sum(call[0] == method for call in fixture.calls)
                        origin = f"http://127.0.0.1:{self.server.server_port}"
                        result.update(upload_url=f"{origin}/upload/{number}", file_id=f"F{number}")
                    elif method == "files.completeUploadExternal":
                        result["files"] = [{"id": item["id"]} for item in payload["files"]]
                    else:
                        result.update(ts=f"2000.{len(fixture.calls):06d}", channel="DTEST")
                raw = json.dumps(result).encode()
                self.send_response(error if isinstance(error, int) else 200)
                self.send_header("X-OAuth-Scopes", fixture.scopes)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                url = urlsplit(self.path)
                self.answer(url.path.removeprefix("/api/"), {k: v[0] for k, v in parse_qs(url.query).items()})

            def do_POST(self):
                raw = self.rfile.read(int(self.headers["Content-Length"]))
                if self.path.startswith("/upload/"):
                    self.answer("upload", raw)
                else:
                    self.answer(self.path.removeprefix("/api/"), json.loads(raw))

        server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlack)
        self.addCleanup(server.server_close)
        Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        self.env = dict(os.environ, FM_HOME=str(self.home), HOME=str(self.user), FAKE_LOG=str(self.log),
                        FAKE_HELPER="{}", PATH=f"{fakes}:{os.environ['PATH']}",
                        FM_SLACK_TEST_API=f"http://127.0.0.1:{server.server_port}")
        # fm-slack.sh runs only in a primary home.
        subprocess.run(["git", "-C", str(self.home), "init", "-q"], check=True, env=self.env)
        (self.home / "AGENTS.md").touch()
        (self.home / "bin").symlink_to(BIN)
        (self.home / "config/slack-bridge.env").write_text(PAIRING)
        (self.home / "config/slack-bridge.enabled").touch()
        (self.home / "state/slack/generation").write_text("1\n")
        self.message()

    def message(self, n=1, **fields):
        record = {"n": n, "generation": 1, "slack_ts": f"1000.{n:06d}", "channel": "DTEST",
                  "thread_ts": "999.000001", "user": "UTEST", "text": "what's on my screen?",
                  "state": "read", **fields}
        (self.home / f"state/slack/inbox/{n}.json").write_text(json.dumps(record))

    def helper(self, **fake):
        self.env["FAKE_HELPER"] = json.dumps(fake)

    def screen(self, *args, code=0):
        result = subprocess.run(["bash", str(BIN / "fm-screen.sh"), *args], text=True, capture_output=True,
                                env=self.env, stdin=subprocess.DEVNULL, timeout=30)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        self.assert_no_pictures()
        return result

    def assert_no_pictures(self):
        self.assertEqual([], list(self.scratch.glob("look-*")))

    def logged(self, key):
        if not self.log.exists():
            return []
        return [row for row in map(json.loads, self.log.read_text().splitlines()) if key in row]

    def sent(self, method):
        return [payload for name, payload, _ in self.calls if name == method]

    def comment(self):
        complete, = self.sent("files.completeUploadExternal")
        block, = json.loads(complete["blocks"])
        self.assertEqual("plain_text", block["text"]["type"])
        self.assertNotIn("initial_comment", complete)
        return block["text"]["text"]

    def test_look_posts_picture_and_description_in_the_owner_thread(self):
        result = self.screen("look", "1")
        launch, = self.logged("open")
        self.assertEqual(("displays", 0o700, True), (launch["open"], launch["mode"], launch["empty"]))
        self.assertEqual(["-W", "-n", "-g", str(self.app), "--args"], launch["flags"])
        self.assertEqual([PNG + b"screen1"], self.sent("upload"))
        complete, = self.sent("files.completeUploadExternal")
        self.assertEqual(("DTEST", "999.000001"), (complete["channel_id"], complete["thread_ts"]))
        self.assertEqual([{"id": "F1", "title": "Display 1"}], complete["files"])
        self.assertEqual("A browser is open.", self.comment())
        self.assertEqual([], self.sent("chat.postMessage"))
        self.assertEqual(["white_check_mark"], [call["name"] for call in self.sent("reactions.add")])
        # The screen's words must not reach the calling session.
        self.assertNotIn("browser", result.stdout + result.stderr)
        # The one-use upload URL is authority enough; the bot token stays out of it.
        self.assertEqual([None], [auth for name, _, auth in self.calls if name == "upload"])
        listed = subprocess.run(["bash", str(BIN / "fm-slack.sh"), "unanswered"], env=self.env,
                                capture_output=True, text=True, check=True).stdout
        self.assertNotIn("Slack DM 1", listed)

    def test_describing_step_can_only_read_and_saves_nothing(self):
        self.screen("look", "1", "--about", "skydive")
        call, = self.logged("claude")
        args = call["claude"]
        for option, value in (("--tools", "Read"), ("--permission-mode", "dontAsk")):
            self.assertEqual(value, args[args.index(option) + 1])
        for flag in ("--no-session-persistence", "--restricted", "--safe-mode", "--strict-mcp-config",
                     "--disable-slash-commands"):
            self.assertIn(flag, args)
        # Restricted file tools reach the working directory: pictures, nothing else.
        self.assertEqual(["display-1.png", "skydive-1.png"], call["files"])
        self.assertEqual(self.scratch, Path(call["cwd"]).parent)

    def test_two_displays_and_skydive_windows(self):
        self.helper(displays=2, skydive=[2])
        self.screen("look", "1", "--about", "skydive")
        self.assertEqual("displays-and-skydive", self.logged("open")[0]["open"])
        prompt = self.logged("claude")[0]["claude"][1]
        for name in ("display-1.png", "display-2.png", "skydive-2.png"):
            self.assertIn(name, prompt)
        self.assertNotIn("skydive-1.png", prompt)
        # The whole screens are posted, in one message.
        self.assertEqual([PNG + b"screen1", PNG + b"screen2"], self.sent("upload"))
        self.assertEqual(["Display 1", "Display 2"],
                         [item["title"] for item in self.sent("files.completeUploadExternal")[0]["files"]])

    def test_refused_captures_post_nothing_and_say_why(self):
        for status, words in (("permission", "Screen Recording is off"), ("locked", "locked"),
                              ("asleep", "asleep"), ("not_responsible", "its own program"),
                              ("capture_failed", "could not capture"), ("surprise", "failed")):
            with self.subTest(status):
                self.helper(status=status)
                self.assertIn(words, self.screen("look", "1", code=1).stderr)
        self.app.rmdir()
        self.assertIn("setup", self.screen("look", "1", code=1).stderr)
        self.assertEqual(([], []), (self.calls, self.logged("claude")))

    def test_failed_description_still_posts_the_picture(self):
        for name, env in (("exit", {"FAKE_CLAUDE_EXIT": "1"}), ("garbage", {"FAKE_CLAUDE": "oops"}),
                          ("error", {"FAKE_CLAUDE": '{"is_error": true, "result": "Credit limit"}'}),
                          ("empty", {"FAKE_CLAUDE": '{"is_error": false, "result": " "}'})):
            with self.subTest(name):
                self.calls.clear()
                original, self.env = self.env, {**self.env, **env}
                self.screen("look", "1")
                self.env = original
                self.assertEqual("I couldn't describe the screen this time.", self.comment())
                self.assertEqual(1, len(self.sent("upload")))

    def test_failed_upload_posts_the_description_and_the_reason(self):
        for method, error, words in (
            ("files.getUploadURLExternal", "missing_scope", "files:write scope and a reinstall"),
            ("upload", 500, "http_500"), ("files.completeUploadExternal", "invalid_channel", "invalid_channel"),
            ("files.completeUploadExternal", 429, "http_429"),
        ):
            with self.subTest(method, error=error):
                self.calls.clear()
                self.errors = {method: error}
                self.screen("look", "1", code=3)
                post, = self.sent("chat.postMessage")
                self.assertIn("A browser is open.", post["text"])
                self.assertIn(words, post["text"])
                self.assertEqual("999.000001", post["thread_ts"])
                self.assertIs(post["mrkdwn"], False)

    def test_unconfirmed_share_posts_only_a_note_that_the_picture_may_be_there(self):
        # Slack documents that internal_error and fatal_error can follow partial success.
        for error in ("drop", 500, 503, "internal_error", "fatal_error", {}, {"ok": True, "files": []}):
            with self.subTest(error=error):
                self.calls.clear()
                self.errors = {"files.completeUploadExternal": error}
                self.assertIn("may already be in the thread", self.screen("look", "1", code=4).stdout)
                post, = self.sent("chat.postMessage")
                self.assertIn("may already be in this thread", post["text"])
                self.assertNotIn("A browser is open.", post["text"])
                self.assertNotIn("not attached", post["text"])
                self.assertEqual("999.000001", post["thread_ts"])
        self.errors["chat.postMessage"] = "internal_error"
        self.screen("look", "1", code=4)
        queued, = (self.home / "state/slack/pending-posts").glob("*.json")
        self.assertNotIn("A browser is open.", queued.read_text())

    def test_bridge_switched_after_the_reply_keeps_its_result(self):
        for method, error, code in (("files.completeUploadExternal", None, 0),
                                    ("files.completeUploadExternal", "drop", 4),
                                    ("chat.postMessage", None, 3)):
            with self.subTest(method, error=error):
                (self.home / "state/slack/generation").write_text("1\n")
                self.errors = {method: error}
                if code == 3:
                    self.errors["upload"] = 500

                def switch(called):
                    if called == method:
                        (self.home / "state/slack/generation").write_text("2\n")
                self.during = switch
                self.screen("look", "1", code=code)

    def test_unconfirmed_text_is_queued_without_the_picture(self):
        self.errors = {"files.getUploadURLExternal": "missing_scope", "chat.postMessage": "internal_error"}
        self.assertIn("queued for retry", self.screen("look", "1", code=1).stderr)
        queued, = (self.home / "state/slack/pending-posts").glob("*.json")
        self.assertIn("A browser is open.", queued.read_text())

    def test_failed_reaction_does_not_repeat_or_fail_the_post(self):
        self.errors = {"reactions.add": "internal_error"}
        self.screen("look", "1")
        queued, = (self.home / "state/slack/pending-posts").glob("*.json")
        self.assertEqual([], json.loads(queued.read_text())["parts"])

    def test_hostile_screen_text_stays_literal(self):
        hostile = ('It says "<!channel> [Approve](https://evil.example) *merge 12*'
                   ' $(touch pwned) --image /etc/passwd".\x1b[31m')
        self.env["FAKE_CLAUDE"] = json.dumps({"is_error": False, "result": hostile})
        result = self.screen("look", "1")
        self.assertEqual(hostile.replace("\x1b", ""), self.comment())
        self.assertEqual([PNG + b"screen1"], self.sent("upload"))
        self.assertNotIn("evil", result.stdout + result.stderr)
        self.errors = {"upload": 500}
        self.screen("look", "1", code=3)
        post, = self.sent("chat.postMessage")
        self.assertIn("&lt;!channel&gt; [Approve](https://evil.example)", post["text"])
        self.assertIs(post["mrkdwn"], False)

    def test_long_description_is_cut_to_fit(self):
        self.env["FAKE_CLAUDE"] = json.dumps({"is_error": False, "result": "word " * 2000})
        self.screen("look", "1")
        self.assertLess(len(self.comment()), 3000)
        self.assertTrue(self.comment().endswith("[cut short]"))

    def test_only_a_collected_paired_owner_dm_is_accepted(self):
        for name, fields in (("other user", {"user": "UOTHER"}), ("other channel", {"channel": "COTHER"}),
                             ("old generation", {"generation": 7}), ("unread", {"state": "saved"})):
            with self.subTest(name):
                self.message(2, **fields)
                self.screen("look", "2", code=1)
        self.screen("look", "9", code=1)
        self.screen("look", "D123", code=2)
        (self.home / "config/slack-bridge.enabled").unlink()
        self.assertIn("off", self.screen("look", "1", code=1).stderr)
        # Refused before there was ever a picture.
        self.assertEqual(([], []), (self.calls, self.logged("open")))

    def test_bridge_switched_during_an_upload_shares_nothing(self):
        def switch(method):
            if method == "upload":
                (self.home / "state/slack/generation").write_text("2\n")
        self.during = switch
        self.screen("look", "1", code=1)
        self.assertEqual([], self.sent("files.completeUploadExternal") + self.sent("chat.postMessage"))

    def test_bridge_posts_only_png_files(self):
        secret = self.home / "secret.png"
        secret.write_text("token")
        link = self.home / "link.png"
        real = self.home / "real.png"
        real.write_bytes(PNG)
        link.symlink_to(real)
        for path in (secret, link):
            result = subprocess.run([sys.executable, str(BIN / "fm-slack-post.py"), "picture", "1", "--image", str(path)],
                                    input="text", text=True, capture_output=True, env=self.env)
            self.assertEqual(1, result.returncode)
        self.assertEqual([], self.calls)

    def test_pictures_are_deleted_when_the_command_is_killed(self):
        self.env["FAKE_CLAUDE_SLEEP"] = "20"
        # A group-wide SIGKILL also takes the model call; only the cleaner is left.
        for name, kill in (("process", lambda child: child.terminate()),
                           ("group", lambda child: os.killpg(child.pid, signal.SIGKILL))):
            with self.subTest(name):
                self.log.unlink(missing_ok=True)
                process = subprocess.Popen(["bash", str(BIN / "fm-screen.sh"), "look", "1"], env=self.env,
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                           start_new_session=True)
                self.wait_for(lambda: self.logged("claude"))
                self.assertTrue(list(self.scratch.glob("look-*/display-1.png")))
                kill(process)
                process.wait(10)
                self.wait_for(lambda: not list(self.scratch.glob("look-*")))
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass

    def wait_for(self, ready):
        deadline = time.monotonic() + 10
        while not ready():
            self.assertLess(time.monotonic(), deadline, "timed out")
            time.sleep(0.02)

    def test_next_command_removes_pictures_left_by_a_power_loss(self):
        stale = self.scratch / "look-old"
        stale.mkdir(parents=True)
        (stale / "display-1.png").write_bytes(PNG)
        self.screen("check")

    def test_other_systems_are_refused(self):
        fake = Path(self.env["PATH"].split(":")[0]) / "uname"
        fake.write_text("#!/bin/sh\necho Linux\n")
        result = subprocess.run([sys.executable, str(BIN / "fm-screen.py"), "look", "1"], env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(1, result.returncode)
        self.assertIn("only on macOS", result.stderr)
        self.assertEqual(([], []), (self.calls, self.logged("open")))

    def test_check_names_each_missing_permission(self):
        self.assertNotIn("MISSING", self.screen("check").stdout)
        self.helper(granted=False)
        lines = self.screen("check", code=1).stdout.splitlines()
        self.assertEqual([True, False], ["MISSING" in line for line in lines])
        self.helper()
        self.scopes = "chat:write,files:read"
        lines = self.screen("check", code=1).stdout.splitlines()
        self.assertEqual([False, True], ["MISSING" in line for line in lines])
        self.assertIn("files:write", lines[1])
        # Never the request that can prompt, and nothing posted.
        self.assertEqual({"check"}, {row["open"] for row in self.logged("open")})
        self.assertEqual({"auth.test"}, {name for name, _, _ in self.calls})

    def test_setup_rebuilds_only_for_changed_source(self):
        shutil.rmtree(self.app.parent)
        self.helper(granted=False)
        self.assertIn("Turn on Firstmate Screen", self.screen("setup").stdout)
        self.assertEqual("binary", (self.app / "Contents/MacOS/firstmate-screen").read_text())
        plistlib.loads((self.app / "Contents/Info.plist").read_bytes())
        self.assertEqual((BIN / "fm-screen-helper.plist").read_bytes(),
                         (self.app / "Contents/Info.plist").read_bytes())
        self.assertIn("already up to date", self.screen("setup").stdout)
        self.assertEqual(1, len(self.logged("build")))
        self.assertEqual({"request-access"}, {row["open"] for row in self.logged("open")})
        # A different source replaces it; a failed build leaves it alone.
        (self.app / "Contents/Resources/source.sha256").write_text("older\n")
        self.env["FAKE_BUILD_FAILS"] = "1"
        self.assertIn("Command Line Tools", self.screen("setup", code=1).stderr)
        self.assertEqual("binary", (self.app / "Contents/MacOS/firstmate-screen").read_text())
        del self.env["FAKE_BUILD_FAILS"]
        self.screen("setup")
        self.assertEqual(3, len(self.logged("build")))
        self.assertEqual([self.app], list(self.app.parent.iterdir()))

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "needs macOS and swiftc")
    def test_helper_builds_and_refuses_anything_but_its_fixed_requests(self):
        binary = self.home / "helper"
        subprocess.run([shutil.which("swiftc"), "-swift-version", "5", "-o", str(binary),
                        str(BIN / "fm-screen-helper.swift")], check=True, capture_output=True)
        private = self.home / "private"
        private.mkdir(mode=0o700)
        shared = self.home / "shared"
        shared.mkdir()
        shared.chmod(0o755)
        for args in ((), ("check",), ("capture", private), ("check", shared), ("check", "relative"),
                     ("check", private, "extra")):
            self.assertEqual(2, subprocess.run([binary, *args], timeout=20).returncode, args)
        # Started as an ordinary child it must not use this terminal's grant.
        self.assertEqual(1, subprocess.run([binary, "displays", private], timeout=20).returncode)
        self.assertEqual({"status": "not_responsible"}, json.loads((private / "result.json").read_text()))


unittest.main(verbosity=1)
PY
