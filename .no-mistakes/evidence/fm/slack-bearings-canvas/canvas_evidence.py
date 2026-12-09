"""Drive the real bin/fm-slack-post.py against a loopback Slack and capture the
Bearings canvas exactly as it is published to the owner's DM."""
import json, os, subprocess, sys, tempfile, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread

ROOT = Path(sys.argv[1])
OUT = Path(sys.argv[2])
HELPER = str(ROOT / "bin" / "fm-slack-post.py")
PAIRING = ("SLACK_WORKSPACE_ID='TTEST'\nSLACK_APP_ID='ATEST'\n"
           "SLACK_OWNER_USER_ID='UTEST'\nSLACK_DM_CHANNEL_ID='DTEST'\n")
calls = []


class FakeSlack(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        calls.append({"api": self.path, "payload": payload})
        if self.path.endswith("conversations.canvases.create"):
            result = {"ok": True, "canvas_id": "FBEARINGS"}
        elif self.path.endswith("files.info"):
            result = {"ok": True, "file": {"id": payload.get("file")}}
        else:
            result = {"ok": True, "ts": "2000.000001", "channel": "DTEST"}
        raw = json.dumps(result).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlack)
Thread(target=server.serve_forever, daemon=True).start()
temp = tempfile.TemporaryDirectory(prefix="fm-bearings-evidence-")
home = Path(temp.name)
state, config = home / "state" / "slack", home / "config"
(state / "inbox").mkdir(parents=True)
config.mkdir()
(config / "slack-bridge.env").write_text(PAIRING)
(state / "generation").write_text("1\n")
(config / "slack-bridge.enabled").touch()
snapshot_path = home / "bearings.json"
env = dict(os.environ, FM_HOME=str(home),
           FM_SLACK_TEST_BEARINGS_SNAPSHOT=str(snapshot_path),
           FM_SLACK_TEST_API=f"http://127.0.0.1:{server.server_port}")
receipt = state / "bearings.json"


def set_snapshot(**fields):
    body = {"schema": "fm-bearings.v1", "generated": fields.pop("generated", "g1"),
            "decisions_open": [], "in_flight": [], "landed": [], "recorded_prs": [],
            "gates": [], "secondmates": [], "contributions": {"proven_clear": True}}
    body.update(fields)
    snapshot_path.write_text(json.dumps(body))


def run(*args):
    done = subprocess.run([sys.executable, HELPER, *args], input="", text=True,
                          capture_output=True, env=env, timeout=30)
    assert done.returncode == 0, done.stderr
    return done


def elapse(periodic=False):
    data = json.loads(receipt.read_text())
    if periodic:
        data["next_check"] = 0
    data["next_event_check"] = 0
    receipt.write_text(json.dumps(data))


def canvas_markdown():
    for call in reversed(calls):
        if call["api"] == "/api/canvases.edit":
            return call["payload"]["changes"][0]["document_content"]["markdown"]
        if call["api"] == "/api/conversations.canvases.create":
            return call["payload"]["document_content"]["markdown"]
    raise AssertionError("no canvas body was published")


transcript = []


def note(line):
    transcript.append(line)
    print(line)


