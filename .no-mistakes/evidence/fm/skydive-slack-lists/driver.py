import asyncio,json,os,subprocess,sys,time,threading
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs
from websockets.asyncio.server import serve
L=Path(__file__).parent; code=Path(sys.argv[1]); label=sys.argv[2]
home=L/("home-"+label); (home/"config").mkdir(parents=True); (home/"state/slack").mkdir(parents=True,mode=0o700); (home/"bin").mkdir()
(home/"user/Applications/Firstmate Screen.app").mkdir(parents=True); (home/"AGENTS.md").write_text("x")
subprocess.run(["git","init","-q",str(home)],check=True)
(home/"config/slack-bridge.env").write_text("SLACK_WORKSPACE_ID=T123\nSLACK_APP_ID=A123\nSLACK_OWNER_USER_ID=U123\nSLACK_DM_CHANNEL_ID=D123\n")
(home/"state/slack/generation").write_text("1\n"); (home/"config/slack-bridge.enabled").touch(); (home/"config/skydive-typing").touch()
received=home/"received.jsonl"; received.touch(); calls=[]
class H(BaseHTTPRequestHandler):
    def log_message(s,*a):pass
    def do_GET(s): s.go({})
    def do_POST(s):
        raw=s.rfile.read(int(s.headers["Content-Length"] or 0)).decode()
        try:b=json.loads(raw)
        except ValueError:b={k:v[0] for k,v in parse_qs(raw).items()}
        s.go(b)
    def go(s,b):
        m=s.path.split("/api/")[1].split("?")[0]; calls.append((m,b))
        r={"auth.test":{"team_id":"T123","bot_id":"B1","user_id":"UB"},"apps.connections.open":{"url":"wss://x.slack.com/l"},
           "conversations.history":{"messages":[]},"conversations.replies":{"messages":[]},
           "chat.postMessage":{"ts":f"{time.time():.6f}","channel":"D123"}}.get(m,{})
        o=json.dumps({"ok":True,**r}).encode(); s.send_response(200); s.send_header("Content-Length",str(len(o))); s.end_headers(); s.wfile.write(o)
