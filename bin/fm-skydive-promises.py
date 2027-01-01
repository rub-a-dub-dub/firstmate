"""Run the tests behind docs/skydive-promises.md and say which promises they proved.

Usage, from the repository root: python3 -I -B bin/fm-skydive-promises.py

Each table row of that page that starts with an id in backticks is one promise,
and its last cell names its checks in backticks. Both suites print the name of a
check only once it has run. A promise is "kept" when all of its checks passed and
"broken" when one failed. Otherwise it was not run: a skipped, missing or
unfinished check never counts as a pass.

The exit is 1 if a suite failed and 0 otherwise, so it does not show a promise
that was not run. Started by the optional `eng` tool, which eng.yaml is for, this
also writes that tool's report. A row's digest covers the exact bytes of its line
in the page, without the line ending, so a reworded promise needs a new review.
"""

from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import subprocess
import sys

PAGE = Path("docs/skydive-promises.md")
SCREEN, LISTENER = "tests/fm-screen.test.sh", "tests/fm-slack-listener.test.sh"
# The screen test that prints the checks named "engine: ...".
ENGINE = "test_typing_engine_against_a_scripted_box_and_a_throwaway_window"
ROW = re.compile(r"\| `([a-z-]+)` \|.*\|([^|]+)\|")
# unittest's own line for a test, and the line of a named check inside one.
TEST = re.compile(r"(test_\w+) \(.*\.\.\. (ok|FAIL|ERROR|skipped .*)")
CHECK = re.compile(r"(ok|not ok) - (.+)")


def run(suite):
    return subprocess.run(["bash", *suite], stdin=subprocess.DEVNULL, capture_output=True, text=True,
                          errors="replace", check=False)


def observed(checks):
    """What each check that ran came to, and whether both suites passed.

    Of the screen suite only the named tests run, and both suites run at once.
    """
    tests = sorted({name for name in checks if name.startswith("test_")} | {ENGINE})
    suites = (SCREEN, "-v", *(f"ScreenTest.{name}" for name in tests)), (LISTENER,)
    results, passed = {}, True
    with ThreadPoolExecutor() as pool:
        finished = list(pool.map(run, suites))
    for suite, done in zip(suites, finished):
        passed &= done.returncode == 0
        for line in (done.stdout + "\n" + done.stderr).splitlines():
            if found := TEST.fullmatch(line.strip()):
                name, result = found.groups()
            elif found := CHECK.fullmatch(line):
                result, name = found.groups()
            else:
                continue
            results.setdefault(name, set()).add({"FAIL": "not ok"}.get(result, result))
        if done.returncode:
            print(f"{suite[0]} failed:\n{(done.stdout + done.stderr)[-3000:]}", file=sys.stderr)
    return results, passed


def judge(checks, results):
    """(state or None, the checks that decided it)"""
    failed = [name for name in checks if "not ok" in results.get(name, ())]
    unproved = [name for name in checks if results.get(name) != {"ok"}]
    if failed:
        return "broken", failed
    return (None, unproved) if unproved or not checks else ("kept", checks)


def report(cases):
    path = os.environ.get("ENG_REPORT")
    if not path:
        return
    try:
        with open(path, "x", encoding="utf-8") as output:
            json.dump({"contract": 1, "run": os.environ["ENG_RUN_ID"], "inputs": os.environ["ENG_INPUT_SHA256"],
                       "complete": True, "cases": cases}, output)
    except (KeyError, OSError) as error:
        print(f"Could not write the report for eng: {error!r}", file=sys.stderr)


def main():
    rows = []
    for line in PAGE.read_bytes().splitlines():
        if row := ROW.fullmatch(line.decode()):
            rows.append((row[1], line, re.findall(r"`([^`]+)`", row[2])))
    results, passed = observed({name for _, _, checks in rows for name in checks})
    cases = []
    for name, line, checks in rows:
        state, checks = judge(checks, results)
        print(f"{state or 'NOT RUN':8} {name}" + ("" if state == "kept" else f": {', '.join(checks)}"))
        cases.append({"id": name, "row_sha256": sha256(line).hexdigest(),
                      "execution": "executed" if state else "skipped", "state": state})
    report(cases)
    return 0 if passed and cases else 1


if __name__ == "__main__":
    sys.exit(main())
