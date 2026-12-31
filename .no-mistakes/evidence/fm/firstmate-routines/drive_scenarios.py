"""Drive the real fm-routines.sh / fm-watch.sh / fm-slack-post.py in throwaway homes against a loopback Slack.
The product's own FM_ROUTINES_NOW replaces the clock. Usage: drive_scenarios.py <repo-bin> <evidence-dir>"""
import json, os, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path
BIN, EV = Path(sys.argv[1]), Path(sys.argv[2])
os.environ["TZ"] = "America/Los_Angeles"; time.tzset()
at = lambda t: datetime.strptime(t, "%Y-%m-%d %H:%M").timestamp()

class Lab:
    def __init__(self, name):
        self.name, self.log, self.fails = name, [], []
        self.tmp = tempfile.TemporaryDirectory(prefix="fm-routines-live-"); h = self.home = Path(self.tmp.name)
        for d in ("state/slack/inbox", "config", "data", "api"): (h/d).mkdir(parents=True)
        self.server = subprocess.Popen([sys.executable, EV/"loopback_slack.py", h/"api"])
        while not (h/"api/port").exists() or not (h/"api/port").read_text(): time.sleep(.05)
        (h/"config/slack-bridge.env").write_text("SLACK_WORKSPACE_ID=TTEST\nSLACK_APP_ID=ATEST\nSLACK_OWNER_USER_ID=UTEST\nSLACK_DM_CHANNEL_ID=DTEST\n")
        (h/"state/slack/generation").write_text("1\n"); (h/"config/slack-bridge.enabled").touch()
        self.canvas = h/"state/slack/bearings.json"
        self.hold_canvas()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("FM_")}
        self.env.update(FM_HOME=str(h), FM_SLACK_TEST_API="http://127.0.0.1:" + (h/"api/port").read_text())
    def hold_canvas(self):
        self.canvas.write_text(json.dumps({"pairing": {"SLACK_WORKSPACE_ID": "TTEST", "SLACK_APP_ID": "ATEST", "SLACK_OWNER_USER_ID": "UTEST", "SLACK_DM_CHANNEL_ID": "DTEST"}, "next_check": time.time()+3600, "next_event_check": time.time()+3600}))
    def say(self, s): self.log.append(s)
    def list(self, *entries, saved):
        p = self.home/"config/routines.json"; p.write_text(json.dumps(entries, indent=1)); os.utime(p, (at(saved),)*2)
        self.say(f"config/routines.json saved {saved}: " + "; ".join(f"{e['id']} {e['every']} {e['at']} {e['kind']}" for e in entries))
    def cmd(self, t, *a, body=""):
        r = subprocess.run(["bash", BIN/"fm-routines.sh", *a], input=body, text=True, capture_output=True, env={**self.env, "FM_ROUTINES_NOW": str(at(t))}, timeout=60)
        self.say(f"\n[{t}] $ {'echo %r | ' % body if body else ''}fm-routines.sh {' '.join(a)}   (exit {r.returncode})\n" + (r.stdout + r.stderr).rstrip())
        return r
    def post(self, *a, t=None):
        r = subprocess.run([sys.executable, BIN/"fm-slack-post.py", *a], text=True, capture_output=True, env={**self.env, **({"FM_ROUTINES_NOW": str(at(t))} if t else {})}, timeout=90)
        if r.returncode: self.say("post error: " + r.stderr)
        return r
    def dms(self):
        self.post("drain"); p = self.home/"api/calls.json"
        calls = json.loads(p.read_text()) if p.exists() else []
        out = [(c["ts"], c["payload"].get("thread_ts"), c["payload"]["text"]) for c in calls if c["method"] == "chat.postMessage"]
        self.say(f"  DMs in Slack now: {len(out)}")
        for ts, th, text in out: self.say(f"   - ts={ts} thread={th}\n       " + text.replace("\n", "\n       "))
        return out
    def runs(self, n):
        r = [(x["day"], x["state"]) for x in json.loads((self.home/"state/routines/runs.json").read_text())["routines"][n]["runs"]]
        self.say(f"  recorded runs of {n}: {r}"); return r
    def ok(self, cond, what):
        self.say(f"  {'PASS' if cond else 'FAIL'}: {what}"); cond or self.fails.append(what)
    def check(self, name, body):
        p = self.home/f"state/{name}.check.sh"; p.write_text("#!/usr/bin/env bash\n"+body+"\n"); p.chmod(0o700)
        subprocess.run(["bash", BIN/"fm-check-register.sh", name], env=self.env, check=True, capture_output=True)
    def close(self):
        self.server.kill(); self.server.wait(); self.tmp.cleanup()
        (EV/f"{self.name}.txt").write_text("\n".join(self.log)+"\n"); return self.name, self.fails

