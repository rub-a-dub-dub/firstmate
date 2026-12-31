import json,os,signal,subprocess as sp,sys,time
from pathlib import Path
D=Path(sys.argv[1]); R=Path(sys.argv[2]); H=D/"home"; S=H/"state/slack"; J=S/"skydive.json"; Q=H/"state/.wake-queue"
PORT=int(sys.argv[4]) if len(sys.argv)>4 else 48731
env={k:v for k,v in os.environ.items() if not k.startswith("FM_")}
env.update(FM_HOME=str(H),FM_SLACK_TEST_API=f"http://127.0.0.1:{PORT}",PATH=f"{D}/shim:"+env["PATH"])
t0=time.time()
def log(*a): print(f"[{time.time()-t0:6.1f}s]",*a,flush=True)
def cmd(*a,ok=True):
    r=sp.run([str(R/"bin/fm-skydive.sh"),*a],env=env,capture_output=True,text=True,stdin=sp.DEVNULL)
    log(f"$ fm-skydive.sh {' '.join(a)} -> exit {r.returncode}",(r.stdout+r.stderr).strip()); return r
seen=0
def slack():
    global seen
    L=(D/"slack.log").read_text().splitlines() if (D/"slack.log").exists() else []
    new=[json.loads(x) for x in L[seen:]]; seen=len(L)
    for e in new: log("   Slack",e["m"],"thread="+e["p"]["thread_ts"] if "thread_ts" in e["p"] else "ts="+str(e["p"].get("ts")),repr(e["p"].get("text")),"" if e["r"]["ok"] else "REFUSED "+e["r"]["error"])
    return new
def mode(m): (D/"mode").write_text(m); log("-- Skydive stand-in:",m)
app=None
def launch(m="idle"):
    global app
    mode(m); app=sp.Popen([str(D/"Standin.app/Contents/MacOS/Standin"),str(D/"mode")],stdout=sp.DEVNULL,stderr=sp.DEVNULL); time.sleep(1.5)
def runners(): return [int(x) for x in sp.run(["lsof","-t",str(S/"skydive.runner")],capture_output=True,text=True).stdout.split()]
def wakes(): return [l for l in (Q.read_text().splitlines() if Q.exists() else []) if "skydive" in l]
def wait(f,t):
    e=time.time()+t
    while time.time()<e:
        if f(): return True
        time.sleep(.2)
    return False
def state(): 
    try: return json.loads(J.read_text())["state"]
    except Exception: return None
def edit(fn):
    import fcntl
    with open(S/"skydive.lock","a") as l:
        fcntl.flock(l,2); w=json.loads(J.read_text()); fn(w); J.write_text(json.dumps(w))
bad=[]
def check(name,v):
    log("PASS" if v else "FAIL",name)
    if not v: bad.append(name)
def clearq():
    if Q.exists(): Q.write_text("")
class Watcher:
    def __init__(s):
        s.o=open(D/"watch.out","w+"); s.p=sp.Popen([str(R/"bin/fm-watch.sh")],env=env,stdout=s.o,stderr=sp.STDOUT,stdin=sp.DEVNULL,start_new_session=True)
        log("-- fm-watch.sh started (default 15 s poll)")
    def out(s): return (D/"watch.out").read_text().strip()
    def stop(s):
        if s.p.poll() is None: os.killpg(s.p.pid,15)
        try: s.p.wait(10)
        except Exception: os.killpg(s.p.pid,9); s.p.wait()
srv=sp.Popen([sys.executable,str(D/"src/slack.py"),str(D),str(PORT)]); time.sleep(.7)
W=None
try:
    exec((D/"src"/sys.argv[3]).read_text())
except Exception as e:
    import traceback; traceback.print_exc(); bad.append(repr(e))
finally:
    if W: W.stop()
    if J.exists(): (D/"deny").unlink(missing_ok=True); cmd("stop")
    wait(lambda: not runners(),8)
    for p in runners(): os.kill(p,9)
    if app and app.poll() is None: app.kill(); app.wait()
    srv.kill(); srv.wait()
    log("RESULT","FAILED: "+str(bad) if bad else "all checks passed")
