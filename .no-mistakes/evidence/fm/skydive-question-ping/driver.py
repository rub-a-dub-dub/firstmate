import fcntl,json,os,signal,subprocess,sys,time,traceback
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
from pathlib import Path
from threading import Thread
LAB=Path(sys.argv[1]).resolve(); EV=Path(sys.argv[2]); BIN=Path(sys.argv[3]).resolve(); which=sys.argv[4]
D=[0,0,1920,1080]
WORK=[[D],[[104,1385,130,509,150],[106,*D]]]; IDLE=[[D],[[104,1385,130,509,116]]]
TYPED=[[D],[[104,1385,130,509,184],[106,*D]]]; MOVED=[[D],[[104,40,600,509,150],[106,*D]]]
PAIR="SLACK_WORKSPACE_ID=TTEST\nSLACK_APP_ID=ATEST\nSLACK_OWNER_USER_ID=UTEST\nSLACK_DM_CHANNEL_ID=DTEST\n"
class Lane:
    def __init__(s,name):
        s.name=name; s.dir=LAB/name; s.home=s.dir/"home"; s.t0=time.time(); s.posts=[]; s.pics={}; s.fail=0
        for p in(s.home/"config",s.home/"state/slack/inbox",s.dir/"user/Applications/Firstmate Screen.app"): p.mkdir(parents=True)
        s.out=open(EV/f"{name}-transcript.txt","w")
        lane=s
        class H(BaseHTTPRequestHandler):
            def log_message(self,*a): pass
            def do_POST(self):
                raw=self.rfile.read(int(self.headers["Content-Length"])); m=self.path.split("/api/")[-1]; r={"ok":True}
                if self.path.startswith("/upload/"): lane.pics["F"+self.path.split("/")[-1]]=raw
                else: lane.got(m,json.loads(raw),r)
                lane.reply(self,r)
            def do_GET(self):
                from urllib.parse import urlsplit,parse_qs
                u=urlsplit(self.path); r={"ok":True}; p={k:v[0] for k,v in parse_qs(u.query).items()}
                if "getUploadURL" in u.path:
                    n=len(lane.pics)+1; r.update(upload_url=f"http://127.0.0.1:{self.server.server_port}/upload/{n}",file_id=f"F{n}")
                lane.reply(self,r)
        sv=ThreadingHTTPServer(("127.0.0.1",0),H); Thread(target=sv.serve_forever,daemon=True).start()
        s.env={k:v for k,v in os.environ.items() if not k.startswith(("FM_","NO_MISTAKES"))}
        s.env.update(FM_HOME=str(s.home),HOME=str(s.dir/"user"),LANE=str(s.dir),PATH=f"{LAB}/fakes:{os.environ['PATH']}",FM_SLACK_TEST_API=f"http://127.0.0.1:{sv.server_port}")
        subprocess.run(["git","-C",s.home,"init","-q"],check=True,env=s.env)
        (s.home/"AGENTS.md").touch(); (s.home/"bin").symlink_to(BIN)
        (s.home/"config/slack-bridge.env").write_text(PAIR); (s.home/"config/slack-bridge.enabled").touch(); (s.home/"state/slack/generation").write_text("1\n")
        s.read(WORK); s.scene("working")
    def reply(s,h,r):
        b=json.dumps(r).encode(); h.send_response(200); h.send_header("X-OAuth-Scopes","chat:write,files:write"); h.send_header("Content-Length",str(len(b))); h.end_headers(); h.wfile.write(b)
    def got(s,m,p,r):
        r.update(ts=f"2000.{int(time.time()*1000)%1000000:06d}",channel="DTEST")
        if m=="chat.postMessage" or m=="files.completeUploadExternal":
            if m[0]=="f": text=json.loads(p["blocks"])[0]["text"]["text"]; r["files"]=[{"id":f["id"]} for f in p["files"]]; pic=[f["id"] for f in p["files"]]
            else: text=p["text"]; pic=[]
            bl=p.get("blocks") or []; bl=json.loads(bl) if isinstance(bl,str) else bl
            bt=[e["text"]["text"] for b in bl for e in b.get("elements",[]) if e.get("type")=="button"]
            s.posts.append(dict(text=text,pics=pic,buttons=bt,thread=p.get("thread_ts"),at=time.time()))
            s.say(f"SLACK POST thread={p.get('thread_ts')} picture={'yes' if pic else 'no'} buttons={bt}: {text!r}")
    def say(s,x):
        l=f"[+{time.time()-s.t0:6.1f}s] {x}"; print(s.name,l,flush=True); s.out.write(l+"\n"); s.out.flush()
    def read(s,x): t=s.dir/"r.tmp"; t.write_text(json.dumps(x)); t.rename(s.dir/"reading.json")
    def scene(s,x): (s.dir/"scene").write_text(x)
    def dm(s,n,text,thread=None,**f):
        (s.home/f"state/slack/inbox/{n}.json").write_text(json.dumps(dict(n=n,generation=1,slack_ts=f"1000.{n:06d}",channel="DTEST",thread_ts=thread,user="UTEST",text=text,state="read",**f)))
        s.say(f"OWNER DM {n}: {text}")
    def cmd(s,*a):
        r=subprocess.run(["bash",BIN/"fm-skydive.sh",*map(str,a)],env=s.env,capture_output=True,text=True)
        s.say(f"$ fm-skydive.sh {' '.join(map(str,a))} -> exit {r.returncode} {(r.stdout+r.stderr).strip()}"); return r
    def st(s):
        try: return json.loads((s.home/"state/slack/skydive.json").read_text())
        except FileNotFoundError: return {}
    def caps(s):
        try: return (s.dir/"captures.log").read_text().splitlines()
        except FileNotFoundError: return []
    def due(s,ago=1):
        """Five minutes pass: only the saved due time is moved, under the watch's own lock."""
        p=s.home/"state/slack/skydive.json"
        with open(p.with_suffix(".lock"),"a") as l:
            fcntl.flock(l,fcntl.LOCK_EX); w=json.loads(p.read_text()); w["looks"]["next"]=int(time.time())-ago
            t=p.with_suffix(".t"); t.write_text(json.dumps(w)); t.chmod(0o600); t.rename(p)
    def wait(s,f,why,t=120):
        e=time.time()+t
        while not f():
            if time.time()>e: raise AssertionError(f"timeout: {why}; looks={s.st().get('looks')}")
            time.sleep(.2)
    def look(s,scene="working"):
        s.scene(scene); n=len(s.caps()); s.due(); s.wait(lambda:len(s.caps())>n,"picture",20)
        s.wait(lambda:"turn" not in s.st().get("looks",{}),"turn end",200)
        left=list((s.home/"state/screen").glob("watch-*"))
        s.say(f"LOOK at scene '{scene}': pictures so far {len(s.caps())}, looks={s.st()['looks']}, local pictures left={len(left)}"); s.ok(not left,"local picture deleted")
    def quiet(s,what):
        """Two-second checks go on with a turn overdue, yet no picture may be taken."""
        n,p=len(s.caps()),len(s.posts); s.due(3000); time.sleep(7); s.ok((len(s.caps()),len(s.posts))==(n,p),f"no picture and no post while overdue: {what}")
    def ok(s,c,what):
        s.say(("PASS " if c else "FAIL ")+what)
        if not c: raise AssertionError(what)
    def said(s): return [p for p in s.posts if not p["text"].startswith("Skydive: ")]
    def sky(s,n=3):
        s.dm(n,"!skydive pay the open invoices",skydive=dict(text="pay the open invoices",outcome="sent",state="replied",attempted_at=int(time.time())))
        s.ok(s.cmd("watch",n,"--sent").returncode==0,"watch started by the !skydive message"); s.wait(lambda:"looks" in s.st(),"runner",30)
    def wake(s): 
        q=s.home/"state/.wake-queue"; return q.read_text() if q.exists() else ""
    def end(s):
        s.read(IDLE); s.wait(lambda:"skydive-stopped" in s.wake(),"wake",40); s.say("WAKE "+s.wake().strip()); s.ok(True,"usual message trigger when the job ends still comes")
    def close(s):
        s.cmd("stop") if s.st() else None
        (EV/f"{s.name}-slack.json").write_text(json.dumps(s.posts,indent=1))
        for k,v in s.pics.items(): (LAB/f"{s.name}-{k}.png").write_bytes(v)
