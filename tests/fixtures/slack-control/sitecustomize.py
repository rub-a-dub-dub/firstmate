"""Synthetic Slack API, Socket Mode, and macOS Keychain for the CLI test."""

from collections import deque
from configparser import ConfigParser
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
from types import ModuleType
import sys
import urllib.request
import venv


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
    target = Path(argv[-1])
    if "--clear" in argv and target.exists():
        # EnvBuilder.clear_directory lists the path, following a symlink to it.
        for entry in target.iterdir():
            shutil.rmtree(entry) if entry.is_dir() and not entry.is_symlink() else entry.unlink()
    if target.is_symlink():
        # Only afterwards does create_if_needed refuse the symlinked path.
        provision("venv", argv)
        return subprocess.CompletedProcess(argv, 1)
    venv.create(target, symlinks=True)
    if not (fixture / "fail-venv").exists():
        (target / "bin/pip").touch()
    return provision("venv", argv)


def run(argv, **kwargs):
    assert all(app not in arg and bot not in arg for arg in argv)
    if argv[1:3] == ["-m", "venv"]:
        return make_venv(argv)
    pip_args = argv[2:] if argv[1:2] == ["-I"] else argv[1:]
    if pip_args[:3] == ["-m", "pip", "install"]:
        if not Path(argv[0]).is_file():
            raise FileNotFoundError(2, "No such file or directory", argv[0])
        result = provision("pip", argv)
        config = ConfigParser()
        config.read(os.environ.get("PIP_CONFIG_FILE", os.devnull))
        target = os.environ.get("PIP_TARGET") or config.get("install", "target", fallback="")
        if target:
            if "--prefix" in pip_args:
                return subprocess.CompletedProcess(argv, 1)
            Path(target).mkdir()
            return result
        if not result.returncode:
            location = Path(real_run(
                [argv[0], "-IB", "-c", "import sysconfig; print(sysconfig.get_path('purelib'))"],
                check=True, capture_output=True, text=True,
            ).stdout.strip())
            # Python distributions may reserve sitecustomize in the standard library.
            shutil.copyfile(__file__, location / "fm_slack_test_site.py")
            (location / "fm_slack_test_site.pth").write_text("import fm_slack_test_site\n")
        return result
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
    def __init__(self, result):
        self.result = result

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
            return Response({"ok": True, "team_id": "TTEST", "user_id": "UBOT", "bot_id": "BTEST"})
        assert request.full_url == "https://slack.com/api/apps.connections.open"
        assert request.get_header("Authorization") == f"Bearer {app}"
        return Response({"ok": True, "url": "wss://fake.slack.com/link/?ticket=invented"})


urllib.request.build_opener = lambda _redirect: Slack()


class Socket:
    def __init__(self, url, **kwargs):
        assert url == "wss://fake.slack.com/link/?ticket=invented"
        assert kwargs["open_timeout"] == 10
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

    def __enter__(self):
        return self

    def __exit__(self, *_args):
        (fixture / "acks").write_text("\n".join(self.acks))

    def recv(self, *, timeout):
        assert 0 < timeout <= 120
        if (fixture / "socket-timeout").exists():
            raise TimeoutError
        if (fixture / "socket-closed").exists():
            raise exceptions.ConnectionClosedOK
        return json.dumps(self.frames.popleft())

    def send(self, raw):
        self.acks.append(json.loads(raw)["envelope_id"])

private_venv = Path(os.environ["FM_HOME"]).resolve() / "state/slack/venv"
if (Path(sys.prefix) == private_venv and sys.flags.isolated
        and not (fixture / "missing-dependency").exists()):
    package = ModuleType("websockets")
    package.__path__ = []
    sync = ModuleType("websockets.sync")
    sync.__path__ = []
    exceptions = ModuleType("websockets.exceptions")
    exceptions.WebSocketException = type("WebSocketException", (Exception,), {})
    exceptions.ConnectionClosedOK = type("ConnectionClosedOK", (exceptions.WebSocketException,), {})
    client = ModuleType("websockets.sync.client")
    client.connect = Socket
    for module in (package, sync, exceptions, client):
        module.__file__ = __file__
        sys.modules[module.__name__] = module
    if (fixture / "foreign-dependency").exists():
        client.__file__ = str(fixture / "foreign-dependency")
else:
    sys.modules["websockets"] = None
