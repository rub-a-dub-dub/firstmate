#!/usr/bin/env python3
"""Render the captured chat.postMessage payloads as the owner's DM would show them.

Every bubble marked "captured" is built from a payload the product actually sent
to the loopback Slack API during the demo runs; the two greyed context bubbles
are the scene the thread root stands for and are labelled as such.

Usage: render_owner_dm.py <base.json> <branch.json> <rules.json> <out.html>
"""
from html import escape
import json
from pathlib import Path
import re
import sys

STYLE = """
:root { color-scheme: light; }
body { margin: 0; padding: 28px; background: #f8f8fa;
       font: 15px/1.46 -apple-system, "Segoe UI", Helvetica, Arial, sans-serif; color: #1d1c1d; }
h1 { font-size: 21px; margin: 0 0 4px; }
.sub { color: #616061; font-size: 13px; margin: 0 0 22px; }
.cols { display: flex; gap: 22px; align-items: flex-start; }
.col { flex: 1 1 0; min-width: 0; }
.col > h2 { font-size: 14px; margin: 0 0 8px; text-transform: uppercase; letter-spacing: .04em; }
.bad > h2 { color: #a81b1b; }
.good > h2 { color: #136c3a; }
.dm { background: #fff; border: 1px solid #e3e3e5; border-radius: 10px; overflow: hidden; }
.dmhead { padding: 10px 14px; border-bottom: 1px solid #ededee; font-weight: 700; font-size: 14px; }
.dmhead span { font-weight: 400; color: #616061; }
.msg { display: flex; gap: 9px; padding: 9px 14px; }
.msg + .msg { border-top: 1px solid #f4f4f5; }
.av { width: 34px; height: 34px; border-radius: 5px; flex: 0 0 34px;
      display: flex; align-items: center; justify-content: center;
      font-size: 11px; font-weight: 700; color: #fff; background: #4a154b; }
.av.owner { background: #2d7d9a; }
.who { font-weight: 700; font-size: 14px; }
.who .app { background: #e8e8e8; color: #616061; font-size: 9px; font-weight: 700;
            border-radius: 3px; padding: 1px 4px; margin-left: 5px; vertical-align: 1px; }
.who time { font-weight: 400; color: #616061; font-size: 12px; margin-left: 6px; }
.body { white-space: pre-wrap; margin-top: 1px; }
.thread { border-left: 3px solid #cfd3d8; margin: 0 14px 10px 57px; padding-left: 11px; }
.threadlabel { color: #1264a3; font-size: 12.5px; font-weight: 700; margin: 2px 0 6px 57px; }
.thread .msg { padding: 7px 0; border: 0; }
.tag { font-size: 10.5px; font-weight: 700; letter-spacing: .03em; border-radius: 3px;
       padding: 1px 6px; margin-left: 7px; vertical-align: 1px; }
.tag.captured { background: #e4f2e7; color: #136c3a; }
.tag.dup { background: #fde7e7; color: #a81b1b; }
.tag.ctx { background: #eee; color: #616061; }
.verdict { margin-top: 10px; font-size: 13px; padding: 9px 12px; border-radius: 8px; }
.bad .verdict { background: #fdeeee; color: #8d1a1a; }
.good .verdict { background: #e9f6ee; color: #115c33; }
.rules { margin-top: 26px; }
.rules table { border-collapse: collapse; width: 100%; background: #fff;
               border: 1px solid #e3e3e5; border-radius: 10px; font-size: 13px; }
.rules th, .rules td { text-align: left; padding: 8px 11px; border-bottom: 1px solid #f0f0f1;
                       vertical-align: top; }
.rules th { background: #fafafb; font-size: 11.5px; text-transform: uppercase;
            letter-spacing: .04em; color: #616061; }
code { font-family: ui-monospace, Menlo, monospace; font-size: 12.2px;
       background: #f3f3f4; border-radius: 3px; padding: 1px 4px; }
.none { color: #616061; font-style: italic; padding: 12px 14px; }
"""


def mrkdwn(text):
    """Slack *bold* and newlines, as the owner's client would show them."""
    out = escape(text)
    return re.sub(r"\*([^*\n]+)\*", r"<strong>\1</strong>", out)