srv=ThreadingHTTPServer(("127.0.0.1",0),H); threading.Thread(target=srv.serve_forever,daemon=True).start()
def t(x,**st): return {"type":"text","text":x,**({"style":st} if st else {})}
def sec(*i,kind="rich_text_section"): return {"type":kind,"elements":[t(x) if isinstance(x,str) else x for x in i]}
def lst(style,*i,**f): return {"type":"rich_text_list","style":style,"indent":0,"border":0,**f,"elements":[sec(*(x if isinstance(x,tuple) else (x,))) for x in i]}
U={"type":"user","user_id":"U777"}
SAME="exactly what you typed"
C=[ # name, Slack text, rich text, expected words (None = refused), expected phrase in the reply
("numbered steps with nested bullets","!skydive Do this for the March books:\n1. Open the report\n2. Check these:\n    • the date\n    • the total\n3. Stop before you save\n\nThen tell me what you found.",
 [sec("!skydive Do this for the March books:\n"),lst("ordered","Open the report","Check these:"),lst("bullet","the date","the total",indent=1),lst("ordered","Stop before you save",offset=2),sec("\nThen tell me what you found.")],
 "Do this for the March books:\n1. Open the report\n2. Check these:\n    ◦ the date\n    ◦ the total\n3. Stop before you save\n\nThen tell me what you found.",None),
("bold and italics, in and out of a list","!skydive Do *not* save, _only_ look:\n• *Open* A\n• Close _B_ and *_C_*",
 [sec("!skydive Do ",t("not",bold=True)," save, ",t("only",italic=True)," look:\n"),lst("bullet",(t("Open",bold=True)," A"),("Close ",t("B",italic=True)," and ",t("C",bold=True,italic=True)))],
 "Do not save, only look:\n• Open A\n• Close B and C",None),
("typed asterisks and underscores stay","!skydive 2*3*4 and my_file_name",[sec("!skydive 2*3*4 and my_file_name")],"2*3*4 and my_file_name",None),
("mention of a person in a list","!skydive Do:\n1. ask <@U777>",[sec("!skydive Do:\n"),lst("ordered",("ask ",U))],None,"mentions a person or channel"),
("code style","!skydive run `ls`",[sec("!skydive run ",t("ls",code=True))],None,"code style"),
("code block","!skydive\n```ls```",[sec("!skydive\n"),sec("ls",kind="rich_text_preformatted")],None,"code block"),
("quote","!skydive\n&gt; hi",[sec("!skydive\n"),sec("hi",kind="rich_text_quote")],None,"has a quote"),
("crossed-out text","!skydive ~no~ yes",[sec("!skydive ",t("no",strike=True)," yes")],None,"crossed-out"),
("emoji in a list","!skydive\n• go :tada:",[sec("!skydive\n"),lst("bullet",("go ",{"type":"emoji","name":"tada"}))],None,"has an emoji"),
("command inside the list","!skydive a\nb",[lst("bullet","!skydive a","b")],None,"inside a list"),
("ADVERSARIAL: the two copies name different words","!skydive Do:\n1. pay 100",[sec("!skydive Do:\n"),lst("ordered","pay 900")],None,SAME),
("ADVERSARIAL: one copy has an extra item","!skydive Do:\n1. a\n2. b",[sec("!skydive Do:\n"),lst("ordered","a")],None,SAME),
("ADVERSARIAL: a typed-looking mark only in the text copy","!skydive *now*",[sec("!skydive now")],None,SAME),
("ADVERSARIAL: an item's own text starts with a number","!skydive x\n• 2. a",[sec("!skydive x\n"),lst("bullet","2. a")],"x\n• 2. a",None),
]
async def main():
    sock=[]
    async def conn(ws):
        await ws.send(json.dumps({"type":"hello","connection_info":{"app_id":"A123"}})); sock.append(ws)
        async for _ in ws: pass
    async with serve(conn,"127.0.0.1",0) as s:
        env={k:v for k,v in os.environ.items() if not k.startswith("FM_") and k not in("NO_MISTAKES_GATE",)}
        env.update(HOME=str(home/"user"),FM_HOME=str(home),FM_PROCEVENT_IN_RUNNER="1",PATH=f"{L}/shim:"+env["PATH"],STANDIN=str(L/"standin"),RECEIVED=str(received),
          FM_SLACK_TEST_API=f"http://127.0.0.1:{srv.server_port}",WS=f"ws://127.0.0.1:{s.sockets[0].getsockname()[1]}")
        err=open(home/"listener.log","w")
        p=subprocess.Popen([sys.executable,str(L/"lst.py"),str(code/"bin")],env=env,stdout=err,stderr=err)
        bad=0
        try:
            for _ in range(150):
                if sock or p.poll() is not None:break
                await asyncio.sleep(.1)
            assert sock,(home/"listener.log").read_text()
            for i,(name,text,els,exact,phrase) in enumerate(C,1):
                n0=len(calls); r0=len(received.read_text().splitlines()); ts=f"{time.time():.6f}"
                ev={"type":"message","user":"U123","channel":"D123","channel_type":"im","team":"T123","ts":ts,"text":text,"blocks":[{"type":"rich_text","block_id":"b","elements":els}]}
                await sock[-1].send(json.dumps({"envelope_id":f"e{i}","type":"events_api","payload":{"type":"event_callback","team_id":"T123","api_app_id":"A123","event_id":f"Ev{i}","event":ev}}))
                said=None
                for _ in range(200):
                    said=next((b.get("text") or json.dumps(b) for m,b in calls[n0:] if m=="chat.postMessage"),None)
                    if said:break
                    await asyncio.sleep(.1)
                got=[json.loads(x) for x in received.read_text().splitlines()[r0:]]
                subs=[x for g in got for x in g["submitted"]]
                line="\n\nWhen you're done, click Done in the Firstmate window. If you have a question for me, click Question there instead."
                if exact is None: ok=not got and bool(said) and phrase in said
                else: ok=subs==[exact+line] and bool(said) and "Sent to Skydive" in said
                bad+=not ok
                print(f"--- {i}. {name}: {'as intended' if ok else 'NOT as intended'}\nSlack text sent in:\n{text}\nSkydive's box submitted: "+("nothing" if not subs else "\n"+"\n".join(x.replace(line,"\n[+ fixed button line]") for x in subs))+f"\nReply in Slack: {said}\n",flush=True)
        finally:
            p.terminate(); p.wait(10)
        print(f"{len(C)-bad} of {len(C)} as intended"); return bad
sys.exit(1 if asyncio.run(main()) else 0)
