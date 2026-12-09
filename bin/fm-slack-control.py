#!/usr/bin/env python3
"""Attended setup and home-local switch for bin/fm-slack.sh.

Internal: pair <pair-lock-fd> (only the venv re-exec of an attended pair,
which carries the held pair lock into the private Slack venv).
"""

import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import select
import signal
import subprocess
import sys
import tempfile
import termios
import time
from urllib.error import URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


CONFIG_FIELDS = {
    "SLACK_WORKSPACE_ID": r"T[A-Z0-9]+",
    "SLACK_APP_ID": r"A[A-Z0-9]+",
    "SLACK_OWNER_USER_ID": r"[UW][A-Z0-9]+",
    "SLACK_DM_CHANNEL_ID": r"D[A-Z0-9]+",
}
TOKEN_PREFIXES = {"app-token": "xapp", "bot-token": "xoxb"}
KEYCHAIN = "/usr/bin/security"
SERVICE = "firstmate-slack"
PAIR_SECONDS = 120
HEARTBEAT_SECONDS = 60
BIN = Path(__file__).resolve().parent


class Refused(Exception):
    """An expected failure whose message is safe to print."""


def valid_token(account, token):
    # This alphabet also makes the private security -i command unambiguous.
    return re.fullmatch(TOKEN_PREFIXES[account] + r"-[A-Za-z0-9-]{1,1024}", token)


def read_key(account):
    result = subprocess.run(
        [KEYCHAIN, "find-generic-password", "-s", SERVICE, "-a", account, "-w"],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        text=True, timeout=15, check=False,
    )
    token = result.stdout.rstrip("\n")
    if result.returncode or not valid_token(account, token):
        raise Refused(f"Keychain item {account} is unavailable or invalid")
    return token


def write_key(account, token):
    if not valid_token(account, token):
        raise Refused(f"invalid Slack {account}")
    # A single command on a private pipe, with no verbose or echo output.
    # security -i returns the status of that command when the pipe closes.
    result = subprocess.run(
        [KEYCHAIN, "-i"],
        input=f"add-generic-password -U -s {SERVICE} -a {account} -w {token}\n",
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        text=True, timeout=15, check=False,
    )
    if result.returncode or read_key(account) != token:
        raise Refused(f"could not store and verify Keychain item {account}")


@contextlib.contextmanager
def terminal():
    if not sys.stdin.isatty():
        raise Refused("run pair or enable directly at the controlling terminal")
    try:
        tty = open("/dev/tty", "r+b", buffering=0)
    except OSError:
        raise Refused("run pair or enable directly at the controlling terminal") from None
    with tty:
        if os.tcgetpgrp(tty.fileno()) != os.getpgrp():
            raise Refused("run pair or enable in the terminal foreground")
        yield tty


def tty_line(tty, prompt, *, hidden=False, deadline=None):
    fd = tty.fileno()
    previous = termios.tcgetattr(fd)
    try:
        if hidden:
            no_echo = previous.copy()
            no_echo[3] &= ~(termios.ECHO | termios.ECHONL)
            termios.tcsetattr(fd, termios.TCSAFLUSH, no_echo)
        else:
            termios.tcflush(fd, termios.TCIFLUSH)
        tty.write(prompt.encode())
        if deadline is not None:
            remaining = max(0, deadline - time.monotonic())
            if not select.select([tty], [], [], remaining)[0]:
                raise Refused("pairing window expired")
        line = tty.readline(4096)
    finally:
        if hidden:
            termios.tcsetattr(fd, termios.TCSAFLUSH, previous)
            tty.write(b"\n")
    if not line.endswith(b"\n"):
        raise Refused("terminal input ended or exceeded its limit")
    return line[:-1].decode("ascii", errors="replace")


def atomic_write(path, text):
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as tmp:
        temp_path = Path(tmp.name)
        try:
            tmp.write(text)
            tmp.close()
            temp_path.replace(path)
        finally:
            temp_path.unlink(missing_ok=True)


@contextlib.contextmanager
def control_lock(path, *, wait=False, inherited_fd=None):
    for directory in (path.parent.parent, path.parent):
        if directory.is_symlink() or (directory.exists() and not directory.is_dir()):
            raise Refused("the Slack state path is not a real directory")
        directory.mkdir(exist_ok=True)
    fd = inherited_fd
    if fd is None:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        if inherited_fd is not None:
            if not os.path.samestat(os.fstat(fd), os.lstat(path)):
                raise Refused("invalid Slack setup lock")
            os.set_inheritable(fd, False)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
        except BlockingIOError:
            raise Refused("another Slack setup command is running") from None
        yield fd
    finally:
        os.close(fd)


