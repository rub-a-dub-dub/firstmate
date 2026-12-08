#!/usr/bin/env bash
# Exercise the switch, pair, status and dispatcher through a fixture terminal.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 -B - "$ROOT" <<'PY'
import errno
import json
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time


def attended(steps, *args, rc=0):
    pid, master = pty.fork()
    if pid == 0:
        os.execve(cli, [cli, *args], env)
    output = b""
    deadline = time.monotonic() + 10
    completed = False
    try:
        while True:
            ready, _, _ = select.select([master], [], [], max(0, deadline - time.monotonic()))
            if not ready:
                raise AssertionError("timeout in terminal fixture")
            try:
                data = os.read(master, 4096)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                break
            if not data:
                break
            output += data
            if steps and steps[0][0] in output:
                _, answer = steps.pop(0)
                os.write(master, answer + b"\n")
        _, status = os.waitpid(pid, 0)
        completed = True
        # These are invented and must still be absent from the observed tty.
        assert b"xapp-invented" not in output and b"xoxb-invented" not in output
        assert not steps and os.WIFEXITED(status) and os.WEXITSTATUS(status) == rc, output
        return output
    finally:
        if not completed:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        os.close(master)


def command(*args, rc=0, input=""):
    result = subprocess.run([cli, *args], env=env, input=input, text=True, capture_output=True, timeout=10)
    assert result.returncode == rc, result
    return result.stdout + result.stderr


def pairing_steps():
    return [(b"member ID:", b"UOWNER"), (b"app-token (hidden):", b"xapp-invented-fixture"),
            (b"bot-token (hidden):", b"xoxb-invented-fixture")]


