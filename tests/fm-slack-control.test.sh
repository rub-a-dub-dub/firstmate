#!/usr/bin/env bash
# Exercise the switch, pair, status and dispatcher through a fixture terminal.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 -B - "$ROOT" <<'PY'
import errno
import fcntl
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


def attended(steps, *args, rc=0, stdout=None):
    pid, master = pty.fork()
    if pid == 0:
        if stdout is not None:
            os.dup2(os.open(stdout, os.O_WRONLY | os.O_CREAT | os.O_TRUNC), 1)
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
                prompt, answer = steps.pop(0)
                if prompt == b"member ID:":
                    # The bootstrap's pair lock must still exclude another setup after exec.
                    with (generation.parent / "pair.lock").open("rb") as lock:
                        try:
                            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        except BlockingIOError:
                            pass
                        else:
                            raise AssertionError("pairing reached the prompt without its lock")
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
# docs/configuration.md "Slack bridge": the listener publishes its record atomically.
publish() {
  record="$FM_HOME/state/slack/status.json"
  printf '{"connected":true,"pid":%s,"heartbeat_at":%s}\n' "$SLACK_TEST_LISTENER_PID" "$1" > "$record.tmp"
  mv -f -- "$record.tmp" "$record"
}
case "$1" in
  arm)
    test -f "$FM_HOME/config/slack-bridge.enabled"
    test -s "$FM_HOME/state/slack/generation"
    test ! -e "$SLACK_TEST_FIXTURE/fail-arm"
    publish "$(date +%s)"
    ;;
  retire)
    test ! -e "$FM_HOME/config/slack-bridge.enabled"
    test ! -e "$SLACK_TEST_FIXTURE/fail-retire"
    # The listener owns this file and stops refreshing its heartbeat when it exits.
    publish "$(( $(date +%s) - 3600 ))"
    ;;
  *) exit 1 ;;
