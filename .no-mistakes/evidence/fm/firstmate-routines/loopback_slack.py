"""Loopback Slack API: records calls and canvas state as JSON. Usage: loopback_slack.py <dir>"""
import json, sys
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit
out = Path(sys.argv[1]); calls = []; canvas = {}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, result):
        raw = json.dumps(result).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw))); self.end_headers(); self.wfile.write(raw)
    def do_GET(self):
        q = parse_qs(urlsplit(self.path).query)
        self.reply({"ok": True, "channel": "DTEST", "permalink": "https://test.slack.com/archives/DTEST/p" + q.get("message_ts", ["0"])[0].replace(".", "")})
    def do_POST(self):
        p = json.loads(self.rfile.read(int(self.headers["Content-Length"]))); m = self.path.split("/")[-1]
        r = {"ok": True, "ts": f"2000.{len(calls)+1:06d}", "channel": "DTEST"}
        if m == "conversations.canvases.create":
            r = {"ok": True, "canvas_id": "FCANVAS"}; canvas.update(id="FCANVAS", title=p.get("title"), body=p["document_content"]["markdown"])
        elif m == "files.info": r = {"ok": True, "file": {"id": p.get("file")}}
        elif m == "canvases.edit":
            c = p["changes"][0]
            if c["operation"] == "rename": canvas["title"] = c["title_content"]["markdown"]
            else: canvas["body"] = c["document_content"]["markdown"]
        calls.append({"method": m, "payload": p, "ts": r.get("ts")})
        (out/"calls.json").write_text(json.dumps(calls, indent=1)); (out/"canvas.json").write_text(json.dumps(canvas))
        self.reply(r)
s = ThreadingHTTPServer(("127.0.0.1", 0), H); (out/"port").write_text(str(s.server_port)); s.serve_forever()