def realtime(s):
    s.dm(3,"Watch Skydive for me"); s.ok(s.cmd("watch",3).returncode==0,"watch on request"); s.wait(lambda:"looks" in s.st(),"runner",60)
    a=s.st()["start"]; s.wait(lambda:len(s.caps())==1,"first picture",330); d=int(s.caps()[0].split()[0])-a; s.ok(299<=d<=310,f"first picture {d}s after the start, untouched clock")
    s.wait(lambda:"turn" not in s.st()["looks"],"turn",200); s.ok(not s.said(),"just working: nothing posted"); s.ok(not list((s.home/"state/screen").glob("watch-*")),"picture deleted")
    s.scene("question"); s.wait(lambda:len(s.caps())==2,"second picture",330); g=int(s.caps()[1].split()[0])-int(s.caps()[0].split()[0]); s.ok(297<=g<=310,f"second picture {g}s after the first")
    s.wait(lambda:len(s.said())==2,"question",200); q=s.said(); s.ok("INV-204" in q[0]["text"] and len(q[0]["pics"])==1 and q[0]["thread"]=="1000.000003","question and picture posted in the owner's thread")
    s.end()
def asked_once(s):
    s.sky(); s.look("question"); s.wait(lambda:len(s.said())>=2,"follow-up line",10); q=s.said()
    s.ok(len(q)==2 and "INV-204" in q[0]["text"] and q[0]["pics"],"question posted with its picture"); s.ok(s.pics[q[0]["pics"][0]]==(LAB/"img/question.png").read_bytes(),"the posted picture is the screen")
    s.ok(q[1]["buttons"]==["I answered it, keep checking"],"line on how to answer, with its button")
