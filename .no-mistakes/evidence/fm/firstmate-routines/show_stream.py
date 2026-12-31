import json,sys
for l in open(sys.argv[1]):
    d=json.loads(l)
    if d.get("type") in("assistant","user"):
        c=d["message"]["content"]
        for b in ([{"type":"text","text":c}] if isinstance(c,str) else c):
            if b["type"]!="thinking": print("["+d["type"]+" "+b["type"]+"]",str(b.get("text") or b.get("input") or b.get("content"))[:1200])
    elif d.get("type")=="result": print("[turn ended]")
