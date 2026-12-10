#!/usr/bin/env python3
"""Render the captured Slack Block Kit payloads as the DM the owner sees.

Every label, message body, button, confirm dialog and private note below is
read out of the payloads captured from the real helpers - nothing is typed in
here by hand.
"""
import html
import json
import sys
from pathlib import Path

out = Path(sys.argv[1])
offer = json.loads((out / "offer-blocks-confirm.json").read_text())
life = json.loads((out / "click-lifecycle.json").read_text())
calls = json.loads((out / "slack-api-calls.json").read_text())

E = html.escape


def body(blocks):
    section = next(b for b in blocks if b["type"] == "section")
    return E(section["text"]["text"]).replace("\n", "<br>")


def buttons(blocks, dialog_for=None):
    actions = next((b for b in blocks if b["type"] == "actions"), None)
    if not actions:
        return ""
    items = []
    for element in actions["elements"]:
        label = E(element["text"]["text"])
        mark = ' <span class="lock">confirm</span>' if "confirm" in element else ""
        items.append(f'<button class="btn">{label}{mark}</button>')
    return '<div class="actions">' + "".join(items) + "</div>"


def context(blocks):
    ctx = next((b for b in blocks if b["type"] == "context"), None)
    if not ctx:
        return ""
    return '<div class="ctx">' + E(ctx["elements"][0]["text"]) + "</div>"


def dialog(element):
    c = element["confirm"]
    return f"""<div class="modal">
  <div class="modal-title">{E(c['title']['text'])}</div>
  <div class="modal-body">{E(c['text']['text'])}</div>
  <div class="modal-foot">
    <button class="deny">{E(c['deny']['text'])}</button>
    <button class="go">{E(c['confirm']['text'])}</button>
  </div>
</div>"""


money = next(e for e in offer["blocks"][-1]["elements"] if "confirm" in e)
retired = life["4-offer-retired"]
posted = life["1-offer-posted"]
note = life["5-second-button-note"]
reactions = [c["payload"]["name"] for c in calls
             if c["endpoint"] == "/api/reactions.add"
             and c["payload"].get("timestamp") == retired["ts"]]
EMOJI = {"eyes": "👀", "white_check_mark": "✅", "warning": "⚠️"}
pills = "".join(f'<span class="pill">{EMOJI.get(name, name)} 1</span>'
                for name in dict.fromkeys(reactions))

collected = json.dumps(life["3-session-collected"], indent=2)

