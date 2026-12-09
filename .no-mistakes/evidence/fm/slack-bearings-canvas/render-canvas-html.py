"""Render the published canvas markdown as the owner's Slack canvas tab."""
import html, re, sys
from pathlib import Path

md = Path(sys.argv[1]).read_text()
LINK = re.compile(r"\[([^\]]+)\]\(([^)]+)\)")

def inline(text):
    out, last = [], 0
    for m in LINK.finditer(text):
        out.append(html.escape(text[last:m.start()]).replace("\\", ""))
        out.append(f'<a href="{html.escape(m[2])}">{html.escape(m[1])}</a>')
        last = m.end()
    out.append(html.escape(text[last:]).replace("\\", ""))
    return "".join(out)

body = []
items = []
def flush():
    if items:
        body.append("<ul>" + "".join(f"<li>{inline(i)}</li>" for i in items) + "</ul>")
        items.clear()

for line in md.splitlines():
    if line.startswith("## "):
        flush(); body.append(f"<h2>{html.escape(line[3:])}</h2>")
    elif line.startswith("- "):
        items.append(line[2:])
    elif line.strip():
        flush(); body.append(f"<p class=note>{inline(line.strip())}</p>")
flush()

Path(sys.argv[2]).write_text(f"""<!doctype html><meta charset=utf-8><title>Bearings</title>
<style>
 body {{ margin:0; background:#f8f8f8; font:15px/1.5 -apple-system,"Segoe UI",Helvetica,Arial,sans-serif; color:#1d1c1d; }}
 .frame {{ max-width:860px; margin:0 auto; background:#fff; min-height:100vh; border-left:1px solid #e8e8e8; border-right:1px solid #e8e8e8; }}
 .topbar {{ display:flex; align-items:center; gap:10px; padding:12px 24px; border-bottom:1px solid #e8e8e8; }}
 .avatar {{ width:26px; height:26px; border-radius:5px; background:#4a154b; color:#fff; font-weight:700; font-size:12px;
            display:flex; align-items:center; justify-content:center; }}
 .who {{ font-weight:700; font-size:15px; }}
 .tabs {{ display:flex; gap:22px; padding:0 24px; border-bottom:1px solid #e8e8e8; font-size:13px; color:#616061; }}
 .tabs span {{ padding:10px 0; }}
 .tabs .on {{ color:#1d1c1d; font-weight:700; box-shadow:inset 0 -2px 0 #1264a3; }}
 .canvas {{ padding:28px 48px 56px; }}
 h1 {{ font-size:26px; margin:0 0 22px; }}
 h2 {{ font-size:16px; margin:26px 0 8px; padding-bottom:4px; border-bottom:1px solid #eee; }}
 ul {{ margin:0; padding-left:22px; }}
 li {{ margin:5px 0; }}
 a {{ color:#1264a3; text-decoration:none; word-break:break-all; }}
 .note {{ color:#616061; font-size:13px; margin:8px 0 0; }}
</style>
<div class=frame>
 <div class=topbar><div class=avatar>FM</div><div class=who>Firstmate</div>
   <div style="color:#616061;font-size:13px">&nbsp;·&nbsp;direct message</div></div>
 <div class=tabs><span>Messages</span><span class=on>Bearings</span><span>Pins</span><span>Files</span></div>
 <div class=canvas><h1>Bearings</h1>{''.join(body)}</div>
</div>
""")
