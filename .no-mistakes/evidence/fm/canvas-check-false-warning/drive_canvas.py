"""Drive the real bin/fm-slack.sh + fm-slack-post.py CLI against a localhost Slack
emulator written for this run (not the repo's fixture). argv: label bin-dir ..."""
import json, os, subprocess, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit
PAIR = {"SLACK_WORKSPACE_ID":"TTEST","SLACK_APP_ID":"ATEST","SLACK_OWNER_USER_ID":"UTEST","SLACK_DM_CHANNEL_ID":"DTEST"}
READ = {"files.info": "file", "conversations.info": "channel"}
ALIVE = threading.Event()
class S:  force = {}; calls = []; canvases = {}; attached = None
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def handle_any(self):
        u = urlsplit(self.path); m = u.path.rsplit("/", 1)[1]
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        # Slack read methods take query/form args; a JSON body is ignored.
        args = q if m in READ else json.loads(raw)
        S.calls.append(f"{self.command} {m}")
        code, r = 200, None
        if m in S.force:
            r = S.force[m]
            if r == "HANG": ALIVE.wait(20); return
            if isinstance(r, int): code, r = r, {}
            else: r = {"ok": False, "error": r}
        elif m in READ and READ[m] not in args: r = {"ok": False, "error": "missing_argument"}
        elif m == "files.info":
            r = {"ok": True, "file": {"id": args["file"]}} if args["file"] in S.canvases else {"ok": False, "error": "file_not_found"}
        elif m == "conversations.info":
            r = {"ok": True, "channel": {"id": args["channel"], "properties": {"canvas": {"file_id": S.attached}}}}
        elif m == "conversations.canvases.create":
            S.attached = f"FLAB{len(S.canvases)}"; S.canvases[S.attached] = "pending"; r = {"ok": True, "canvas_id": S.attached}
        elif m == "canvases.edit":
            c = args["changes"][0]
            if c["operation"] == "replace": S.canvases[args["canvas_id"]] = c["document_content"]["markdown"]
            r = {"ok": True}
        b = json.dumps(r).encode()
        self.send_response(code); self.send_header("Content-Type","application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    do_GET = do_POST = handle_any
srv = ThreadingHTTPServer(("127.0.0.1", 0), H); threading.Thread(target=srv.serve_forever, daemon=True).start()

def lab(bin_dir):
    S.force, S.calls, S.canvases, S.attached = {}, [], {}, None
    t = tempfile.TemporaryDirectory(prefix="fm-canvas-lab-"); h = Path(t.name)
    (h/"config").mkdir(); (h/"state/slack/inbox").mkdir(parents=True)
    (h/"config/slack-bridge.env").write_text("".join(f"{k}={v}\n" for k, v in PAIR.items()))
    (h/"state/slack/generation").write_text("1\n"); (h/"config/slack-bridge.enabled").touch()
    env = {k: v for k, v in os.environ.items() if not k.startswith("FM_")}
    env.update(FM_HOME=str(h), FM_SLACK_TEST_API=f"http://127.0.0.1:{srv.server_port}", FM_SLACK_TEST_BEARINGS_SNAPSHOT=str(h/"snap.json"))
    # fm-slack.sh only serves a primary-shaped home: a plain checkout with AGENTS.md and bin/.
    subprocess.run(["git", "-C", str(h), "init", "-q"], check=True); (h/"AGENTS.md").touch(); (h/"bin").symlink_to(bin_dir)
    snap(h, [])
    def run(*a):
        p = subprocess.run(a, env=env, text=True, capture_output=True, timeout=30); return p.returncode, (p.stdout+p.stderr).strip()
    def tick():
        f = h/"state/slack/bearings.json"
        if f.exists():
            d = json.loads(f.read_text()); d["next_check"] = d["next_event_check"] = 0; f.write_text(json.dumps(d))
        S.calls.clear(); rc, out = run(sys.executable, "-B", str(bin_dir/"fm-slack-post.py"), "bearings"); assert rc == 0, out
    def show(title):
        d = json.loads((h/"state/slack/bearings.json").read_text())
        rc, out = run("bash", str(bin_dir/"fm-slack.sh"), "status")
        print(f"  -- {title}\n     slack calls : {S.calls}\n     saved       : error={d.get('error')!r} error_code={d.get('error_code')!r} canvas_id={d.get('canvas_id')!r} digest={'kept' if d.get('digest') else None}")
        print(f"     $ fm-slack.sh status (exit {rc})"); print("\n".join("       "+l for l in out.splitlines()) or "       (nothing)")
        return d, out
    return t, h, tick, show
def snap(h, gates):
    (h/"snap.json").write_text(json.dumps({"schema":"fm-bearings.v1","generated":"x","decisions_open":[],"in_flight":[],"landed":[],"recorded_prs":[],"gates":gates,"secondmates":[],"contributions":{"proven_clear":True}}))

for label, b in zip(sys.argv[1::2], sys.argv[2::2]):
    b = Path(b); print(f"\n######## {label}")
    t, h, tick, show = lab(b); tick(); show("canvas first published")
    tick(); show("S1 unchanged canvas, healthy Slack: existence check")
    for f in ("access_denied", 503, "Bad: xoxb-secret", "HANG", "free_teams_cannot_edit_standalone_canvases", "a"*81):
        S.force = {"files.info": f}; tick(); show(f"S2 unchanged canvas, files.info answers {f!r}")
    print("     secret in saved state:", "xoxb-secret" in (h/"state/slack/bearings.json").read_text())
    S.force = {}; tick(); show("S3 Slack recovers")
    snap(h, [{"id":"g","title":"Add an import"}]); S.force = {"canvases.edit": "free_teams_cannot_edit_standalone_canvases"}; tick(); show("S4 content changed, canvases.edit refused (42-char code)")
    S.force = {}; tick(); show("S4b retry succeeds"); print("     new text on canvas:", "Add an import" in S.canvases[S.attached])
    S.canvases.clear(); S.attached = None; tick(); show("S5 owner deleted the canvas (file_not_found)")
    t.cleanup()
    for step, force in (("create", {"conversations.canvases.create":"ratelimited"}), ("lookup", {"conversations.canvases.create":"channel_canvas_already_exists","conversations.info":"ratelimited"})):
        t, h, tick, show = lab(b); S.force = force; tick(); show(f"S6 first publish, {step} refused"); t.cleanup()
ALIVE.set(); srv.shutdown()
