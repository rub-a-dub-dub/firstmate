"""Drive the real Firstmate scripts against a loopback Slack. Synthetic: Slack, the captured
screen, the typing app's answer, and Skydive's window geometry. Real: every bin/ script,
the watch runner and its clock, the wake queue, sips, and the Claude describing call."""
import asyncio, base64, json, os, runpy, subprocess, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread
from urllib.parse import parse_qs, urlsplit
import shutil
name, W, EV, ROOT = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4])
D = W / name; home, user, fakes = D/"home", D/"user", D/"fakes"
for p in (home/"config", home/"state", user/"Applications/Firstmate Screen.app", fakes): p.mkdir(parents=True)
real = os.environ["HOME"]
def tool(n, body): (fakes/n).write_text(body); (fakes/n).chmod(0o755)
tool("claude", f'#!/bin/sh\necho call >> {D}/claude.log\nHOME="{real}" exec "{real}/.local/bin/claude" "$@"\n')
tool("open", f'''#!/usr/bin/env python3
import json, pathlib, shutil, sys
D=pathlib.Path({str(D)!r}); req, work = sys.argv[-2], pathlib.Path(sys.argv[-1])
open(D/"open.log","a").write(req+"\\n"); r={{"status":"ok","granted":True,"accessibility":True}}
if req=="send":
    (work/"text").unlink(); r["status"]=(D/"typing").read_text().strip() if (D/"typing").exists() else "ok"; r["left"]=False
else:
    shutil.copy((D/"screen").read_text().strip(), work/"display-1.png"); r["displays"]=[{{"screen":"display-1.png"}}]
(work/"result.json").write_text(json.dumps(r))
''')
tool("swiftc", f'#!/bin/sh\nfor o; do :; done\nprintf \'#!/bin/sh\\ncat {D}/geometry\\n\' > "$o"\nchmod +x "$o"\n')
disp=[0,0,1920,1080]; IDLE=[[disp],[[104,8,9,509,116]]]; WORK=[[disp],[[104,8,9,509,320],[106,*disp]]]
geo=lambda g:(D/"geometry").write_text(json.dumps(g)); screen=lambda s:(D/"screen").write_text(str(W/f"{s}.png"))
geo(IDLE); screen("a")
log=open(EV/f"{name}.txt","w"); T0=time.time()
def say(*a):
    line=f"[+{time.time()-T0:5.1f}s] "+" ".join(map(str,a)); print(name,line,flush=True); print(line,file=log,flush=True)
