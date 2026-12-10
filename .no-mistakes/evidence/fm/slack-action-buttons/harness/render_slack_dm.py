"""Render the captured Slack payloads as the owner's DM would appear.

Input is the Block Kit the bridge actually sent to Slack in the walkthrough
(01/03/04 payloads); the HTML is a Slack-styled approximation of the client,
built only from those payloads.

Usage: python3 render_slack_dm.py <evidence-dir>
"""
import html
import json
from pathlib import Path
import sys

out = Path(sys.argv[1])
offer = json.loads((out / "01-offer-chat.postMessage.json").read_text())
spent = json.loads((out / "03-spent-chat.update.json").read_text())
note = json.loads((out / "04-already-used-chat.postEphemeral.json").read_text())
confirm = offer["blocks"][-1]["elements"][-1]["confirm"]


def text_html(value):
    return html.escape(value).replace("\n", "<br>")


def blocks_html(blocks, *, dim=False):
    pieces = []
    for block in blocks:
        if block["type"] == "section":
            pieces.append(f'<div class="body">{text_html(block["text"]["text"])}</div>')
        elif block["type"] == "actions":
            buttons = []
            for element in block["elements"]:
                mark = ' <span class="lock">confirm</span>' if "confirm" in element else ""
                buttons.append(f'<button class="btn{" dim" if dim else ""}">'
                               f'{text_html(element["text"]["text"])}{mark}</button>')
            pieces.append('<div class="actions">' + "".join(buttons) + "</div>")
        elif block["type"] == "context":
            line = " ".join(element["text"] for element in block["elements"])
            pieces.append(f'<div class="context">{text_html(line)}</div>')
    return "".join(pieces)


def message(author, badge, when, inner, *, cls=""):
    return f"""
    <div class="msg {cls}">
      <div class="avatar {'bot' if badge else 'owner'}">{'FM' if badge else 'P'}</div>
      <div class="content">
        <div class="meta"><span class="author">{author}</span>
          {'<span class="badge">APP</span>' if badge else ''}<span class="time">{when}</span></div>
        {inner}
      </div>
    </div>"""


panels = [
    ("1. Firstmate proposes a reply and attaches it as a button",
     message("Pradip", False, "9:41", '<div class="body">should I merge 66?</div>')
     + message("Firstmate", True, "9:41", blocks_html(offer["blocks"]))),
    ("2. A money-moving suggestion asks once before it sends",
     message("Firstmate", True, "9:41", blocks_html(offer["blocks"], dim=True))
     + f"""
     <div class="scrim">
       <div class="dialog">
         <div class="dialog-title">{text_html(confirm["title"]["text"])}</div>
         <div class="dialog-body">{text_html(confirm["text"]["text"])}</div>
         <div class="dialog-actions">
           <button class="btn ghost">{text_html(confirm["deny"]["text"])}</button>
           <button class="btn primary">{text_html(confirm["confirm"]["text"])}</button>
         </div>
       </div>
     </div>"""),
    ("3. After the click: the button is retired and the turn ran",
     message("Firstmate", True, "9:41", blocks_html(spent["blocks"]))
     + message("Firstmate", True, "9:42", '<div class="body">Merging 66 now.</div>')
     + f"""
     <div class="ephemeral">
       <div class="only-you">Only visible to you</div>
       <div class="body">{text_html(note["text"])}</div>
       <div class="hint">shown when a spent offer is clicked again</div>
     </div>"""),
]

collected = json.loads((out / "02-collected-turn.json").read_text())
panels.append((
    "4. What the session collected for that click - a turn, identical to typed text",
    '<pre class="term">$ bin/fm-slack.sh read 2\n'
    + html.escape(json.dumps({key: collected[key] for key in
                              ("n", "text", "source", "thread_ts", "channel", "user")
                              if key in collected}, indent=2))
    + '</pre>'))

sections = "".join(f'<section><h2>{html.escape(title)}</h2><div class="dm">{body}</div></section>'
                   for title, body in panels)