# A fleet mid-flight: a decision to make, a reviewed PR, a PR whose registration
# has not landed yet, a merge, running checks, completions and queued work.
billing = "https://github.com/acme/billing/pull/412"
reader = "https://github.com/acme/reader/pull/318"
inbox = "https://github.com/acme/inbox/pull/77"
docs = "https://github.com/acme/docs/pull/205"
set_snapshot(
    decisions_open=[{"id": "rollout-id", "key": "rollout-id", "owner": "(main)",
                     "title": "Rollout: pick the staged window",
                     "summary": "Rollout: pick the staged window: options discussed privately"}],
    in_flight=[
        {"id": "billing-id", "name": "Ship the billing fix", "state": "done", "ready": True,
         "doing": f"done: PR {billing} checks green"},
        {"id": "inbox-id", "name": "Ship the inbox retry", "state": "done", "ready": True,
         "doing": "run passed: PR open"},
        {"id": "docs-id", "name": "Land the operator docs", "state": "done", "merged": True,
         "doing": "run passed: PR merged"},
        {"id": "import-id", "name": "Stabilize the importer", "state": "working",
         "doing": "ci running: 3 of 7 checks"},
        {"id": "reader-id", "name": "Ship the reader fix", "state": "done", "ready": False,
         "doing": "working: PR checks still running"},
        {"id": "search-id", "name": "Rework the search index", "state": "blocked",
         "doing": "blocked: waiting on the schema change"},
    ],
    landed=[{"id": "cache-id", "what": "Fixed the cache stampede",
             "artifact": "https://github.com/acme/billing/pull/408", "owner": "(main)"},
            {"id": "flags-id", "what": "Retired the legacy flags",
             "artifact": "https://github.com/acme/platform/pull/91", "owner": "(main)"}],
    gates=[{"id": "migrate-id", "title": "Migrate the ledger tables",
            "reason": "until 2027-01-02: private note"},
           {"id": "schema-id", "title": "Change the schema", "blocked_by": "import-id"}],
    recorded_prs=[{"id": "billing-id", "url": billing}, {"id": "reader-id", "url": reader},
                  {"id": "docs-id", "url": docs}],
    contributions={"checked": 6, "known": 6, "proven_clear": True},
)
note("$ fm-slack-post.py bearings        # first check after `fm-slack.sh enable`")
run("bearings")
note("  -> " + " ".join(call["api"] for call in calls))
note("  -> canvas title: " + json.dumps(calls[0]["payload"]["title"]))
note("  -> canvas tab created on channel " + calls[0]["payload"]["channel_id"] + " (the owner's Firstmate DM)")
first = canvas_markdown()
(OUT / "bearings-canvas.md").write_text(first)

baseline = len(calls)
note("")
note("$ fm-slack-post.py bearings        # 30-minute backstop, nothing moved")
elapse(periodic=True)
run("bearings")
note("  -> " + " ".join(call["api"] for call in calls[baseline:])
     + "   (liveness probe only, no rewrite)")
assert [c["api"] for c in calls[baseline:]] == ["/api/files.info"], calls[baseline:]

baseline = len(calls)
note("")
note("$ fm-slack-post.py bearings        # a task moved state: inbox PR merged")
set_snapshot(generated="g2", in_flight=[
    {"id": "inbox-id", "name": "Ship the inbox retry", "state": "done", "merged": True,
     "doing": "run passed: PR merged"}],
    landed=[{"id": "cache-id", "what": "Fixed the cache stampede",
             "artifact": "https://github.com/acme/billing/pull/408", "owner": "(main)"}],
    recorded_prs=[{"id": "inbox-id", "url": inbox}],
    contributions={"checked": 1, "known": 1, "proven_clear": True})
(state / "bearings-changed").touch()
run("bearings")
note("  -> " + (" ".join(call["api"] for call in calls[baseline:]) or "(no call)")
     + "   debounce window still open: at most one rewrite every 5 minutes")
assert len(calls) == baseline, calls[baseline:]
elapse()
run("bearings")
note("  -> " + " ".join(call["api"] for call in calls[baseline:])
     + "   debounce elapsed: the standing canvas is rewritten in place")
assert calls[-1]["api"] == "/api/canvases.edit"
assert calls[-1]["payload"]["canvas_id"] == "FBEARINGS"
assert calls[-1]["payload"]["changes"][0]["operation"] == "replace"
(OUT / "bearings-canvas-after-move.md").write_text(canvas_markdown())

note("")
note("cadence recorded in state/slack/bearings.json:")
data = json.loads(receipt.read_text())
now = time.time()
note(f"  next periodic check in {round((data['next_check'] - now) / 60)} min"
     f" · next event-driven rewrite no sooner than {round((data['next_event_check'] - now) / 60)} min")

(OUT / "slack-api-transcript.json").write_text(json.dumps(calls, indent=2) + "\n")
(OUT / "cli-transcript.txt").write_text("\n".join(transcript) + "\n")
print("\n=== canvas markdown published to the DM ===\n")
print(first)
server.shutdown()
temp.cleanup()
