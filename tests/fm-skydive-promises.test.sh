#!/usr/bin/env bash
# Run fm-skydive-promises.py on a small page with two stand-in suites, and read
# what it prints, its exit and the report it writes for eng. A promise whose
# check was skipped, missing or unfinished must never come out as kept.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
work=$(fm_test_tmproot fm-skydive-promises)
mkdir -p "$work/docs" "$work/tests"
python3 -I -B - "$ROOT/bin/fm-skydive-promises.py" "$work" <<'PY'
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import sys

adapter, root = sys.argv[1], Path(sys.argv[2])
report = root / "report.json"
rows = {
    "both": "| `both` | Two checks. | `test_one`, `listener: two words` |",
    "engine": "| `engine` | Inside a test. | `engine: part` |",
    "window": "| `window` | One of two needs a window. | `engine: part`, `test_window` |",
}
(root / "docs/skydive-promises.md").write_text("# Page\n\n| Id | Promise | Proved by |\n| --- | --- | --- |\n"
                                               + "\n".join(rows.values()) + "\n")
ENGINE = "test_typing_engine_against_a_scripted_box_and_a_throwaway_window"


def suite(name, lines, code=0):
    (root / "tests" / name).write_text(
        f"printf '%s\\n' \"$*\" > {name}.args\ncat <<'END'\n" + "\n".join(lines) + f"\nEND\nexit {code}\n")


def check(screen, listener, code=0, screen_code=0):
    suite("fm-screen.test.sh", screen, screen_code)
    suite("fm-slack-listener.test.sh", listener)
    report.unlink(missing_ok=True)
    done = subprocess.run([sys.executable, "-I", "-B", adapter], cwd=root, capture_output=True, text=True,
                          env={**os.environ, "ENG_REPORT": str(report), "ENG_RUN_ID": "r", "ENG_INPUT_SHA256": "i"})
    assert done.returncode == code, done
    saved = json.loads(report.read_text())
    assert (saved["contract"], saved["run"], saved["inputs"], saved["complete"]) == (1, "r", "i", True), saved
    for case in saved["cases"]:
        assert case["row_sha256"] == sha256(rows[case["id"]].encode()).hexdigest(), case
        assert case["execution"] == ("executed" if case["state"] else "skipped"), case
    return {case["id"]: case["state"] for case in saved["cases"]}, done.stdout


def test(name, result):
    return f"{name} (__main__.ScreenTest.{name}) ... {result}"


good = [test("test_one", "ok"), "ok - engine: part", test("test_window", "ok"), test(ENGINE, "ok")]
heard = ["ok - listener: two words"]
states, said = check(good, heard)
assert states == dict.fromkeys(rows, "kept"), states
assert (root / "fm-screen.test.sh.args").read_text().split() == [
    "-v", "ScreenTest.test_one", f"ScreenTest.{ENGINE}", "ScreenTest.test_window"]

skipped = [good[0], good[1], test("test_window", "skipped 'set FM_TEST_PANEL=1 on macOS'"), good[3]]
states, said = check(skipped, heard)
assert states == {"both": "kept", "engine": "kept", "window": None}, states
assert "NOT RUN  window: test_window\n" in said, said

# The suite passes, but a check is gone from it.
assert check(good, [])[0]["both"] is None
assert check([good[0], *good[2:]], heard)[0]["engine"] is None
# An error is no answer about the promise. A failure is, whatever else is missing.
assert check([test("test_one", "ERROR"), *good[1:]], heard, 1, 1)[0]["both"] is None
states, said = check([test("test_one", "FAIL"), *good[1:]], [], 1, 1)
assert states == {"both": "broken", "engine": "kept", "window": "kept"}, states
assert "broken   both: test_one\n" in said, said
assert check([good[0], "not ok - engine: part", test(ENGINE, "FAIL")], heard, 1, 1)[0]["engine"] == "broken"

# It works by itself, without eng.
suite("fm-screen.test.sh", good)
alone = subprocess.run([sys.executable, "-I", "-B", adapter], cwd=root, capture_output=True, text=True,
                       env={key: value for key, value in os.environ.items() if not key.startswith("ENG_")})
assert alone.returncode == 0 and alone.stdout.count("kept") == 3 and not alone.stderr, alone
PY
pass "only promises whose checks all ran and passed are kept"
