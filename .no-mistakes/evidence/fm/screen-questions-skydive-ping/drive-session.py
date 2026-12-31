"""A real Claude primary in a marked lab home gets three owner DMs as real slack-message wakes."""
import uuid, sys, os, subprocess, time, json, shlex
from pathlib import Path
EV,LAB,ROOT=map(Path,sys.argv[1:4]); W=LAB/"tmp-work"
orig=dict(os.environ)
src=(EV/"drive.py").read_text().split("async def questions")[0]
src=src.replace('home, user, fakes = D/"home"','home, user, fakes = LAB').replace("p.mkdir(parents=True)","p.mkdir(parents=True,exist_ok=True)")
sys.argv=["x","session",str(W),str(EV),str(ROOT)]; exec(src)
(home/"config/skydive-typing").unlink()
envfile=W/"env.sh"; envfile.write_text(f'export PATH={fakes}:"$PATH" HOME={user}\n')
env={k:v for k,v in orig.items() if not k.startswith("FM_") and k not in("NO_MISTAKES_GATE","TMUX","CLAUDECODE") and not k.startswith("CLAUDE_CODE")}
env.update(FM_HOME=str(LAB),BASH_ENV=str(envfile),FM_SLACK_TEST_API=os.environ["FM_SLACK_TEST_API"])
sid=str(uuid.uuid4())
def turn(n):
    p=subprocess.run([f"{real}/.local/bin/claude","-p",f"check: slack-message {n}",*(["--session-id",sid] if n==1 else ["--resume",sid]),
        "--allowedTools","Bash","Read","--output-format","stream-json","--verbose"],cwd=ROOT,env=env,stdin=subprocess.DEVNULL,capture_output=True,text=True,timeout=110)
    for line in p.stdout.splitlines():
        try: m=json.loads(line)
        except ValueError: continue
        for c in (m.get("message",{}).get("content") or []) if m.get("type")=="assistant" else []:
            if c.get("type")=="tool_use" and "fm-" in str(c["input"].get("command")): say("  SESSION RAN:",c["input"]["command"])
    say("  session turn exit",p.returncode,p.stderr[-500:])
try:
    asks=[("do you see a 4 on my screen, and where?","a"),("and what's the heading on those notes?","c"),("look again. do you see a 4 now?","c")]
    for n,(text,s) in enumerate(asks,1):
        screen(s); saved(n,text); f=home/f"state/slack/inbox/{n}.json"; r=json.loads(f.read_text()); r["state"]="saved"; f.write_text(json.dumps(r))
        w=subprocess.run([ROOT/"bin/fm-procevent-slack.sh","wake",str(n)],capture_output=True,text=True); say("  wake exit",w.returncode,w.stderr)
        k,o=len([x for x in thread if x[2]]),len(opens())
        turn(n)
        got=len([x for x in thread if x[2]])>k; check(got,f"the session answered DM {n} with a picture")
        if not got: break
        a=last()[1].lower(); took=len(opens())-o; say("  new pictures taken:",took)
        check(*{1:(a.startswith("yes") and took==1,"question answered first, from one new picture"),
                2:("garden" in a and took==0,"unprompted, the session used the last picture for the follow-up"),
                3:(a.startswith("no") and took==1,"'look again' took a new picture")}[n])
finally:
    say("RESULT","FAIL: "+"; ".join(bad) if bad else "all checks passed")
sys.exit(bool(bad))