(out / "slack-dm-render.html").write_text(f"""<!doctype html>
<meta charset="utf-8">
<title>Firstmate suggested replies in the owner DM</title>
<style>
  body {{ margin: 0; padding: 28px; background: #f6f6f6;
         font: 15px/1.46 "Lato", "Helvetica Neue", Arial, sans-serif; color: #1d1c1d; }}
  h1 {{ font-size: 19px; margin: 0 0 4px; }}
  p.sub {{ margin: 0 0 22px; color: #616061; font-size: 13px; }}
  section {{ margin-bottom: 22px; }}
  h2 {{ font-size: 13px; text-transform: uppercase; letter-spacing: .04em;
        color: #616061; margin: 0 0 8px; }}
  .dm {{ position: relative; background: #fff; border: 1px solid #e2e2e2;
         border-radius: 10px; padding: 14px 16px; width: 720px; }}
  .msg {{ display: flex; gap: 10px; padding: 7px 0; }}
  .avatar {{ width: 36px; height: 36px; border-radius: 6px; flex: 0 0 36px;
             color: #fff; font-size: 12px; font-weight: 700; display: flex;
             align-items: center; justify-content: center; }}
  .avatar.bot {{ background: #2f6f5e; }}
  .avatar.owner {{ background: #4a154b; }}
  .meta {{ margin-bottom: 2px; }}
  .author {{ font-weight: 700; }}
  .badge {{ background: #e8e8e8; color: #616061; font-size: 10px; font-weight: 700;
            border-radius: 2px; padding: 1px 4px; margin: 0 6px; vertical-align: 2px; }}
  .time {{ color: #616061; font-size: 12px; margin-left: 6px; }}
  .body {{ white-space: normal; }}
  .actions {{ display: flex; flex-wrap: wrap; gap: 8px; margin-top: 10px; }}
  .btn {{ font: 500 14px/1 inherit; background: #fff; color: #1d1c1d;
          border: 1px solid rgba(29,28,29,.3); border-radius: 4px; padding: 9px 12px;
          box-shadow: 0 1px 0 rgba(0,0,0,.06); cursor: default; }}
  .btn.dim {{ opacity: .45; }}
  .btn.primary {{ background: #007a5a; border-color: #007a5a; color: #fff; }}
  .btn.ghost {{ color: #1d1c1d; }}
  .lock {{ color: #616061; font-size: 11px; margin-left: 6px; }}
  .context {{ margin-top: 10px; color: #616061; font-size: 13px; }}
  .hint {{ color: #9b9b9b; font-size: 12px; margin-top: 3px; font-style: italic; }}
  .scrim {{ position: absolute; inset: 0; background: rgba(29,28,29,.35);
            border-radius: 10px; display: flex; align-items: center; justify-content: center; }}
  .dialog {{ background: #fff; border-radius: 8px; width: 380px; padding: 18px 20px 14px;
             box-shadow: 0 12px 30px rgba(0,0,0,.25); }}
  .dialog-title {{ font-size: 20px; font-weight: 700; margin-bottom: 10px; }}
  .dialog-body {{ margin-bottom: 16px; }}
  .dialog-actions {{ display: flex; justify-content: flex-end; gap: 8px; }}
  .ephemeral {{ border-left: 3px solid #e8912d; background: #fffaf3; padding: 8px 12px;
                margin: 10px 0 2px 46px; border-radius: 0 6px 6px 0; }}
  .term {{ background: #1d1c1d; color: #e8e8e8; border-radius: 8px; padding: 14px 16px;
           font: 13px/1.5 "SF Mono", Menlo, monospace; white-space: pre-wrap; margin: 0; }}
  .only-you {{ color: #e8912d; font-size: 11px; font-weight: 700; text-transform: uppercase; }}
</style>
<h1>Firstmate suggested replies, rendered from the Slack payloads the bridge sent</h1>
<p class="sub">Block Kit captured in the end-to-end walkthrough (chat.postMessage, chat.update,
chat.postEphemeral). Slack-styled approximation of the owner's DM; no Slack credentials involved.</p>
{sections}
""")
print(out / "slack-dm-render.html")
