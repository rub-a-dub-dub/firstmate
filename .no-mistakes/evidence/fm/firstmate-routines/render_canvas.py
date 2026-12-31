"""Render the canvas Markdown and the DMs the loopback Slack received, for viewing only."""
import html,re,sys
from pathlib import Path
ev=Path(sys.argv[1]); out=[]; rows=[]
def inline(s):
    s=re.sub(r"\\([\\`*_\[\]<>@!~&#:])",r"\1",html.escape(s,quote=False)); s=re.sub(r"\*\*(.+?)\*\*",r"<b>\1</b>",s); return re.sub(r"`(.+?)`",r"<code>\1</code>",s)
def flush():
    if rows:
        out.append("<table>"+"".join("<tr>"+"".join(f"<{'th' if i==0 else 'td'}>{inline(c.strip())}</{'th' if i==0 else 'td'}>" for c in r.strip('|').split('|'))+"</tr>" for i,r in enumerate(rows) if not set(r)<=set("|- "))+"</table>"); rows.clear()
for l in (ev/"canvas-body.md").read_text().splitlines():
    if l.startswith("|"): rows.append(l); continue
    flush()
    if l.startswith("## "): out.append(f"<h2>{inline(l[3:])}</h2>")
    elif l.startswith("- "): out.append(f"<li>{inline(l[2:])}</li>")
    elif l: out.append(f"<p>{inline(l)}</p>")
flush()
(ev/"canvas.html").write_text("<meta charset=utf-8><style>body{font:15px -apple-system;max-width:1050px;margin:24px auto}table{border-collapse:collapse}td,th{border:1px solid #ccc;padding:7px;text-align:left;vertical-align:top}h2{font-size:19px;margin:20px 0 6px}p{margin:4px 0}</style><h1>Firstmate</h1>"+"".join(out))