root = Path(sys.argv[1])
with tempfile.TemporaryDirectory(prefix="fm-slack-control.") as tmp:
    home = Path(tmp)
    fixture = home / "simulated-service"
    fixture.mkdir()
    bin_dir = home / "bin"
    bin_dir.mkdir()
    scripts = ("fm-slack.sh", "fm-slack-control.py", "fm-primary-scope-lib.sh")
    for script in scripts:
        shutil.copy2(root / "bin" / script, bin_dir)
    cli = str(bin_dir / "fm-slack.sh")
    # A primary home is a plain checkout carrying AGENTS.md and bin/.
    (home / "AGENTS.md").write_text("# Slack control fixture primary home\n")
    git = ["git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid",
           "-c", "commit.gpgsign=false", "-C", tmp]
    subprocess.run([*git, "init", "-q", "-b", "main"], check=True, capture_output=True)
    subprocess.run([*git, "add", "AGENTS.md"], check=True, capture_output=True)
    subprocess.run([*git, "commit", "-q", "-m", "init"], check=True, capture_output=True)
    marker = home / "config/slack-bridge.enabled"
    binding = home / "config/slack-bridge.env"
    generation = home / "state/slack/generation"
    listener = bin_dir / "fm-procevent-slack.sh"
    listener.write_text("""#!/usr/bin/env bash
set -eu
case "$1" in
  arm)
    test -f "$FM_HOME/config/slack-bridge.enabled"
    test -s "$FM_HOME/state/slack/generation"
    test ! -e "$SLACK_TEST_FIXTURE/fail-arm"
    printf '{"connected":true,"pid":%s,"heartbeat_at":%s}\n' \
      "$SLACK_TEST_LISTENER_PID" "$(date +%s)" > "$FM_HOME/state/slack/status.json"
    ;;
  retire)
    test ! -e "$FM_HOME/config/slack-bridge.enabled"
    test ! -e "$SLACK_TEST_FIXTURE/fail-retire"
    # The listener owns this file and stops refreshing its heartbeat when it exits.
    printf '{"connected":true,"pid":%s,"heartbeat_at":%s}\n' \
      "$SLACK_TEST_LISTENER_PID" "$(( $(date +%s) - 3600 ))" > "$FM_HOME/state/slack/status.json"
    ;;
  *) exit 1 ;;
esac
printf '%s\n' "$1" >> "$SLACK_TEST_FIXTURE/lifecycle"
""")
    listener.chmod(0o700)
    # This process stands in for the live listener the fixture's heartbeat names.
    env = dict(os.environ, FM_HOME=tmp, SLACK_TEST_FIXTURE=str(fixture),
               SLACK_TEST_LISTENER_PID=str(os.getpid()),
               PYTHONPATH=str(root / "tests/fixtures/slack-control"))
    status_file = generation.parent / "status.json"

    untouched = command("status")
    assert "slack bridge: disabled" in untouched, untouched
    assert "listener: not running (last seen never)" in untouched, untouched
    assert not binding.parent.exists() and not generation.parent.exists()
    assert "controlling terminal" in command("pair", input="pair\n", rc=1)
    assert "controlling terminal" in command("enable", input="enable\n", rc=1)
    assert not marker.exists()
    assert "disabled" in command("disable")
    print("ok - an untouched home is off and setup refuses piped confirmation")

    (fixture / "invalid-only").touch()
    output = attended(pairing_steps(), "pair", rc=1)
    assert b"ended without receiving" in output
    (fixture / "invalid-only").unlink()
    output = attended(pairing_steps() + [(b"Type pair to confirm:", b"no")], "pair", rc=1)
    assert b"TTEST, ATEST, UOWNER, DTEST" in output and b"pairing cancelled" in output
    assert not binding.exists() and not (fixture / "app-token").exists()
    assert not marker.exists()
    print("ok - invalid DMs and a cancelled terminal pairing leave config and Keychain untouched")

    output = attended(pairing_steps() + [(b"Type pair to confirm:", b"pair")], "pair")
    assert b"paired" in output
    assert binding.read_text() == ("SLACK_WORKSPACE_ID=TTEST\nSLACK_APP_ID=ATEST\n"
                                   "SLACK_OWNER_USER_ID=UOWNER\nSLACK_DM_CHANNEL_ID=DTEST\n")
    assert binding.stat().st_mode & 0o777 == 0o600
    assert (fixture / "acks").read_text().splitlines()[-1] == "good"
    assert (fixture / "app-token").read_text() == "xapp-invented-fixture"
    assert (fixture / "bot-token").read_text() == "xoxb-invented-fixture"
    assert not marker.exists() and not generation.exists()
    assert "pairing: TTEST, ATEST, UOWNER, DTEST" in command("status")
    print("ok - a confirmed owner challenge publishes only IDs and keeps two private Keychain items")

    confirm_enable = [(b"Type enable to confirm:", b"enable")]
    (fixture / "fail-arm").touch()
    assert b"could not arm" in attended(confirm_enable.copy(), "enable", rc=1)
    assert not marker.exists()
    (fixture / "fail-arm").unlink()
    assert b"enabled" in attended(confirm_enable.copy(), "enable")
    assert marker.is_file() and generation.read_text() == "2\n"
    assert "listener: connected" in command("status")
    assert b"disable Slack before pairing" in attended([], "pair", rc=1)
    assert b"enabled" in attended(confirm_enable.copy(), "enable")
    assert generation.read_text() == "3\n"

    task = home / "task-worktree"
    subprocess.run([*git, "worktree", "add", "-q", "-b", "task", str(task)], check=True, capture_output=True)
    (task / "bin").mkdir(exist_ok=True)
    for script in scripts:
        shutil.copy2(root / "bin" / script, task / "bin")
    linked = dict(env)
    del linked["FM_HOME"]
    result = subprocess.run([str(task / "bin/fm-slack.sh"), "disable"], env=linked,
                            text=True, capture_output=True, timeout=10)
    assert result.returncode == 1 and "only in the primary home" in result.stderr, result
    assert marker.is_file() and "listener: connected" in command("status")
    print("ok - a linked task worktree cannot report the primary home's switch off")

    (fixture / "fail-retire").touch()
    assert "could not retire" in command("disable", rc=1)
    assert not marker.exists() and binding.exists()
    unretired = command("status")
    assert "slack bridge: disabled" in unretired and "listener: connected" in unretired, unretired
    print("ok - status shows a switch left off while the listener is still armed")

    (fixture / "fail-retire").unlink()
    assert "disabled" in command("disable")
    assert not marker.exists() and binding.exists()
    stale = command("status")
    assert "listener: not running (last seen " in stale and "Unix seconds)" in stale, stale
    assert (fixture / "lifecycle").read_text().splitlines() == ["retire", "arm", "retire", "arm", "retire"]
    print("ok - enable advances the generation and disable removes the marker before retirement")

    reaped = subprocess.Popen([sys.executable, "-c", ""])
    reaped.wait()
    now = int(time.time())
    # docs/configuration.md "Slack bridge" owns this record: two JSON integers.
    for record, expected in ((dict(connected=True, pid=reaped.pid, heartbeat_at=now),
                              "listener: not running (last seen "),
                             (dict(connected=True, pid=os.getpid(), heartbeat_at=now + 0.5),
                              "listener: not running (last seen never)"),
                             (dict(connected=True, pid=str(os.getpid()), heartbeat_at=now),
                              "listener: not running (last seen "),
                             (dict(connected=True, heartbeat_at=now),
                              "listener: not running (last seen "),
                             (dict(pid=os.getpid(), heartbeat_at=now),
                              "listener: connected")):
        published = json.dumps(record)
        status_file.write_text(published)
        assert expected in command("status"), (record, expected)
        # The listener owns this file; reading its state must not rewrite it.
        assert status_file.read_text() == published
    if os.geteuid() != 0:
        # pid 1 belongs to another user, so it is never this home's listener.
        status_file.write_text(json.dumps({"pid": 1, "heartbeat_at": now}))
        assert "listener: not running (last seen " in command("status")
    assert "posting" not in command("status")
    print("ok - only a live pid with a fresh whole-second heartbeat reads as running")

    (fixture / "fail-rotation").touch()
    output = attended(pairing_steps() + [(b"Type pair to confirm:", b"pair")], "pair", rc=1)
    assert b"could not store" in output
    assert not binding.exists() and not marker.exists()
    assert b"Slack is unpaired" in attended(confirm_enable.copy(), "enable", rc=1)
    print("ok - an interrupted credential rotation cannot be enabled with a stale binding")

    echo_args = "import sys; print(sys.argv[1:]); print(sys.stdin.read())\n"
    (bin_dir / "fm-slack-listen.py").write_text(echo_args)
    # Stands in for lane C: posting-status is quiet unless a failure is recorded.
    (bin_dir / "fm-slack-post.py").write_text(
        "import os, sys\n"
        "recorded = os.path.join(os.environ['SLACK_TEST_FIXTURE'], 'posting-failure')\n"
        "if sys.argv[1:] == ['posting-status']:\n"
        "    if os.path.exists(recorded):\n"
        "        print('posting failing: ' + open(recorded).read().strip())\n"
        "else:\n"
        f"    {echo_args}")
    assert "['read', '7']" in command("read", "7")
    out = command("post", "update", "task:a", "--from", "7", input="hello\n")
    assert "['post', 'update', 'task:a', '--from', '7']" in out and "hello\n" in out
    assert "['post', 'update', 'decision:b']" in command("post", "update", "decision:b", input="why\n")
    assert "['react', '7', 'eyes']" in command("react", "7", "eyes")
    assert "['mirror', 'on']" in command("mirror", "on")
    assert "posting" not in command("status")
    (fixture / "posting-failure").write_text("channel refused the reply\n")
    assert "posting failing: channel refused the reply" in command("status")
    (home / ".fm-secondmate-parent").symlink_to(home / "absent")
    assert "only in the primary home" in command("status", rc=1)
    assert "only in the primary home" in command("read", "7", rc=1)
    print("ok - dispatch forwards to the posting helper, reports its failure, refuses a secondmate home")
PY