def read_binding(path):
    try:
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 4096:
            raise ValueError
        pairs = [line.split("=", 1) for line in path.read_text().splitlines()]
        binding = dict(pairs)
        if len(pairs) == len(CONFIG_FIELDS) and valid_binding(binding):
            return binding
    except (OSError, ValueError):
        pass
    raise Refused("Slack is unpaired or its binding is invalid; run pair")


def valid_binding(binding):
    return binding.keys() == CONFIG_FIELDS.keys() and all(
        re.fullmatch(pattern, binding[key]) for key, pattern in CONFIG_FIELDS.items()
    )


def listener_running(pid, heartbeat):
    if type(pid) is not int or pid < 1 or heartbeat is None:
        return False
    if time.time() - heartbeat > HEARTBEAT_SECONDS:
        return False
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def slack_api(method, token):
    request = Request(
        f"https://slack.com/api/{method}", data=b"",
        headers={"Authorization": f"Bearer {token}",
                 "Content-Type": "application/x-www-form-urlencoded"},
    )
    try:
        with build_opener(NoRedirect()).open(request, timeout=10) as response:
            result = json.loads(response.read(64 * 1024))
        if isinstance(result, dict) and result.get("ok") is True:
            return result
    except (URLError, OSError, ValueError):
        pass
    raise Refused(f"Slack {method} failed; check the app and token setup")


def pairing_channel(envelope, owner, challenge, team, bot):
    if (envelope.get("type") != "events_api"
            or not isinstance(envelope.get("envelope_id"), str) or not envelope["envelope_id"]):
        return None
    payload = envelope.get("payload")
    if not isinstance(payload, dict) or payload.get("type") != "event_callback":
        return None
    if payload.get("team_id") != team or payload.get("is_ext_shared_channel"):
        return None
    authorizations = payload.get("authorizations")
    if not isinstance(authorizations, list) or not any(
        isinstance(auth, dict) and auth.get("team_id") == team
        and auth.get("user_id") == bot and auth.get("is_bot") is True
        for auth in authorizations
    ):
        return None
    event = payload.get("event")
    if not isinstance(event, dict) or (
        event.get("type") != "message" or event.get("channel_type") != "im"
        or event.get("user") != owner or owner == bot or event.get("text") != challenge
        or any(field in event for field in ("subtype", "bot_id", "bot_profile", "app_id", "thread_ts"))
    ):
        return None
    binding = {
        "SLACK_WORKSPACE_ID": team,
        "SLACK_APP_ID": payload.get("api_app_id"),
        "SLACK_OWNER_USER_ID": owner,
        "SLACK_DM_CHANNEL_ID": event.get("channel"),
    }
    if all(isinstance(value, str) for value in binding.values()) and valid_binding(binding):
        return binding
    return None


def pairing_socket(venv):
    try:
        import websockets
        from websockets import exceptions
        from websockets.sync import client
        socket_api = client.connect, exceptions.WebSocketException
    except (ImportError, AttributeError):
        raise Refused("could not load the private Slack pairing dependencies") from None
    for module in (websockets, exceptions, client):
        path = getattr(module, "__file__", None)
        if not path or not Path(path).resolve().is_relative_to(venv):
            raise Refused("Slack pairing dependencies must come from the private Slack venv")
    return socket_api


def pairing_candidate(tty, owner, app_token, bot_token, socket_api):
    connect, socket_error = socket_api
    identity = slack_api("auth.test", bot_token)
    team, bot = identity.get("team_id"), identity.get("user_id")
    if not all(isinstance(value, str) and value for value in (team, bot, identity.get("bot_id"))):
        raise Refused("the bot token did not identify a workspace bot")
    url = slack_api("apps.connections.open", app_token).get("url")
    try:
        parsed = urlsplit(url)
        if (parsed.scheme != "wss" or not parsed.hostname.endswith(".slack.com")
                or parsed.username is not None or parsed.port not in (None, 443)):
            raise ValueError
    except (AttributeError, ValueError):
        raise Refused("Slack returned an invalid Socket Mode address") from None

    deadline = time.monotonic() + 20
    challenge = "Firstmate pairing " + secrets.token_hex(12)
    try:
        # The synchronous client makes a single handshake without following redirects.
        with connect(url, open_timeout=10) as ws:
            announced = False
            while (remaining := deadline - time.monotonic()) > 0:
                raw = ws.recv(timeout=remaining)
                if not raw:
                    break
                try:
                    envelope = json.loads(raw)
                except ValueError:
                    continue
                if not isinstance(envelope, dict):
                    continue
                if envelope.get("type") == "hello" and not announced:
                    deadline = time.monotonic() + PAIR_SECONDS
                    tty.write(f"Within {PAIR_SECONDS} seconds, DM the Firstmate bot exactly:\n{challenge}\n".encode())
                    announced = True
                if envelope.get("type") == "disconnect":
                    break
                envelope_id = envelope.get("envelope_id")
                if isinstance(envelope_id, str) and envelope_id:
                    ws.send(json.dumps({"envelope_id": envelope_id}))
                if announced:
                    binding = pairing_channel(envelope, owner, challenge, team, bot)
                    if binding:
                        return binding
    except TimeoutError:
        raise Refused("pairing window expired") from None
    except (OSError, socket_error):
        raise Refused("Slack pairing socket disconnected; run pair again") from None
    raise Refused("Slack pairing ended without receiving the challenge")