def question_open(s):
    asked_once(s); s.quiet("question open")
    for n,r in(("panel grows",TYPED),("panel moved",MOVED),("idle blip",IDLE),("probe fails",None)):
        s.read(r) if r else (s.dir/"reading.json").write_text("oops")
        time.sleep(3); s.read(WORK); s.quiet(n)
def question_answered(s):
    asked_once(s)
    s.dm(4,"!skydive yes, pay it",thread="1000.000003",skydive=dict(text="yes, pay it",outcome="sent",state="replied",attempted_at=int(time.time()),detail=dict(joined=True)))
    t=time.time(); s.cmd("watch",4,"--sent"); l=s.st()["looks"]; s.ok("question" not in l and 298<=l["next"]-t<=301,"Slack answer closes the question; next look five minutes later")
    s.look("question2"); s.wait(lambda:len(s.said())>=4,"second question and line",10); q=s.said(); s.ok(len(q)==4 and "Savings" in q[2]["text"],"a second, different question is posted too")
    s.dm(5,"I answered it, keep checking",thread="1000.000003",source="button",button=["offer",0]); s.ok(s.cmd("more",5).returncode==0,"button press resumes looks")
    s.look("working"); s.ok(len(s.said())==4,"working again: nothing posted"); s.end()
def permission(s):
    s.sky()
    for i in range(3): s.look(); s.ok(not s.said(),"nothing posted")
    s.look(); q=s.said(); s.ok(len(q)==1 and q[0]["text"]=="Still working. Keep checking?" and q[0]["buttons"]==["Yes, keep checking"],"asked after four pictures, with a button")
    s.quiet("no answer"); s.quiet("still no answer")
    s.dm(5,"yes",thread="999.000001"); s.ok(s.cmd("more",5).returncode!=0,"a yes in another thread is refused")
    s.dm(6,"Yes, keep checking",thread="1000.000003",source="button",button=["offer",0]); s.ok(s.cmd("more",6).returncode==0,"yes accepted"); s.ok(s.cmd("more",6).returncode!=0,"the same yes does not count twice")
    for i in range(3): s.look(); s.ok(len(s.said())==1,"nothing more posted")
    s.look(); s.ok([x["text"] for x in s.said()]==["Still working. Keep checking?"]*2 and len(s.caps())==8,"asks again after four more (eight in all)")
    s.quiet("no second answer"); s.end()
def adversarial(s):
    s.sky(); s.look("decoy"); s.ok(not s.said(),"a question on a web page, with planted instructions, is not posted")
    n=s.st()["looks"]["taken"]; s.look("locked"); s.ok(s.st()["looks"]["taken"]==n and not s.said(),"locked screen: not counted, nothing posted")
    (s.dir/"claude-fails").touch()
    for i in range(3): s.look("question")
    s.ok([x["text"] for x in s.said()]==["Still working. Keep checking?"],"failed readings count, so the owner is asked after four pictures"); (s.dir/"claude-fails").unlink()
    s.quiet("no answer after failures")
    s.dm(6,"Yes, keep checking",thread="1000.000003"); s.cmd("more",6)
    s.scene("question"); c=len(s.caps()); s.due(); s.wait(lambda:len(s.caps())>c,"picture",20); s.end()
    time.sleep(45); s.ok(len(s.said())==1,"job ended during the look: its question is not posted"); s.ok(not list((s.home/"state/screen").glob("watch-*")),"picture deleted")
def began(s,after,why):
    got=[]
    def f():
        n=s.st().get("looks",{}).get("turn")
        if n and n>after: got.append(n)
        return bool(got)
    s.wait(f,why,330); return got[0]
def on_request_real_clock(s):
    s.dm(3,"Watch Skydive for me"); s.ok(s.cmd("watch",3).returncode==0,"watch on request"); s.wait(lambda:"looks" in s.st(),"runner",60)
    s.scene("question"); a=s.st()["start"]; d=began(s,0,"first look")-a; s.ok(300<=d<=306,f"first look began {d}s after the start, clock untouched")
    s.wait(lambda:len(s.said())>=2,"question",200); q=s.said(); s.ok("INV-204" in q[0]["text"] and len(q[0]["pics"])==1 and q[0]["thread"]=="1000.000003","question and picture posted in the owner's thread"); s.end()
def interval_real_clock(s):
    s.sky(); s.due(); a=began(s,0,"first look"); s.wait(lambda:"turn" not in s.st()["looks"],"turn end",200)
    d=began(s,a,"second look")-a; s.ok(300<=d<=306,f"second look began {d}s after the first, clock untouched in between")
    s.wait(lambda:"turn" not in s.st()["looks"],"turn end",200); s.ok(len(s.caps())==2 and not s.said(),"two pictures, nothing posted"); s.ok(not list((s.home/"state/screen").glob("watch-*")),"pictures deleted"); s.end()
res={}
def go(n):
    s=Lane(n)
    try: globals()[n](s); res[n]="PASS"
    except BaseException as e: res[n]="FAIL "+str(e); traceback.print_exc()
    finally: s.say("RESULT "+res[n]); s.close()
ts=[Thread(target=go,args=(n,)) for n in which.split(",")]
[t.start() for t in ts]; [t.join() for t in ts]; print(res)
sys.exit(any(v!="PASS" for v in res.values()))