uploads, errors, thread, count = [], {}, [], [0]
class S(BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def out(self, r, ctype="application/json", code=200):
        raw=r if isinstance(r,bytes) else json.dumps(r).encode()
        self.send_response(code)
        if code==429: self.send_header("Retry-After","5")
        self.send_header("Content-Type",ctype); self.send_header("Content-Length",str(len(raw))); self.end_headers(); self.wfile.write(raw)
    def do(self, m, p):
        if m in errors:
            e=errors[m]; say(f"SLACK {m} -> {e}")
            return self.out({"ok":False,"error":"ratelimited"},code=429) if e==429 else self.out({"ok":False,"error":e})
        count[0]+=1; o=f"http://127.0.0.1:{self.server.server_port}"; r={"ok":True,"channel":"DTEST","ts":f"2000.{count[0]:06d}"}
        if m=="files.getUploadURLExternal": uploads.append([p["filename"],None]); r.update(upload_url=f"{o}/upload/{len(uploads)}",file_id=f"F{len(uploads)}")
        elif m=="files.info": r["file"]={"url_private_download":f"{o}/private/{p['file']}"}
        elif m=="files.completeUploadExternal":
            r["files"]=[{"id":f["id"]} for f in p["files"]]; t=json.loads(p["blocks"])[0]["text"]["text"]
            say("SLACK PICTURE POST thread",p["thread_ts"],[f["title"] for f in p["files"]],"\n    "+t.replace("\n","\n    "))
            thread.append(("bot",t,[int(f["id"][1:]) for f in p["files"]]))
        elif m in("chat.postMessage","chat.update"): say("SLACK",m,"thread",p.get("thread_ts") or p.get("ts"),repr(p["text"])); thread.append(("bot",("(status edited) " if m=="chat.update" else "")+p["text"],[]))
        self.out(r)
    def do_GET(self):
        u=urlsplit(self.path)
        if u.path.startswith("/private/F"): say("SLACK download",u.path); return self.out(uploads[int(u.path[10:])-1][1],"image/png")
        self.do(u.path[5:],{k:v[0] for k,v in parse_qs(u.query).items()})
    def do_POST(self):
        raw=self.rfile.read(int(self.headers["Content-Length"]))
        if self.path.startswith("/upload/"): uploads[int(self.path[8:])-1][1]=raw; return self.out({"ok":True})
        self.do(self.path[5:],json.loads(raw))
srv=ThreadingHTTPServer(("127.0.0.1",0),S); Thread(target=srv.serve_forever,daemon=True).start()
for k in list(os.environ):
    if k.startswith("FM_") or k=="NO_MISTAKES_GATE": del os.environ[k]
os.environ.update(FM_HOME=str(home),HOME=str(user),PATH=f"{fakes}:{os.environ['PATH']}",FM_SLACK_TEST_API=f"http://127.0.0.1:{srv.server_port}")
subprocess.run(["git","-C",home,"init","-q"],check=True); (home/"AGENTS.md").touch(); (home/"bin").symlink_to(ROOT/"bin")
api=runpy.run_path(str(ROOT/"bin/fm-slack-listen.py"))
inbox=api["Inbox"](home,home/"config",home/"state")
inbox.pair_path.write_text("SLACK_WORKSPACE_ID=TTEST\nSLACK_APP_ID=ATEST\nSLACK_OWNER_USER_ID=UTEST\nSLACK_DM_CHANNEL_ID=DTEST\n")
inbox.prepare(); inbox.generation.write_text("1\n"); inbox.marker.touch(); os.utime(inbox.marker,(T0-300,T0-300)); (home/"config/skydive-typing").touch()
pairing=api["Pairing"].load(inbox.pair_path)
class NoHistory(api["Slack"]):
    def request(self,m,a,*,app=False): return {"messages":[]}
class Sock:
    def __init__(s): s.f=asyncio.Queue(); s.a=asyncio.Queue(); s.f.put_nowait({"type":"hello","connection_info":{"app_id":"ATEST"}})
    async def recv(s): return json.dumps(await s.f.get())
    async def send(s,x): await s.a.put(x)
queue=home/"state/.wake-queue"
wakes=lambda: queue.read_text().splitlines() if queue.exists() else []
def check(ok,what): say("PASS" if ok else "FAIL",what); bad.append(what) if not ok else None
bad=[]
opens=lambda: [r for r in (D/"open.log").read_text().split() if r.startswith("displays")] if (D/"open.log").exists() else []
claudes=lambda: (D/"claude.log").read_text().count("call") if (D/"claude.log").exists() else 0
def saved(n,text):  # an ordinary DM the session has already collected, its own thread
    ts=f"{time.time():.6f}"; thread.append(("owner",text,[])); say(f"OWNER DM {n}: {text!r}")
    (home/f"state/slack/inbox/{n}.json").write_text(json.dumps({"n":n,"generation":1,"slack_event_id":f"Ev{n}","slack_ts":ts,"channel":"DTEST","thread_ts":None,"user":"UTEST","text":text,"saved_at":time.time(),"state":"read","refuse_reason":None,"bound_kind":None,"bound_id":None}))
async def cmd(*a,body=""):
    say("$",*a,f"<<< {body!r}" if body else "")
    p=await asyncio.create_subprocess_exec(str(ROOT/a[0]),*a[1:],stdin=-1,stdout=-1,stderr=-1); o,e=await p.communicate(body.encode())
    say(f"  exit {p.returncode}:",(o+e).decode().strip()); return p.returncode,o.decode()
async def until(f,s,what):
    end=time.time()+s
    while not f():
        if time.time()>end: check(False,what); return False
        await asyncio.sleep(.1)
    check(True,what); return True
async def listener():
    sock=Sock(); br=api["Bridge"](inbox,pairing,inbox.enabled(),NoHistory("xapp-f","xoxb-f")); t=asyncio.create_task(br.run_socket(sock)); await asyncio.sleep(.5); k=[0]
    async def dm(text):
        k[0]+=1; thread.append(("owner",text,[])); say("OWNER SOCKET EVENT:",repr(text))
        await sock.f.put({"type":"events_api","envelope_id":f"e{k[0]}","payload":{"type":"event_callback","event_id":f"Ev{k[0]}","team_id":"TTEST","api_app_id":"ATEST","event":{"type":"message","user":"UTEST","channel":"DTEST","channel_type":"im","text":text,"ts":f"{time.time():.6f}"}}})
        end=time.time()+15
        while time.time()<end:
            r=[r for r in inbox.records() if r["slack_event_id"]==f"Ev{k[0]}"]
            if r and r[0].get("skydive",{}).get("state")=="replied": say("  record:",r[0]["n"],r[0]["skydive"]["outcome"],"watched",r[0]["skydive"].get("watched")); return r[0]["n"]
            await asyncio.sleep(.05)
        if t.done(): say("listener died",t.exception())
        check(False,"listener answered"); return 0
    return dm,t
last=lambda: next((x for x in reversed(thread) if x[0]=="bot" and x[2]),("bot","",[]))
def files(pictures): return [uploads[i-1] for i in pictures]
async def questions():
    saved(1,"do you see a `4` on the screenshot and where?")
    rc,_=await cmd("bin/fm-screen.sh","look","1","--question","-",body="do you see a `4` on the screenshot and where?")
    p=last(); f=files(p[2]); check(rc==0 and p[1].lower().startswith("yes") and "right" in p[1].lower(),"answer comes first and says where")
    check([x[0] for x in f]==["close-up.png","display-1.png"],"a close-up precedes the whole picture")
    if len(f)==2: (EV/"question-close-up.png").write_bytes(f[0][1]); (EV/"question-whole-picture.png").write_bytes(f[1][1])
    before=len(opens()); screen("c"); say("(the screen now shows 9 and 'kitchen plan')")
    saved(2,"and what is the heading of the notes?")
    rc,_=await cmd("bin/fm-screen.sh","look","2","--question","-","--recent",body="and what is the heading of the notes?")
    p=last(); check(rc==0 and "garden" in p[1].lower() and "kitchen" not in p[1].lower() and "From the picture taken at" in p[1],"follow-up in a new DM answers from the picture just taken")
    check(len(opens())==before,"follow-up took no new picture")
    saved(3,"look again, do you see a 4 now?")
    rc,_=await cmd("bin/fm-screen.sh","look","3","--question","-",body="look again, do you see a 4 now?")
    p=last(); check(rc==0 and p[1].lower().startswith("no") and len(opens())==before+1,"look again takes a new picture and sees no 4")
async def refused():
    saved(1,"what's here?"); rc,_=await cmd("bin/fm-screen.sh","look","1","--question","-",body="What is the heading of the notes?")
    check(rc==0,"first picture posted"); screen("c"); errors["files.completeUploadExternal"]="not_allowed"
    saved(2,"look again"); rc,_=await cmd("bin/fm-screen.sh","look","2","--question","-",body="look again: what is the heading?"); check(rc==3,"refused upload is reported as text only")
    errors.clear(); n=len(opens()); saved(3,"do you see a 9?")
    rc,_=await cmd("bin/fm-screen.sh","look","3","--question","-","--recent",body="do you see a 9, and where?")
    p=last(); check(rc==0 and len(opens())==n+1 and "This is a new picture" in p[1] and p[1].lower().startswith("yes"),"follow-up never falls back to the older picture, and says why it is new")
async def quick():
    screen("b"); dm,t=await listener(); n=await dm("!skydive What is 2+2? Just answer.")
    say("(Skydive's geometry is idle at every sample: the job was never seen working)")
    await until(lambda: any(f"skydive-stopped dm={n} " in w for w in wakes()),25,"a job no sample saw still raises skydive-stopped"); say("wake:",*wakes())
    check("2+2" not in "".join(wakes()),"wake carries none of the owner's words")
    rc,_=await cmd("bin/fm-screen.sh","look",str(n),"--about","skydive")
    check(rc==0 and "4" in last()[1] and "skydive" in last()[1][:60].lower(),"reply starts with the outcome of what was asked")
    await until(lambda: not (home/"state/slack/skydive.json").exists(),10,"the watch ended by itself"); check(len(wakes())==1,"exactly one ping")
    t.cancel()
async def backtoback():
    screen("b"); dm,t=await listener(); a=await dm("!skydive Open the garden page."); await asyncio.sleep(3); b=await dm("!skydive What is 2+2?")
    await until(lambda: any(f"skydive-stopped dm={a} " in w for w in wakes()),5,"the first job is raised when the second message replaces it")
    await until(lambda: any(f"skydive-stopped dm={b} " in w for w in wakes()),25,"the second job raises its own ping"); say("wakes:\n    "+"\n    ".join(wakes()))
    u,c,o=len(uploads),claudes(),len(opens()); rc,_=await cmd("bin/fm-screen.sh","look",str(a),"--about","skydive")
    check(rc==3 and (len(uploads),claudes(),len(opens()))==(u,c,o) and "Another message was sent" in thread[-1][1],"late look at the first posts words only: no picture, no judgement")
    rc,_=await cmd("bin/fm-screen.sh","look",str(b),"--about","skydive"); check(rc==0 and "4" in last()[1],"look at the second judges the screen")
    k=len(wakes()); (D/"typing").write_text("working"); await until(lambda: not (home/"state/slack/skydive.json").exists(),10,"watch over")
    c=await dm("!skydive too early"); check("Not sent" in thread[-1][1] and not (home/"state/slack/skydive.json").exists(),"a message Skydive refused starts no watch")
    await asyncio.sleep(13); check(len(wakes())==k,"and raises no ping"); t.cancel()
async def ratelimit():
    dm,t=await listener(); geo(WORK); a=await dm("!skydive Long job"); await asyncio.sleep(3)
    errors["chat.postMessage"]=429; saved(50,"watch skydive for me"); rc,_=await cmd("bin/fm-skydive.sh","watch","50")
    check((home/"state/slack/skydive.json").exists(),"the moved watch is on disk while Slack refuses its status message")
    await asyncio.sleep(3); geo(IDLE); say("(Skydive goes idle)")
    await until(lambda: any("skydive-stopped" in w for w in wakes()),25,"the running job's stop is still raised"); say("wake:",*wakes()); check(len(wakes())==1 and "dm=50 " in wakes()[0],"raised once, in the new thread")
    errors.clear(); await cmd("bin/fm-skydive.sh","stop"); t.cancel()
try: asyncio.run(asyncio.wait_for({"questions":questions,"refused":refused,"quick":quick,"backtoback":backtoback,"ratelimit":ratelimit}[name](),200))
except Exception as e: import traceback; traceback.print_exc(); bad.append(repr(e)); say("ERROR",repr(e))
(home/"config/slack-bridge.enabled").unlink(missing_ok=True); (home/"state/slack/skydive.json").unlink(missing_ok=True)
esc=lambda s:s.replace("&","&amp;").replace("<","&lt;").replace("\n","<br>")
rows="".join(f'<div class={w}><b>{"Owner" if w=="owner" else "Firstmate"}</b><p>{esc(x)}</p>'+"".join(f'<figure><img src="data:image/png;base64,{base64.b64encode(uploads[i-1][1]).decode()}"><figcaption>{uploads[i-1][0]}</figcaption></figure>' for i in p)+"</div>" for w,x,p in thread)
(W/f"{name}-thread.html").write_text('<meta charset=utf8><style>body{font:16px Helvetica;margin:24px;width:850px}.owner{border-left:4px solid #888}.bot{border-left:4px solid #285}div{padding:4px 14px;margin:10px 0}img{height:210px;border:1px solid #999}figure{display:inline-block;margin:4px}figcaption{font-size:12px}p{margin:4px 0}</style><h3>Messages captured by the loopback Slack ('+name+', synthetic screens)</h3>'+rows)
say("RESULT","FAIL: "+"; ".join(bad) if bad else "all checks passed"); sys.exit(bool(bad))