class Bridge:
    def __init__(self, home):
        self.marker = home / "config/slack-bridge.enabled"
        self.config = home / "config/slack-bridge.env"
        self.state = home / "state/slack"
        self.listener_status = self.state / "status.json"
        self.switch_sweep = self.state / "sweep.json"
        self.switch_lock = self.state / "switch.lock"
        self.pair_lock = self.state / "pair.lock"
        self.listener = BIN / "fm-procevent-slack.sh"
        self.sweeper = BIN / "fm-slack-listen.py"
        self.poster = BIN / "fm-slack-post.py"
        self.requirements = BIN / "fm-slack-requirements.txt"
        self.venv = self.state / "venv"

    def listener_command(self, verb):
        if verb == "retire" and not self.listener.is_file():
            return
        try:
            result = subprocess.run(
                [str(self.listener), verb], stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                timeout=30, check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            raise Refused(f"could not {verb} the Slack listener") from None
        if result.returncode:
            raise Refused(f"could not {verb} the Slack listener")

    def sweep(self):
        # Retention must not depend on a live listener, so each switch runs the
        # same bounded sweep. A failure here never blocks the switch, so the
        # result is recorded for status instead of raising.
        if not self.sweeper.is_file():
            return
        ok = False
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            ok = not subprocess.run(
                [sys.executable, "-I", str(self.sweeper), "sweep"], stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                timeout=30, check=False,
            ).returncode
        with contextlib.suppress(OSError):
            atomic_write(self.switch_sweep, json.dumps({"ok": ok, "at": int(time.time())}) + "\n")

    def venv_python(self):
        # A rebuild clears this path, so it may only ever be the managed directory.
        if self.venv.is_symlink() or (self.venv.exists() and not self.venv.is_dir()):
            raise Refused("the Slack venv path is not a directory")
        return self.venv / "bin/python3"

    def provision(self, tty=None):
        if not self.requirements.is_file():
            raise Refused("the Slack requirement list is unavailable")
        python = self.venv_python()
        if tty is not None:
            tty.write(b"slack bridge: preparing the pairing dependencies; this can take a minute\n")
        # The explicit prefix rejects a conflicting pip target, and the root
        # prevents pip configuration from relocating that prefix.
        commands = [[str(python), "-I", "-m", "pip", "install", "--disable-pip-version-check",
                     "--require-virtualenv", "--prefix", str(self.venv), "--root", "/",
                     "-r", str(self.requirements)]]
        if not (python.is_file() and (self.venv / "bin/pip").is_file()):
            commands.insert(0, [sys.executable, "-m", "venv", "--clear", str(self.venv)])
        for command in commands:
            try:
                result = subprocess.run(
                    command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL, timeout=600, check=False,
                )
            except (OSError, subprocess.TimeoutExpired):
                raise Refused("could not prepare the Slack dependencies") from None
            if result.returncode:
                raise Refused("could not prepare the Slack dependencies")

    def pair(self, inherited_fd=None):
        with terminal() as tty, control_lock(self.pair_lock, inherited_fd=inherited_fd) as fd:
            if os.path.lexists(self.marker):
                raise Refused("disable Slack before pairing")
            python = self.venv_python()
            if inherited_fd is None:
                # Only retire an existing pairing; a first pairing has no source id.
                if self.config.exists():
                    self.listener_command("retire")
                self.provision(tty)
                # Keep the pair lock across exec and load packages only from the managed venv.
                os.set_inheritable(fd, True)
                os.execv(python, [str(python), "-IB", str(BIN / "fm-slack-control.py"), "pair", str(fd)])
            if Path(sys.prefix) != self.venv:
                raise Refused("pairing must run in the private Slack venv")
            socket_api = pairing_socket(self.venv)
            owner = tty_line(tty, "Owner Slack member ID: ")
            if not re.fullmatch(CONFIG_FIELDS["SLACK_OWNER_USER_ID"], owner):
                raise Refused("invalid Slack member ID")
            tokens = {}
            for account in TOKEN_PREFIXES:
                value = tty_line(tty, f"Slack {account} (hidden): ", hidden=True)
                if not valid_token(account, value):
                    raise Refused(f"invalid Slack {account}")
                tokens[account] = value
            binding = pairing_candidate(tty, owner, tokens["app-token"], tokens["bot-token"], socket_api)
            target = ", ".join(binding.values())
            if tty_line(tty, f"Pair {target}? Type pair to confirm: ",
                        deadline=time.monotonic() + PAIR_SECONDS) != "pair":
                raise Refused("pairing cancelled")
            with control_lock(self.switch_lock):
                self.config.parent.mkdir(parents=True, exist_ok=True)
                # Unpublish the old binding before changing either fixed Keychain
                # item. A failed or interrupted rotation remains off and unpaired.
                self.config.unlink(missing_ok=True)
                for account, value in tokens.items():
                    write_key(account, value)
                atomic_write(self.config, "".join(f"{key}={value}\n" for key, value in binding.items()))
        print("slack bridge: paired; run enable at the terminal")

    def enable(self):
        if not os.access(self.listener, os.X_OK):
            raise Refused("the Slack process-event adapter is unavailable")
        with terminal() as tty:
            if tty_line(tty, "Enable the Slack bridge? Type enable to confirm: ") != "enable":
                raise Refused("enable cancelled")
        with control_lock(self.pair_lock), control_lock(self.switch_lock):
            read_binding(self.config)
            for account in TOKEN_PREFIXES:
                read_key(account)
            self.provision()
            path = self.state / "generation"
            try:
                previous = path.read_text().strip()
            except FileNotFoundError:
                previous = "0"
            if not re.fullmatch(r"[0-9]{1,18}", previous) or int(previous) >= 999_999_999_999_999_999:
                raise Refused("invalid Slack enable generation")
            if os.path.lexists(self.marker):
                self.marker.unlink()
                self.listener_command("retire")
            atomic_write(path, f"{int(previous) + 1}\n")
            atomic_write(self.marker, "enabled\n")
            try:
                self.listener_command("arm")
            except (Refused, KeyboardInterrupt) as error:
                self.marker.unlink(missing_ok=True)
                try:
                    self.listener_command("retire")
                except Refused:
                    raise Refused("bridge disabled after an arm failure; listener retirement was not confirmed") from error
                raise
            self.sweep()
        print("slack bridge: enabled")

    def disable(self):
        with control_lock(self.switch_lock, wait=True):
            self.marker.unlink(missing_ok=True)
            try:
                if self.config.exists():
                    self.listener_command("retire")
            finally:
                self.sweep()
        print("slack bridge: disabled")

    def status(self):
        print(f"slack bridge: {'enabled' if os.path.lexists(self.marker) else 'disabled'}")
        try:
            print("pairing: " + ", ".join(read_binding(self.config).values()))
        except Refused:
            print("pairing: missing or invalid")
        try:
            status = json.loads(self.listener_status.read_text())
        except (OSError, ValueError):
            status = {}
        if not isinstance(status, dict):
            status = {}
        heartbeat = status.get("heartbeat_at") if type(status.get("heartbeat_at")) is int else None
        if listener_running(status.get("pid"), heartbeat):
            print("listener: running, "
                  + ("connected" if status.get("connected") is True else "reconnecting"))
        else:
            seen = f"{heartbeat} Unix seconds" if heartbeat is not None else "never"
            print(f"listener: not running (last seen {seen})")
        if status.get("retention_swept") is False:
            print("retention: the listener's last 30-day sweep could not run")
        try:
            sweep = json.loads(self.switch_sweep.read_text())
        except (OSError, ValueError):
            sweep = {}
        if isinstance(sweep, dict) and sweep.get("ok") is False:
            when = sweep.get("at") if type(sweep.get("at")) is int else None
            seen = f" at {when} Unix seconds" if when is not None else ""
            print(f"retention: the switch 30-day sweep could not run{seen}")
        if self.poster.is_file():
            sys.stdout.flush()
            try:
                result = subprocess.run(
                    [sys.executable, str(self.poster), "status"],
                    stdin=subprocess.DEVNULL, timeout=15, check=False,
                )
            except (OSError, subprocess.SubprocessError):
                print("posting: status unavailable")
            else:
                if result.returncode:
                    print("posting: status unavailable")


def interrupt(_signum, _frame):
    raise KeyboardInterrupt


def main():
    os.umask(0o077)
    for signum in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(signum, interrupt)
    try:
        command = sys.argv[1]
        bridge = Bridge(Path(os.environ["FM_HOME"]).resolve(strict=True))
        if command == "pair":
            bridge.pair(int(sys.argv[2]) if len(sys.argv) == 3 else None)
        else:
            getattr(bridge, command)()
    except Refused as error:
        print(f"fm-slack: {error}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("fm-slack: interrupted", file=sys.stderr)
        return 1
    except (OSError, subprocess.SubprocessError, ValueError):
        print("fm-slack: local setup operation failed", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
