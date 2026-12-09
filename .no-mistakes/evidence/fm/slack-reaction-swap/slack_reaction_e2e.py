#!/usr/bin/env python3
"""End-to-end driver: owner DM -> eyes -> reply -> check, against a stateful
loopback Slack API that really tracks per-message reactions.

Usage: slack_reaction_e2e.py <path to bin/fm-slack-post.py>
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Thread
import time

HELPER = sys.argv[1]
PAIRING = """SLACK_WORKSPACE_ID='TTEST'
SLACK_APP_ID='ATEST'
SLACK_OWNER_USER_ID='UTEST'
SLACK_DM_CHANNEL_ID='DTEST'
"""
CHIP = {"eyes": "\N{EYES}", "white_check_mark": "✅", "warning": "⚠️"}


class Workspace:
    """A fake Slack that keeps the reaction state a real message would have."""

    def __init__(self):
        self.reactions = {}          # message ts -> list of emoji names (bot's own)
        self.thread = []             # replies posted into the DM thread
        self.timeline = []           # ("api", path, detail) as Slack saw it
        self.inject = {}             # 1-based call index -> (http status, body)
        self.calls = 0
    # --- real Slack semantics, as far as reactions are concerned -------------
    def apply(self, path, body):
        if path == "/api/chat.postMessage":
            ts = f"2000.{self.calls:06d}"
            self.thread.append(body.get("text", ""))
            return 200, {"ok": True, "ts": ts, "channel": "DTEST"}, "posted reply"
        held = self.reactions.setdefault(body["timestamp"], [])
        if path == "/api/reactions.add":
            if body["name"] in held:
                return 200, {"ok": False, "error": "already_reacted"}, "already_reacted"
            held.append(body["name"])
            return 200, {"ok": True}, f"added :{body['name']}:"
        if path == "/api/reactions.remove":
            if body["name"] not in held:
                return 200, {"ok": False, "error": "no_reaction"}, "no_reaction"
            held.remove(body["name"])
            return 200, {"ok": True}, f"removed :{body['name']}:"
        return 200, {"ok": True}, "ok"


class Scenario:
    def __init__(self, title, note=""):
        self.title = title
        self.note = note
        self.workspace = Workspace()
        # rebuild handler bound to this workspace
        fixture = self.workspace

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                fixture.calls += 1
                code, canned = fixture.inject.get(fixture.calls, (None, None))
                if code is not None:
                    fixture.timeline.append((self.path, body, f"<- injected HTTP {code}"))
                    return self.send_json(code, canned)
                code, result, note = fixture.apply(self.path, body)
                fixture.timeline.append((self.path, body, note))
                self.send_json(code, result)

            def send_json(self, code, result):
                raw = json.dumps(result).encode()
                self.send_response(code)
                if code == 429:
                    self.send_header("Retry-After", "30")
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

        self.temp = tempfile.TemporaryDirectory(prefix="fm-slack-evidence-")
        self.home = Path(self.temp.name)
        self.state = self.home / "state" / "slack"
        (self.state / "inbox").mkdir(parents=True)
        (self.home / "config").mkdir()
        (self.home / "config" / "slack-bridge.env").write_text(PAIRING)
        (self.state / "generation").write_text("1\n")
        (self.home / "config" / "slack-bridge.enabled").touch()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        Thread(target=self.server.serve_forever, daemon=True).start()
        self.env = dict(os.environ, FM_HOME=str(self.home),
                        FM_SLACK_TEST_API=f"http://127.0.0.1:{self.server.server_port}")
        self.steps = []

    def owner_dm(self, text="can you rebase the branch?"):
        record = {"n": 1, "generation": 1, "slack_event_id": "Ev1",
                  "slack_ts": "1000.000001", "channel": "DTEST", "thread_ts": None,
                  "user": "UTEST", "text": text, "saved_at": 1000, "state": "read",
                  "refuse_reason": None, "bound_kind": None, "bound_id": None}
        (self.state / "inbox" / "1.json").write_text(json.dumps(record))
        self.text = text
        self.record("owner sends a DM to the bot")

    def run(self, *args, body="", label=None):
        result = subprocess.run([sys.executable, HELPER, *args], input=body, text=True,
                                capture_output=True, env=self.env, timeout=20)
        self.record(label or "fm-slack-post " + " ".join(args),
                    exit=result.returncode, stderr=result.stderr.strip())
        return result

    def elapse_backoff(self):
        spool = self.state / "pending-posts"
        for path in sorted(spool.glob("*.json")):
            job = json.loads(path.read_text())
            job["not_before"] = 0
            path.write_text(json.dumps(job))
        self.record("retry backoff elapses (clock moved forward)")

    def queued(self):
        spool = self.state / "pending-posts"
        if not spool.exists():
            return []
        return [json.loads(p.read_text()).get("reaction") or "post"
                for p in sorted(spool.glob("*.json"))]

    def record(self, what, exit=None, stderr=""):
        chips = self.workspace.reactions.get("1000.000001", [])
        self.steps.append({
            "what": what, "exit": exit, "stderr": stderr,
            "chips": list(chips), "queued": self.queued(),
            "api": len(self.workspace.timeline),
        })

    def report(self, out):
        out(f"\n{'=' * 78}\n{self.title}\n{'=' * 78}")
        if self.note:
            out(self.note)
        seen = 0
        for step in self.steps:
            out(f"\n$ {step['what']}" if step["exit"] is not None else f"\n* {step['what']}")
            if step["exit"]:
                out(f"  exit {step['exit']}  stderr: {step['stderr']}")
            for path, body, note in self.workspace.timeline[seen:step["api"]]:
                detail = body.get("name") or (body.get("text", "")[:40])
                out(f"    -> Slack {path:<24} {detail!r:<22} {note}")
            seen = step["api"]
            chips = " ".join(CHIP.get(name, name) for name in step["chips"]) or "(none)"
            out(f"  Slack shows on the owner's message: {chips}")
            if step["queued"]:
                out(f"  still queued for retry: {step['queued']}")
        out(f"\nthread replies delivered: {self.workspace.thread}")
        final = self.workspace.reactions.get("1000.000001", [])
        out(f"FINAL reaction state: {' '.join(CHIP.get(n, n) for n in final) or '(none)'}"
            f"   -> {final}")
        return final


def main():
    lines = []
    out = lambda text="": (lines.append(text), print(text))

    out("fm-slack-post end-to-end reaction evidence")
    out(f"helper: {HELPER}")
    out("Loopback Slack API tracks real per-message reaction state "
        "(add/remove, already_reacted/no_reaction).")

    results = {}

    a = Scenario(
        "A. Happy path: collect the DM, reply, then the check clears the eyes",
        "This is what the owner sees in Slack for a normal round trip.")
    a.owner_dm()
    a.run("react", "1", "eyes", label="fm-slack-post react 1 eyes  (bot collects the DM)")
    a.run("post", "reply", "1", body="Rebased onto main; 3 commits replayed.",
          label="fm-slack-post post reply 1  (session answers)")
    results["happy"] = a.report(out)

    b = Scenario(
        "B. Deferred eyes add cannot come back after the check",
        "The eyes add is rejected by Slack (503) and stays queued; the reply still\n"
        "lands and adds the check. The queued eyes job must be cancelled so a later\n"
        "drain cannot restore the both-reactions state.")
    b.owner_dm()
    b.workspace.inject[1] = (503, {})
    b.run("react", "1", "eyes", label="fm-slack-post react 1 eyes  (Slack 503 -> queued)")
    b.run("post", "reply", "1", body="Done.", label="fm-slack-post post reply 1")
    b.elapse_backoff()
    b.run("drain", label="fm-slack-post drain  (retry sweep)")
    b.run("drain", label="fm-slack-post drain  (again, nothing left)")
    results["deferred"] = b.report(out)

    c = Scenario(
        "C. A failing removal is best-effort only: never retried, never reported",
        "Slack refuses the removal (missing_scope). The check stays, nothing is\n"
        "re-queued, and `status` reports no error to the owner.")
    c.owner_dm()
    c.workspace.inject[4] = (200, {"ok": False, "error": "missing_scope"})
    c.run("react", "1", "eyes")
    c.run("post", "reply", "1", body="Done.")
    status = c.run("status", label="fm-slack-post status  (what the owner is told)")
    results["failed_removal"] = c.report(out)
    out(f"`status` stdout: {status.stdout!r}   (empty = nothing surfaced to the owner)")

    out("")
    out("-" * 78)
    checks = [
        ("A: only the check remains after the reply",
         results["happy"] == ["white_check_mark"]),
        ("B: eyes never reappears after the check, even via the retry sweep",
         results["deferred"] == ["white_check_mark"]),
    ]
    for label, ok in checks:
        out(f"  {'PASS' if ok else 'FAIL'}  {label}")
    out("-" * 78)
    Path(os.environ["EVIDENCE_OUT"]).write_text("\n".join(lines) + "\n")
    return 0 if all(ok for _, ok in checks) else 1


sys.exit(main())