board = {"id": "skill-board", "title": "Skill board review", "what": "Review the skill board.", "every": "daily", "at": "17:40", "minutes": 60, "kind": "working"}
brew = {"id": "app-updates", "title": "App updates", "what": "Look for new app versions.", "every": "daily", "at": "09:00", "minutes": 30, "kind": "quiet", "check": "brew"}

def working():
    L = Lab("working-routine-thread"); L.list(board, saved="2026-12-28 12:00")
    L.ok("check:" not in L.cmd("2026-12-28 17:39", "sweep").stdout, "no wake before it is due")
    L.ok("routine-due skill-board" in L.cmd("2026-12-28 17:41", "sweep").stdout, "due wake raised")
    L.ok("check:" not in L.cmd("2026-12-28 17:46", "sweep").stdout, "due wake raised once")
    L.ok(L.dms() == [], "no DM before firstmate starts")
    L.ok(L.cmd("2026-12-28 17:47", "finish", "skill-board", "2026-12-28", "ok", body="done").returncode == 1, "OK refused before start")
    L.cmd("2026-12-28 17:48", "start", "skill-board"); L.cmd("2026-12-28 17:48", "start", "skill-board")
    d = L.dms(); L.ok(len(d) == 1 and d[0][2].startswith("*Running now: Skill board review*"), "one running-now DM, even after a repeated start")
    L.ok(L.cmd("2026-12-28 17:50", "finish", "skill-board", "2026-12-28", "ok").returncode == 1, "empty result refused"); L.ok(L.runs("skill-board")[-1][1] == "running", "still not done")
    L.cmd("2026-12-28 17:55", "finish", "skill-board", "2026-12-28", "ok", body="Two fixes accepted.")
    d = L.dms(); L.ok(len(d) == 2 and d[1][1] == d[0][0] and "Two fixes accepted." in d[1][2], "result posted in the run's own thread")
    return L.close()

def late():
    L = Lab("late-reminders-then-owner"); L.list(board, saved="2026-12-28 12:00"); L.cmd("2026-12-28 17:41", "sweep")
    a, b = L.cmd("2026-12-28 18:12", "sweep").stdout, L.cmd("2026-12-28 18:43", "sweep").stdout
    L.ok("has not started" in a and "the owner is told next" in b, "firstmate reminded twice"); L.ok(L.dms() == [], "owner not told yet")
    L.cmd("2026-12-28 19:14", "sweep"); L.cmd("2026-12-28 21:00", "sweep"); d = L.dms()
    L.ok(len(d) == 1 and "*Late: Skill board review*" in d[0][2], "owner told exactly once")
    L.cmd("2026-12-28 21:05", "start", "skill-board"); a = L.cmd("2026-12-28 22:06", "sweep").stdout
    L.ok("has not finished" in a, "a started but unfinished run is also reminded")
    return L.close()

def quiet():
    L = Lab("quiet-check-silent-unless-needed"); L.list(brew, saved="2026-12-28 12:00")
    L.check("brew", 'echo run >> "$(dirname "$0")/brew.log"; cat "$(dirname "$0")/brew.out" 2>/dev/null; exit 0')
    L.ok("check:" not in L.cmd("2026-12-29 09:01", "sweep").stdout, "clean check does not wake firstmate")
    L.ok((L.home/"state/brew.log").read_text() == "run\n", "the check script really ran"); L.runs("app-updates")
    L.ok(L.dms() == [], "no DM for a clean check"); L.canvas.write_text("{}"); L.post("bearings", t="2026-12-29 09:02")
    body = json.loads((L.home/"api/canvas.json").read_text())["body"]; row = next(x for x in body.splitlines() if "App updates" in x); L.say("  canvas row: "+row)
    L.ok("Tue Dec 29 at 9:01 AM | OK" in row, "canvas shows it ran"); L.hold_canvas()
    (L.home/"state/brew.out").write_text("codex 2 is out\n"); w = L.cmd("2026-12-30 09:01", "sweep").stdout
    L.ok("needs a look" in w and "codex 2 is out" in w, "a finding wakes firstmate"); L.ok(L.dms() == [], "still no DM")
    L.cmd("2026-12-30 09:03", "finish", "app-updates", "2026-12-30", "needs-you", body="Codex 2 is out. Install it?")
    d = L.dms(); L.ok(len(d) == 1 and "*Needs you: App updates*" in d[0][2], "DM only when the owner is needed")
    return L.close()

