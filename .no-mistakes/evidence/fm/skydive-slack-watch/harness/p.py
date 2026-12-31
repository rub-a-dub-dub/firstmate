log("== C. what the primary is told, and its reply path after a real stop")
r=sp.run([str(R/"bin/fm-supervision-instructions.sh")],env=dict(env,CLAUDECODE="1"),capture_output=True,text=True,stdin=sp.DEVNULL); L=[l for l in r.stdout.splitlines() if "skydive" in l.lower()]
log("fm-supervision-instructions.sh exit",r.returncode,L or (r.stdout+r.stderr)[-400:]); check("primary is given the skydive wake rule",len(L)==1)
launch("work"); cmd("watch","1"); slack(); W=Watcher(); time.sleep(4); mode("idle")
check("watcher wakes",wait(lambda:W.p.poll() is not None,40)); log("watch.out:",W.out())
r=sp.run([str(R/"bin/fm-slack.sh"),"post","reply","1"],input="Skydive looks stopped.\n",env=env,capture_output=True,text=True); log("$ fm-slack.sh post reply 1 -> exit",r.returncode,(r.stdout+r.stderr).strip())
time.sleep(1); n=slack(); check("ping is a new message in the originating thread",any(e["m"]=="chat.postMessage" and e["p"].get("thread_ts")=="1000.000010" and "looks stopped" in e["p"]["text"] and "checked" not in e["p"]["text"] for e in n))
