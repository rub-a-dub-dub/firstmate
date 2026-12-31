import json,sys,time
from pathlib import Path
from http.server import *
D=Path(sys.argv[1]); n=0
class H(BaseHTTPRequestHandler):
    def log_message(s,*a): pass
    def do_POST(s):
        global n
        p=json.loads(s.rfile.read(int(s.headers["Content-Length"]))); n+=1
        deny=(D/"deny").exists() and s.path.endswith("chat.update")
        r={"ok":False,"error":"message_not_found"} if deny else {"ok":True,"ts":p.get("ts") if s.path.endswith("update") else f"2000.{n:06d}","channel":"DTEST"}
        with open(D/"slack.log","a") as f: f.write(json.dumps({"at":time.time(),"m":s.path[5:],"p":p,"r":r})+"\n")
        b=json.dumps(r).encode(); s.send_response(200); s.send_header("Content-Length",str(len(b))); s.end_headers(); s.wfile.write(b)
    def do_GET(s):
        b=json.dumps({"ok":True,"permalink":"https://test.slack.com/x"}).encode(); s.send_response(200); s.send_header("Content-Length",str(len(b))); s.end_headers(); s.wfile.write(b)
ThreadingHTTPServer(("127.0.0.1",int(sys.argv[2])),H).serve_forever()