def canvas():
    L = Lab("canvas-rename-and-missed"); L.canvas.write_text("{}"); L.post("bearings"); c = L.home/"api/canvas.json"
    before = json.loads(c.read_text()); L.ok(before["title"] == "Firstmate" and "Routines" not in before["body"], "new canvas is named Firstmate; no Routines without a list")
    # Put the home in the state an earlier version leaves: a canvas named Bearings, no title in the receipt.
    before["title"] = "Bearings"; c.write_text(json.dumps(before)); r = json.loads(L.canvas.read_text()); r.pop("title"); r["next_event_check"] = 0; L.canvas.write_text(json.dumps(r))
    n = len(json.loads((L.home/"api/calls.json").read_text())); L.list(board, brew, {**board, "id": "weekly", "title": "Weekly tidy", "every": "weekly", "day": "monday", "at": "09:00"}, saved="2026-12-27 12:00")
    L.cmd("2026-12-28 17:41", "start", "skill-board"); L.cmd("2026-12-28 17:50", "finish", "skill-board", "2026-12-28", "ok", body="Two fixes accepted.")
    L.say("(no session and no sweep from here: the canvas alone works out the missed days)"); L.post("bearings", t="2026-12-31 18:30")
    calls = json.loads((L.home/"api/calls.json").read_text())[n:]; edits = [x for x in calls if x["method"] == "canvases.edit"]
    L.say("  canvas calls: " + str([(x["method"], x["payload"]["changes"][0]["operation"], x["payload"]["canvas_id"]) for x in edits]))
    ren = [x for x in edits if x["payload"]["changes"][0]["operation"] == "rename"]
    L.ok(len(ren) == 1 and ren[0]["payload"]["canvas_id"] == before["id"] and not any("create" in x["method"] for x in calls), "existing Bearings canvas renamed Firstmate in place")
    body = json.loads(c.read_text())["body"]; L.say(body); (EV/"canvas-body.md").write_text(body)
    row = next(x for x in body.splitlines() if "Skill board" in x)
    L.ok("Missed 2 before that" in row and "Late" in row, "missed and late runs shown without firstmate touching them")
    heads = [x for x in body.splitlines() if x.startswith("## ")]; L.ok("## Routines" in heads and "## Underway" in heads, "Routines sits beside current work: "+str(heads))
    return L.close()

def adversarial():
    L = Lab("gap-late-result-schedule-edit"); L.list(board, saved="2026-12-28 12:00"); L.cmd("2026-12-28 17:41", "sweep"); L.cmd("2026-12-29 17:20", "start", "skill-board"); L.cmd("2026-12-29 18:21", "sweep")
    r = L.cmd("2026-12-29 18:25", "finish", "skill-board", "2026-12-28", "failed", body="Could not do Monday.")
    L.ok(r.returncode == 1 and "not finished in time" in r.stderr, "late result refused"); L.ok(L.runs("skill-board") == [("2026-12-28", "unfinished"), ("2026-12-29", "due")], "Tuesday untouched")
    L.cmd("2026-12-29 18:30", "start", "skill-board"); L.cmd("2026-12-29 18:40", "finish", "skill-board", "2026-12-29", "ok", body="Fine.")
    w = L.cmd("2027-01-03 08:00", "sweep").stdout; L.ok(w.count("routine-due") == 1, "after four days closed, one wake"); L.ok(L.runs("skill-board")[2:] == [("2026-12-30", "missed"), ("2026-12-31", "missed"), ("2027-01-01", "missed"), ("2027-01-02", "due")], "earlier days recorded as missed")
    L.cmd("2027-01-03 08:05", "finish", "skill-board", "2027-01-02", "failed", body="Skipping."); n = len(L.runs("skill-board"))
    L.list({**board, "at": "07:00"}, {**board, "id": "oops", "at": "25:00"}, saved="2027-01-03 08:58"); w = L.cmd("2027-01-03 09:00", "sweep").stdout
    L.ok("routine-due" not in w and len(L.runs("skill-board")) == n, "an edited time does not invent runs"); L.ok("routines-list" in w and "oops" in w, "a mistaken entry is named")
    L.ok("routine-due skill-board" in L.cmd("2027-01-04 07:01", "sweep").stdout, "good entry keeps running beside it")
    return L.close()

with ThreadPoolExecutor(5) as pool: results = [f.result() for f in [pool.submit(s) for s in (working, late, quiet, canvas, adversarial)]]
for n, f in results: print(n, "PASS" if not f else f"FAIL {f}")
sys.exit(any(f for _, f in results))