def message(who, when, text, *, tag="", owner=False, app=True):
    badge = f'<span class="tag {tag[0]}">{tag[1]}</span>' if tag else ""
    initials = "PC" if owner else "FM"
    return (f'<div class="msg"><div class="av{" owner" if owner else ""}">{initials}</div>'
            f'<div><div class="who">{escape(who)}'
            f'{"" if owner or not app else ""}'
            f'{"" if owner else "<span class=app>APP</span>"}'
            f'<time>{escape(when)}</time>{badge}</div>'
            f'<div class="body">{mrkdwn(text)}</div></div></div>')


CONTEXT = [
    message("Owner", "9:21", "Three things to decide before the refit — your read?",
            tag=("ctx", "thread context"), owner=True),
    message("Firstmate", "9:22",
            "Here's my read on all three, with the roster and the route plan both needing "
            "your call:\n• Pick the crew roster — keep the current roster, or swap "
            "in the relief crew?\n• Refine the route plan — now, or after the "
            "survey?\n• Spare anchor stowage — forward or aft?",
            tag=("ctx", "thread context")),
]


def dm_column(title, klass, captured, verdict, *, in_thread):
    thread = "".join(CONTEXT)
    replies, tops = [], []
    for index, post in enumerate(captured):
        rendered = message("Firstmate", f"9:2{4 + index}", post["text"],
                           tag=("captured", "captured chat.postMessage")
                           if post["thread_ts"] else ("dup", "captured — new top-level DM"))
        (replies if post["thread_ts"] else tops).append(rendered)
    if in_thread and replies:
        thread += "".join(replies)
    body = (f'<div class="threadlabel">↳ thread · '
            f'{len(CONTEXT) + len(replies) - 1} replies</div>'
            f'<div class="thread">{thread}</div>')
    if tops:
        body += "".join(tops)
    elif not replies:
        body += '<div class="none">no further owner-facing message</div>'
    return (f'<div class="col {klass}"><h2>{escape(title)}</h2>'
            f'<div class="dm"><div class="dmhead">Firstmate '
            f'<span>· direct message</span></div>'
            f'{body}</div><div class="verdict">{verdict}</div></div>')


def main():
    base, branch, rules, out = (Path(p) for p in sys.argv[1:5])
    base_data = json.loads(base.read_text())
    branch_data = json.loads(branch.read_text())
    rules_data = json.loads(rules.read_text())

    rows = []
    for step in rules_data["steps"]:
        if "command" not in step or step["command"].startswith("fm-slack-post"):
            continue
        outcome = ("refused" if step["exit"] else "accepted")
        rows.append(f'<tr><td><code>{escape(step["command"])}</code></td>'
                    f'<td>{escape(outcome)} (exit {step["exit"]})</td>'
                    f'<td>{escape(step["stderr"]) or "—"}</td></tr>')
    posted = "".join(
        f'<li><code>thread_ts={escape(str(post["thread_ts"]))}</code> — '
        f'{mrkdwn(post["text"])}</li>' for post in rules_data["owner_messages"])

    html = f"""<!doctype html>
<html lang="en"><meta charset="utf-8"><title>Owner DM placement</title>
<style>{STYLE}</style>
<body>
<h1>Owner asks stay in the DM thread that produced the decision</h1>
<p class="sub">Firstmate answered the owner inside one DM thread and then registered two of
those decisions as captain holds. Every bubble tagged <em>captured</em> is a
<code>chat.postMessage</code> payload the product really sent during the demo run against a
loopback Slack API; synthetic hold names and a synthetic thread root
(<code>{escape(base_data["thread_root"])}</code>) stand in for the reported ones.</p>
<div class="cols">
{dm_column(f"Before — base {escape('c3a1991e')}", "bad", base_data["owner_messages"],
           "Both questions are asked a second time as new top-level DMs, away from the "
           "thread that already carried them with context — the reported duplication.",
           in_thread=False)}
{dm_column("After — this branch", "good", branch_data["owner_messages"],
           "The question already written in the thread binds silently (no message at all), "
           "and the one question still to ask arrives as a reply in that same thread. "
           "No top-level DM.", in_thread=True)}
</div>
<div class="rules">
<h2>Placement is stated, never inferred — CLI transcript</h2>
<table><tr><th>command</th><th>outcome</th><th>owner-facing message</th></tr>
{"".join(rows)}</table>
<p class="sub" style="margin-top:12px">Messages the re-deferral and its due date actually
posted, both in the same thread:</p>
<ul>{posted}</ul>
</div>
</body></html>
"""
    out.write_text(html)
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