esac
printf '%s\n' "$1" >> "$SLACK_TEST_FIXTURE/lifecycle"
""")
    listener.chmod(0o700)
    # The sweep records the switch state it ran under, so a switch that never
    # sweeps and a sweep under the wrong state are both visible.
    (bin_dir / "fm-slack-listen.py").write_text(
        "import os, sys\n"
        "fixture = os.environ['SLACK_TEST_FIXTURE']\n"
        "if sys.argv[1:] != ['sweep']:\n"
        "    sys.exit(2)\n"
        "marker = os.path.join(os.environ['FM_HOME'], 'config/slack-bridge.enabled')\n"
        "state = 'on' if os.path.exists(marker) else 'off'\n"
        "open(os.path.join(fixture, 'sweeps'), 'a').write(state + '\\n')\n"
        "sys.exit(1 if os.path.exists(os.path.join(fixture, 'fail-sweep')) else 0)\n")
    # This process stands in for the live listener the fixture's heartbeat names.
    env = dict(os.environ, FM_HOME=tmp, SLACK_TEST_FIXTURE=str(fixture),
               SLACK_TEST_LISTENER_PID=str(os.getpid()),
               PYTHONPATH=str(root / "tests/fixtures/slack-control"),
               PIP_CONFIG_FILE=os.devnull)
    env.pop("PIP_TARGET", None)
    status_file = generation.parent / "status.json"
    requirements = bin_dir / "fm-slack-requirements.txt"
    shutil.copy2(root / "bin" / requirements.name, requirements)
    provision = fixture / "provision"
    steps = lambda: [line.split(" ", 1)[0] for line in provision.read_text().splitlines()]

    untouched = command("status")
    assert "slack bridge: disabled" in untouched, untouched
    assert "listener: not running (last seen never)" in untouched, untouched
    assert not binding.parent.exists() and not generation.parent.exists()
    assert "controlling terminal" in command("pair", input="pair\n", rc=1)
    assert "controlling terminal" in command("enable", input="enable\n", rc=1)
    assert not marker.exists() and not provision.exists() and not generation.parent.exists()
    print("ok - an untouched home is off and setup refuses piped confirmation")

    requirements.rename(bin_dir / "held-back.txt")
    output = attended([], "pair", rc=1)
    # A refusal that installs nothing must not announce that it is preparing anything.
    assert b"requirement list is unavailable" in output and b"preparing" not in output, output
    assert not provision.exists()
    (bin_dir / "held-back.txt").rename(requirements)

    (fixture / "invalid-only").touch()
    output = attended(pairing_steps(), "pair", rc=1)
    assert b"ended without receiving" in output, output
    assert steps() == ["venv", "pip"], steps()
    (fixture / "invalid-only").unlink()

    outside = fixture / "outside-install"
    pip_config = fixture / "pip.conf"
    pip_config.write_text(f"[install]\ntarget = {outside}\n")
    for settings in ({"PIP_TARGET": str(outside), "PIP_CONFIG_FILE": os.devnull},
                     {"PIP_CONFIG_FILE": str(pip_config)}):
        original_env = env.copy()
        env.update(settings)
        output = attended([], "pair", rc=1)
        assert b"could not prepare" in output and b"member ID:" not in output, output
        assert not outside.exists() and not binding.exists()
        env.clear()
        env.update(original_env)

    (fixture / "foreign-dependency").touch()
    output = attended([], "pair", rc=1)
    assert b"Slack pairing dependencies must come from the private Slack venv" in output, output
    assert b"member ID:" not in output and not binding.exists(), output
    (fixture / "foreign-dependency").unlink()

    (fixture / "missing-dependency").touch()
    output = attended([], "pair", rc=1)
    # A venv without the pairing dependency refuses before asking for any credential.
    assert b"could not load the private Slack pairing dependencies" in output, output
    assert b"member ID:" not in output, output
    (fixture / "missing-dependency").unlink()

    (fixture / "fail-pip").touch()
    output = attended([], "pair", rc=1)
    assert b"could not prepare" in output and b"member ID:" not in output
    assert not binding.exists() and not (fixture / "app-token").exists()
    (fixture / "fail-pip").unlink()

    (fixture / "socket-timeout").touch()
    assert b"pairing window expired" in attended(pairing_steps(), "pair", rc=1)
    (fixture / "socket-timeout").unlink()

    (fixture / "socket-closed").touch()
    # A clean server close is a dropped socket, not a challenge the owner failed to send.
    assert b"socket disconnected" in attended(pairing_steps(), "pair", rc=1)
    (fixture / "socket-closed").unlink()
    output = attended(pairing_steps() + [(b"Type pair to confirm:", b"no")], "pair", rc=1)
    assert b"TTEST, ATEST, UOWNER, DTEST" in output and b"pairing cancelled" in output
    assert not binding.exists() and not (fixture / "app-token").exists()
    assert not marker.exists()
    print("ok - invalid DMs and a cancelled terminal pairing leave config and Keychain untouched")

    redirected = home / "pair.log"
    output = attended(pairing_steps() + [(b"Type pair to confirm:", b"pair")], "pair", stdout=str(redirected))
    # Redirecting stdout moves the result line off the terminal but not the notice.
    assert redirected.read_text() == "slack bridge: paired; run enable at the terminal\n"
    assert b"paired" not in output, output
    # The terminal says it is provisioning before the silent install, not after it.
    assert output.index(b"preparing the pairing dependencies") < output.index(b"member ID:"), output
    assert binding.read_text() == ("SLACK_WORKSPACE_ID=TTEST\nSLACK_APP_ID=ATEST\n"
                                   "SLACK_OWNER_USER_ID=UOWNER\nSLACK_DM_CHANNEL_ID=DTEST\n")
    assert binding.stat().st_mode & 0o777 == 0o600
    assert (fixture / "acks").read_text().splitlines()[-1] == "good"
    assert (fixture / "app-token").read_text() == "xapp-invented-fixture"
    assert (fixture / "bot-token").read_text() == "xoxb-invented-fixture"
    assert not marker.exists() and not generation.exists()
    assert steps() == ["venv"] + ["pip"] * 10, steps()
    assert "pairing: TTEST, ATEST, UOWNER, DTEST" in command("status")
    print("ok - pairing uses the private venv and a confirmed owner challenge publishes only IDs")

    confirm_enable = [(b"Type enable to confirm:", b"enable")]
    pair_provision = steps()
    requirements.rename(bin_dir / "held-back.txt")
    refused = attended(confirm_enable.copy(), "enable", rc=1)
    assert b"requirement list is unavailable" in refused and b"preparing" not in refused, refused
    assert not marker.exists() and not generation.exists() and steps() == pair_provision
    (bin_dir / "held-back.txt").rename(requirements)

    planted = fixture / "owner-directory"
    planted.mkdir()
    (planted / "keepsake.txt").write_text("owner data\n")
    venv = generation.parent / "venv"
    shutil.rmtree(venv)
    venv.symlink_to(planted)
    refused = attended(confirm_enable.copy(), "enable", rc=1)
    pair_refused = attended([], "pair", rc=1)
    assert sorted(path.name for path in planted.iterdir()) == ["keepsake.txt"]
    assert (planted / "keepsake.txt").read_text() == "owner data\n"
    assert b"venv path is not a directory" in refused and b"venv path is not a directory" in pair_refused
    assert venv.is_symlink() and steps() == pair_provision
    venv.unlink()

    slack_state = generation.parent
    for redirected in (slack_state, slack_state.parent):
        held = redirected.rename(redirected.parent / "held-aside")
        redirected.symlink_to(planted)
        refused = attended(confirm_enable.copy(), "enable", rc=1)
        assert b"state path is not a real directory" in refused, refused
        pair_refused = attended([], "pair", rc=1)
        assert b"state path is not a real directory" in pair_refused, pair_refused
        assert sorted(path.name for path in planted.iterdir()) == ["keepsake.txt"]
        assert (planted / "keepsake.txt").read_text() == "owner data\n"
        redirected.unlink()
        held.rename(redirected)
    assert not marker.exists() and not generation.exists() and steps() == pair_provision
    print("ok - a symlinked venv path or state directory is refused instead of cleared")

    venv_python = generation.parent / "venv/bin/python3"
    (fixture / "fail-venv").touch()
    assert b"could not prepare" in attended(confirm_enable.copy(), "enable", rc=1)
    # An interrupted creation leaves the interpreter behind without pip.
    assert venv_python.is_file() and not (venv_python.parent / "pip").exists()
    assert steps() == pair_provision + ["venv"] and not (fixture / "lifecycle").exists()
    assert not marker.exists() and not generation.exists()
    (fixture / "fail-venv").unlink()

    (fixture / "fail-pip").touch()
    assert b"could not prepare" in attended(confirm_enable.copy(), "enable", rc=1)
    assert steps() == pair_provision + ["venv", "venv", "pip"], steps()
    assert (venv_python.parent / "pip").is_file()
    assert not marker.exists() and not generation.exists()

    venv_python.unlink()
    venv_python.symlink_to(venv_python.parent / "upgraded-away")
    assert b"could not prepare" in attended(confirm_enable.copy(), "enable", rc=1)
    assert steps() == pair_provision + ["venv", "venv", "pip", "venv", "pip"], steps()
    assert venv_python.is_file()
    assert not marker.exists() and not generation.exists() and not (fixture / "lifecycle").exists()
    (fixture / "fail-pip").unlink()
    print("ok - a half-built venv or a stale interpreter is rebuilt, and no failure arms anything")

    (fixture / "fail-arm").touch()
    refused = attended(confirm_enable.copy(), "enable", rc=1)
    # Enable provisions without the pairing notice.
    assert b"could not arm" in refused and b"preparing" not in refused, refused
    assert not marker.exists() and not (fixture / "sweeps").exists()
    (fixture / "fail-arm").unlink()
    assert b"enabled" in attended(confirm_enable.copy(), "enable")
    assert marker.is_file() and generation.read_text() == "2\n"
    assert "listener: running, connected" in command("status")
    assert b"disable Slack before pairing" in attended([], "pair", rc=1)
    assert b"enabled" in attended(confirm_enable.copy(), "enable")
    assert generation.read_text() == "3\n"
    # A usable venv is refreshed from the list, never rebuilt.
    assert steps() == pair_provision + ["venv", "venv", "pip", "venv", "pip", "pip", "pip", "pip"], steps()
    real = home.resolve()
    lines = provision.read_text().splitlines()
    assert all(line.endswith(f"-m venv --clear {real}/state/slack/venv")
               for line in lines if line.startswith("venv "))
    installs = [line for line in lines if line.startswith("pip ")]
    assert all(line.split()[1] == str(real / "state/slack/venv/bin/python3") for line in installs)
    assert all(line.endswith(f"-r {real}/bin/fm-slack-requirements.txt") for line in installs)
    assert all("--require-virtualenv" in line for line in installs)
    before = provision.read_text()
    command("status")
    assert provision.read_text() == before
    print("ok - pair and enable install the pinned list into the same private venv")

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
    assert marker.is_file() and "listener: running, connected" in command("status")
    print("ok - a linked task worktree cannot report the primary home's switch off")

    (fixture / "fail-retire").touch()
    assert "could not retire" in command("disable", rc=1)
    assert not marker.exists() and binding.exists()
    unretired = command("status")
    assert "slack bridge: disabled" in unretired and "listener: running, connected" in unretired, unretired
    print("ok - status shows a switch left off while the listener is still armed")

    (fixture / "fail-retire").unlink()
    before_disable = steps()
    assert "disabled" in command("disable")
    assert steps() == before_disable
    assert not marker.exists() and binding.exists()
    stale = command("status")
    assert "listener: not running (last seen " in stale and "Unix seconds)" in stale, stale
    assert (fixture / "lifecycle").read_text().splitlines() == ["retire", "arm", "retire", "arm", "retire"]
    print("ok - enable advances the generation and disable removes the marker before retirement")

    # One sweep per completed switch, under the state that switch just chose:
    # both enables, the disable whose retirement failed after the marker was
    # removed, and the clean disable. None for an enable that never armed.
    assert (fixture / "sweeps").read_text().splitlines() == ["on", "on", "off", "off"]
    print("ok - every completed switch runs the 30-day sweep under its own switch state")

    sweep_file = generation.parent / "sweep.json"
    assert json.loads(sweep_file.read_text())["ok"] is True
    assert "retention:" not in command("status")
    (fixture / "fail-sweep").touch()
    assert "disabled" in command("disable")
    recorded = json.loads(sweep_file.read_text())
    assert recorded["ok"] is False and type(recorded["at"]) is int, recorded
    warned = command("status")
    assert "retention: the switch 30-day sweep could not run at " in warned, warned
    (fixture / "fail-sweep").unlink()
    assert "disabled" in command("disable")
    assert "retention:" not in command("status")
    print("ok - a failed switch sweep is recorded and reported, then cleared by a good one")

    reaped = subprocess.Popen([sys.executable, "-c", ""])
    reaped.wait()
    now = int(time.time())
    # docs/configuration.md "Slack bridge" owns this record: two integers and a boolean.
    for record, expected in ((dict(connected=True, pid=reaped.pid, heartbeat_at=now),
                              "listener: not running (last seen "),
                             (dict(connected=True, pid=os.getpid(), heartbeat_at=now + 0.5),
                              "listener: not running (last seen never)"),
                             (dict(connected=True, pid=str(os.getpid()), heartbeat_at=now),
                              "listener: not running (last seen "),
                             (dict(connected=True, heartbeat_at=now),
                              "listener: not running (last seen "),
                             (dict(pid=os.getpid(), heartbeat_at=now),
                              "listener: running, reconnecting"),
                             (dict(connected=False, pid=os.getpid(), heartbeat_at=now),
                              "listener: running, reconnecting"),
                             (dict(connected=True, pid=os.getpid(), heartbeat_at=now),
                              "listener: running, connected")):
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

    live = dict(connected=True, pid=os.getpid(), heartbeat_at=now)
    status_file.write_text(json.dumps(live))
    assert "retention:" not in command("status"), "a record without the flag claims no failure"
    status_file.write_text(json.dumps(dict(live, retention_swept=True)))
    assert "retention:" not in command("status")
    status_file.write_text(json.dumps(dict(live, retention_swept=False)))
    warned = command("status")
    assert "retention: the listener's last 30-day sweep could not run" in warned, warned
    print("ok - a failed listener sweep is reported instead of passing silently")

    (fixture / "fail-rotation").touch()
    output = attended(pairing_steps() + [(b"Type pair to confirm:", b"pair")], "pair", rc=1)
    assert b"could not store" in output
    assert not binding.exists() and not marker.exists()
    assert b"Slack is unpaired" in attended(confirm_enable.copy(), "enable", rc=1)
    print("ok - an interrupted credential rotation cannot be enabled with a stale binding")

    echo_args = "import sys; print(sys.argv[1:]); print(sys.stdin.read())\n"
    (bin_dir / "fm-slack-listen.py").write_text(echo_args)
    # Stands in for lane C: status is quiet unless a failure is recorded.
    (bin_dir / "fm-slack-post.py").write_text(
        "import os, sys\n"
        "fixture = os.environ['SLACK_TEST_FIXTURE']\n"
        "recorded = os.path.join(fixture, 'posting-failure')\n"
        "if sys.argv[1:] == ['status']:\n"
        "    if os.path.exists(os.path.join(fixture, 'broken-posting')):\n"
        "        sys.exit(1)\n"
        "    if os.path.exists(recorded):\n"
        "        print('posting failing: ' + open(recorded).read().strip())\n"
        "else:\n"
        f"    {echo_args}")
    # The switch's own help is where a session looks up the posting surface.
    help_text = command("--help")
    assert '--suggest-reply' in help_text and 'proposes an exact reply' in help_text, help_text
    assert 'would move money' in help_text and 'stay one click' in help_text, help_text
    assert "['read', '7']" in command("read", "7")
    out = command("post", "update", "task:a", "--from", "7", input="hello\n")
    assert "['post', 'update', 'task:a', '--from', '7']" in out and "hello\n" in out
    assert "['post', 'update', 'decision:b']" in command("post", "update", "decision:b", input="why\n")
    assert "['react', '7', 'eyes']" in command("react", "7", "eyes")
    assert "['mirror', 'on']" in command("mirror", "on")
    assert "posting" not in command("status")
    (fixture / "posting-failure").write_text("channel refused the reply\n")
    piped = subprocess.run([cli, "status"], env=env, text=True, capture_output=True, timeout=10)
    reported = piped.stdout.splitlines()
    assert reported[0].startswith("slack bridge: ") and reported[-1] == "posting failing: channel refused the reply", reported
    (fixture / "broken-posting").touch()
    broken = subprocess.run([cli, "status"], env=env, text=True, capture_output=True, timeout=10)
    assert broken.returncode == 0, broken
    refused = broken.stdout.splitlines()
    assert refused[-1] == "posting: status unavailable", refused
    assert "posting failing" not in broken.stdout, broken
    (fixture / "broken-posting").unlink()
    (fixture / "stall-posting").touch()
    stalled = subprocess.run([cli, "status"], env=env, text=True, capture_output=True, timeout=10)
    assert stalled.returncode == 0, stalled
    held = stalled.stdout.splitlines()
    assert held[0].startswith("slack bridge: ") and held[-1] == "posting: status unavailable", held
    assert any(line.startswith("listener: ") for line in held), held
    (fixture / "stall-posting").unlink()
    (home / ".fm-secondmate-parent").symlink_to(home / "absent")
    assert "only in the primary home" in command("status", rc=1)
    assert "only in the primary home" in command("read", "7", rc=1)
    print("ok - dispatch forwards to the posting helper, reports its failure, refuses a secondmate home")
PY