page = f"""<!doctype html>
<meta charset="utf-8">
<style>
  body {{ margin: 0; background: #f8f8f8; font: 15px/1.46 -apple-system, "Segoe UI", Roboto, sans-serif;
         color: #1d1c1d; }}
  .wrap {{ display: grid; grid-template-columns: repeat(2, 470px); gap: 22px; padding: 26px; width: max-content; }}
  .card {{ background: #fff; border: 1px solid #e3e3e3; border-radius: 10px; overflow: hidden; }}
  .cap {{ background: #1d1c1d; color: #fff; font-size: 12.5px; font-weight: 600; letter-spacing: .3px;
          padding: 9px 14px; }}
  .dm {{ padding: 16px 18px 18px; position: relative; }}
  .dm.has-modal {{ min-height: 300px; }}
  .row {{ display: flex; gap: 10px; }}
  .av {{ width: 36px; height: 36px; border-radius: 5px; background: #4a154b; color: #fff; flex: none;
         display: grid; place-items: center; font-weight: 700; font-size: 13px; }}
  .who {{ font-weight: 700; }}
  .who span {{ font-weight: 400; color: #616061; font-size: 12px; margin-left: 6px; }}
  .bot {{ background: #ddd; color: #3f3f3f; border-radius: 3px; font-size: 10px; font-weight: 700;
          padding: 1px 4px; margin-left: 5px; vertical-align: 1px; }}
  .actions {{ display: flex; flex-wrap: wrap; gap: 8px; margin-top: 11px; }}
  .btn {{ font: inherit; font-size: 14px; font-weight: 700; background: #fff; color: #1d1c1d;
          border: 1px solid #bbb; border-radius: 4px; padding: 7px 13px; cursor: pointer; }}
  .lock {{ font-weight: 400; font-size: 11px; color: #8a6d00; background: #fff5d6; border-radius: 3px;
           padding: 1px 4px; margin-left: 6px; }}
  .ctx {{ margin-top: 11px; color: #616061; font-size: 13px; }}
  .pill {{ display: inline-block; border: 1px solid #d6e9f8; background: #e8f5fc; border-radius: 11px;
           font-size: 12px; padding: 1px 8px; margin: 10px 5px 0 0; }}
  .modal {{ position: absolute; inset: 104px 44px auto 44px; background: #fff; border-radius: 8px;
            box-shadow: 0 10px 34px rgba(0,0,0,.34); border: 1px solid #ddd; }}
  .modal-title {{ font-size: 19px; font-weight: 700; padding: 15px 18px 6px; }}
  .modal-body {{ padding: 0 18px 15px; color: #1d1c1d; }}
  .modal-foot {{ display: flex; justify-content: flex-end; gap: 9px; padding: 11px 16px;
                 border-top: 1px solid #eee; background: #fafafa; }}
  .go {{ font: inherit; font-weight: 700; background: #007a5a; color: #fff; border: 0; border-radius: 4px;
         padding: 8px 15px; }}
  .deny {{ font: inherit; font-weight: 700; background: #fff; border: 1px solid #bbb; border-radius: 4px;
           padding: 8px 15px; }}
  .eph {{ border-left: 3px solid #e8912d; background: #fffaf2; padding: 9px 12px; margin-top: 12px;
          font-size: 14px; }}
  .foot {{ margin-top: 12px; color: #868686; font-size: 11.5px; line-height: 1.5; }}
  .eph b {{ color: #8a6d00; font-size: 11px; display: block; text-transform: uppercase; letter-spacing: .4px; }}
  pre {{ margin: 0; padding: 14px 16px; background: #1d1c1d; color: #d9d9d9; font-size: 11.5px;
         line-height: 1.5; overflow: hidden; }}
  .k {{ color: #87d7ff; }}
</style>
<div class="wrap">

  <div class="card">
    <div class="cap">1 &nbsp;Firstmate suggests replies &mdash; chat.postMessage from fm-slack-post.py</div>
    <div class="dm"><div class="row"><div class="av">FM</div><div>
      <div class="who">Firstmate<span class="bot">APP</span><span>11:04</span></div>
      <div>{body(offer['blocks'])}</div>
      {buttons(offer['blocks'])}
    </div></div></div>
  </div>

  <div class="card">
    <div class="cap">2 &nbsp;Money wording asks first &mdash; the button's own confirm object</div>
    <div class="dm has-modal"><div class="row"><div class="av">FM</div><div>
      <div class="who">Firstmate<span class="bot">APP</span><span>11:04</span></div>
      <div>{body(offer['blocks'])}</div>
      {buttons(offer['blocks'])}
    </div></div>{dialog(money)}</div>
  </div>

  <div class="card">
    <div class="cap">3 &nbsp;After one click &mdash; chat.update retires every button</div>
    <div class="dm"><div class="row"><div class="av">FM</div><div>
      <div class="who">Firstmate<span class="bot">APP</span><span>11:06</span></div>
      <div>{body(posted['blocks'])}</div>
      {context(retired['blocks'])}
      <div>{pills}</div>
      <div class="foot">reactions on this message, in order: the ⚠️ is the earlier click refused while no session was running; 👀 then ✅ are this turn's.</div>
    </div></div></div>
  </div>

  <div class="card">
    <div class="cap">4 &nbsp;Clicking the other button &mdash; chat.postEphemeral, visible only to the owner</div>
    <div class="dm"><div class="row"><div class="av">FM</div><div>
      <div class="who">Firstmate<span class="bot">APP</span><span>11:06</span></div>
      <div>{body(posted['blocks'])}</div>
      {context(retired['blocks'])}
      <div class="eph"><b>Only visible to you</b>{E(note['note_text'])}</div>
    </div></div></div>
  </div>

  <div class="card" style="grid-column: 1 / -1">
    <div class="cap">5 &nbsp;What the Firstmate session collects for the click &mdash; fm-slack.sh read {life['3-session-collected']['n']}</div>
    <pre>{E(collected)}</pre>
  </div>

</div>
"""
(out / "slack-suggested-replies.html").write_text(page, encoding="utf-8")
print("wrote", out / "slack-suggested-replies.html")
