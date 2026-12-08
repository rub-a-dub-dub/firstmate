"""Synthetic Slack API, Socket Mode, and macOS Keychain for the CLI test."""

from collections import deque
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
from types import ModuleType
import sys
import urllib.request


fixture = Path(os.environ["SLACK_TEST_FIXTURE"])
app = "xapp-invented-fixture"
bot = "xoxb-invented-fixture"
challenge = "Firstmate pairing " + "aa" * 12

secrets.token_hex = lambda _size: "aa" * 12
real_run = subprocess.run


def provision(step, argv):
    with (fixture / "provision").open("a") as log:
        log.write(f"{step} {' '.join(argv)}\n")
    return subprocess.CompletedProcess(argv, int((fixture / f"fail-{step}").exists()))


def make_venv(argv):
    """Stand in for python -m venv: interpreter first, then ensurepip's bin/pip."""
    venv = Path(argv[-1])
    if "--clear" in argv and venv.exists():
        # EnvBuilder.clear_directory lists the path, following a symlink to it.
        for entry in venv.iterdir():
            shutil.rmtree(entry) if entry.is_dir() and not entry.is_symlink() else entry.unlink()
    if venv.is_symlink():
        # Only afterwards does create_if_needed refuse the symlinked path.
        provision("venv", argv)
        return subprocess.CompletedProcess(argv, 1)
    (venv / "bin").mkdir(parents=True, exist_ok=True)
    # Without --clear, venv's symlink_or_copy leaves an existing symlink alone.
    if not (venv / "bin/python3").is_symlink():
        (venv / "bin/python3").write_text("")
    if not (fixture / "fail-venv").exists():
        (venv / "bin/pip").write_text("")
    return provision("venv", argv)


def run(argv, **kwargs):
    assert all(app not in arg and bot not in arg for arg in argv)
    if argv[1:3] == ["-m", "venv"]:
        return make_venv(argv)
    if argv[1:4] == ["-m", "pip", "install"]:
        if not Path(argv[0]).is_file():
            raise FileNotFoundError(2, "No such file or directory", argv[0])
        return provision("pip", argv)
    if argv[-1] == "status" and (fixture / "stall-posting").exists():
        raise subprocess.TimeoutExpired(argv, kwargs["timeout"])
    if argv[0] != "/usr/bin/security":
        return real_run(argv, **kwargs)
    if argv[1] == "-i":
        assert kwargs["stdout"] == kwargs["stderr"] == subprocess.DEVNULL
        prefix, value = kwargs["input"].strip().rsplit(" ", 1)
        account = "app-token" if value == app else "bot-token"
        assert value in (app, bot)
        assert prefix == f"add-generic-password -U -s firstmate-slack -a {account} -w"
        if account == "bot-token" and (fixture / "fail-rotation").exists():
            return subprocess.CompletedProcess(argv, 1)
        (fixture / account).write_text(value)
        return subprocess.CompletedProcess(argv, 0)
    account = argv[-2]
    assert argv[1:] == ["find-generic-password", "-s", "firstmate-slack", "-a", account, "-w"]
    item = fixture / account
    return subprocess.CompletedProcess(argv, int(not item.exists()), item.read_text() if item.exists() else "")


subprocess.run = run


class Response:
    def __init__(self, result, **headers):
        self.result = result
        self.headers = headers

    def __enter__(self):
        return self

    def __exit__(self, *_args):
        pass

    def read(self, _limit):
        return json.dumps(self.result).encode()


class Slack:
    def open(self, request, timeout):
        assert timeout == 10
        if request.full_url == "https://slack.com/api/auth.test":
            assert request.get_header("Authorization") == f"Bearer {bot}"
            scopes = "im:history, chat:write, reactions:write"
            if not (fixture / "missing-file-scope").exists():
                scopes += ", files:read"
            headers = {} if (fixture / "no-scope-header").exists() else {"x-oauth-scopes": scopes}
            return Response({"ok": True, "team_id": "TTEST", "user_id": "UBOT", "bot_id": "BTEST"}, **headers)
        assert request.full_url == "https://slack.com/api/apps.connections.open"
        assert request.get_header("Authorization") == f"Bearer {app}"
        return Response({"ok": True, "url": "wss://fake.slack.com/link/?ticket=invented"})


urllib.request.build_opener = lambda _redirect: Slack()


class Socket:
    def __init__(self, url, **kwargs):
        assert url == "wss://fake.slack.com/link/?ticket=invented"
        assert kwargs["redirect_limit"] == 0
        self.frames = deque([{"type": "hello"}])
        self.event("wrong-user", user="USOMEONE")
        self.event("wrong-team", team="TOTHER")
        self.event("wrong-bot-install", bot_user="UOTHERBOT")
        self.event("channel", channel_type="channel")
        self.event("bot", bot_id="BOTHER")
        self.event("edit", subtype="message_changed")
        self.event("thread", thread_ts="1234.123456")
        self.event("wrong-challenge", text="unrelated text")
        if not (fixture / "invalid-only").exists():
            self.event("good", channel="DTEST")
        self.frames.append({"type": "disconnect"})
        self.acks = []

    def event(self, envelope_id, *, team="TTEST", bot_user="UBOT", **overrides):
        event = {"type": "message", "user": "UOWNER", "channel_type": "im",
                 "channel": "DWRONG", "text": challenge}
        event.update(overrides)
        self.frames.append({
            "type": "events_api", "envelope_id": envelope_id, "payload": {
                "type": "event_callback", "team_id": team, "api_app_id": "ATEST",
                "authorizations": [{"team_id": team, "user_id": bot_user, "is_bot": True}],
                "event": event,
            },
        })

    def settimeout(self, timeout):
        assert 0 < timeout <= 120

    def recv(self):
        return json.dumps(self.frames.popleft())

    def send(self, raw):
        self.acks.append(json.loads(raw)["envelope_id"])

    def close(self):
        (fixture / "acks").write_text("\n".join(self.acks))


websocket = ModuleType("websocket")
websocket.create_connection = Socket
websocket.WebSocketTimeoutException = type("WebSocketTimeoutException", (Exception,), {})
websocket.WebSocketException = type("WebSocketException", (Exception,), {})
sys.modules["websocket"] = websocket
