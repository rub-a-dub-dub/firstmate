# Render the captured Slack API calls as the direct message the owner sees.
# Nothing here invents content: every bubble, emoji and reply thread comes from
# a chat.postMessage / reactions.add / reactions.remove payload the bridge
# actually sent, interleaved with the owner's own DMs in the order they arrived.
import html, json, re, sys
from pathlib import Path

OUT = Path(sys.argv[1])
EMOJI = {"eyes": "\U0001F440", "warning": "⚠️", "white_check_mark": "✅"}
SCENES = [
    ("base-busy", "BEFORE — owner DM while the session is busy",
     "base 2c0391ea · the reported incident: the DM is refused outright"),
    ("target-busy", "AFTER — owner DM while the session is busy",
     "this change · queued with \U0001F440, then run as soon as the session is free"),
    ("base-swap", "BEFORE — reactions on a DM the bot could not run",
     "base 2c0391ea · the stale \U0001F440 stays on the message"),
    ("target-swap", "AFTER — reactions on a DM the bot could not run",
     "this change · ⚠️ replaces the \U0001F440 it supersedes"),
    ("target-expired", "AFTER — a queued DM that outlived its deadline",
     "this change · ⚠️ plus a resend line, never a silent drop"),
    ("target-ask", "AFTER — Firstmate needs the owner (PR ready to review)",
     "this change · the ask is mirrored into Slack with its PR link"),
]


def mrkdwn(text):
    out = html.escape(text)
    out = re.sub(r"`([^`]+)`", r"<code>\1</code>", out)
    out = re.sub(r"(?<!\w)\*([^*\n]+)\*(?!\w)", r"<b>\1</b>", out)
    out = re.sub(r"(?<!\w)_([^_\n]+)_(?!\w)", r"<i>\1</i>", out)
    out = re.sub(r"(https?://\S+)", r'<a href="\1">\1</a>', out)
    return out.replace("\n", "<br>")


def timeline(tag):
    calls = json.loads((OUT / f"slack-api-calls-{tag}.json").read_text())
    story = json.loads((OUT / f"narrative-{tag}.json").read_text())
    bubbles, by_ts, seen = [], {}, 0

    def flush(upto):
        nonlocal seen
        while seen < upto:
            call, seen = calls[seen], seen + 1
            payload, kind = call["payload"], call["api"].rsplit(".", 1)[-1]
            if kind == "postMessage":
                bubble = {"who": "Firstmate", "bot": True, "text": payload["text"],
                          "reactions": [], "reply": bool(payload.get("thread_ts"))}
                bubbles.append(bubble)
            elif kind in ("add", "remove"):
                target = by_ts.get(payload["timestamp"])
                if target is None:
                    continue
                names = [name for name, _ in target["reactions"]]
                if kind == "add" and payload["name"] not in names:
                    target["reactions"].append([payload["name"], True])
                elif kind == "remove" and payload["name"] in names:
                    target["reactions"][names.index(payload["name"])][1] = False

    for entry in story:
        flush(entry["calls"])
        if entry["kind"] == "owner" and "dm" in entry:
            bubble = {"who": "Owner", "bot": False, "text": entry["dm"],
                      "reactions": [], "reply": False}
            bubbles.append(bubble)
            by_ts[entry["ts"]] = bubble   # the bot reacts on this exact message ts
    flush(len(calls))
    return bubbles, story


def render():
    sections = []
    for tag, title, caption in SCENES:
        if not (OUT / f"slack-api-calls-{tag}.json").exists():
            continue
        bubbles, story = timeline(tag)
        rows = []
        for bubble in bubbles:
            marks = "".join(
                f'<span class="r{"" if live else " gone"}" title="{name}">'
                f'{EMOJI.get(name, name)}</span>' for name, live in bubble["reactions"])
            if any(not live for _, live in bubble["reactions"]):
                marks += '<span class="hint">faded = the bot removed it again</span>' 
            rows.append(
                f'<div class="msg {"bot" if bubble["bot"] else "owner"}'
                f'{" reply" if bubble["reply"] else ""}">'
                f'<div class="av">{"FM" if bubble["bot"] else "YOU"}</div>'
                f'<div class="body"><div class="who">{bubble["who"]}'
                f'{"<span class=app>APP</span>" if bubble["bot"] else ""}'
                f'{"<span class=thr>in thread</span>" if bubble["reply"] else ""}</div>'
                f'<div class="txt">{mrkdwn(bubble["text"])}</div>'
                f'{f"<div class=rr>{marks}</div>" if marks else ""}</div></div>')
        log = "".join(f'<div class="ln {e["kind"]}"><span>{e["kind"]}</span>'
                      f'{html.escape(e["text"])}</div>' for e in story)
        kind = "before" if tag.startswith("base") else "after"
        sections.append(
            f'<section class="{kind}"><h2>{title}</h2><p class="cap">{caption}</p>'
            f'<div class="dm"><div class="hdr"># Firstmate · direct message</div>'
            f'{"".join(rows) or "<div class=empty>no message</div>"}</div>'
            f'<details open><summary>what ran</summary><div class="log">{log}</div></details>'
            f'</section>')
    style = """
body{margin:0;background:#f4f4f6;font:14px/1.5 -apple-system,'Helvetica Neue',sans-serif;color:#1d1c1d}
h1{font-size:21px;margin:0 0 4px}
.lede{color:#616061;margin:0 0 22px;max-width:980px}
.grid{display:grid;grid-template-columns:1fr 1fr;gap:18px;align-items:start}
section{background:#fff;border:1px solid #e0e0e2;border-radius:10px;padding:14px 16px}
section.before{border-left:5px solid #c9403f}section.after{border-left:5px solid #2b7a4b}
h2{font-size:15px;margin:0 0 2px}
.cap{color:#616061;font-size:12.5px;margin:0 0 12px}
.dm{border:1px solid #e8e8ea;border-radius:8px;overflow:hidden}
.hdr{background:#f8f8f8;border-bottom:1px solid #e8e8ea;padding:7px 12px;font-weight:700;font-size:12.5px;color:#616061}
.msg{display:flex;gap:9px;padding:10px 12px}
.msg+.msg{border-top:1px solid #f3f3f4}
.msg.reply{padding-left:38px;background:#fcfcfd}
.av{width:30px;height:30px;border-radius:6px;background:#4a154b;color:#fff;font:700 10px/30px sans-serif;text-align:center;flex:none}
.msg.owner .av{background:#1264a3}
.who{font-weight:700;font-size:13px}
.app{background:#e8e8e8;color:#616061;font-size:9px;font-weight:700;border-radius:3px;padding:1px 4px;margin-left:6px;vertical-align:2px}
.thr{color:#616061;font-size:11px;font-weight:400;margin-left:7px}
.txt{white-space:normal}
.txt code{background:#f6f2f0;color:#c0392b;border:1px solid #e8e3e1;border-radius:3px;padding:0 3px;font-size:12px}
.txt a{color:#1264a3}
.rr{margin-top:7px}
.r{display:inline-block;border:1px solid #d6e9f8;background:#e8f5fc;border-radius:11px;padding:1px 8px;margin-right:5px;font-size:14px}
.r.gone{opacity:.3;border-style:dashed;background:#f4f4f6;text-decoration:line-through}
.hint{color:#8d8d8d;font-size:10.5px;margin-left:4px}
.empty{padding:14px;color:#9a9a9a}
details{margin-top:11px}
summary{cursor:pointer;color:#616061;font-size:12px}
.log{margin-top:7px;font:11.5px/1.65 ui-monospace,Menlo,monospace;background:#fbfbfc;border:1px solid #eee;border-radius:6px;padding:9px}
.ln span{display:inline-block;width:64px;color:#8d8d8d;text-transform:uppercase;font-size:9.5px}
.ln.owner span{color:#1264a3}.ln.session span{color:#2b7a4b}.ln.bridge span{color:#8e44ad}
"""
    return (f'<!doctype html><meta charset="utf-8"><title>Slack bridge: owner asks and busy delivery</title>'
            f'<style>{style}</style><body style="padding:22px">'
            f'<h1>Firstmate Slack bridge — what the owner sees</h1>'
            f'<p class="lede">Rendered from the Slack API calls the real bridge made against a loopback '
            f'Slack endpoint: <code>bin/fm-slack-listen.py</code> deciding delivery, and the real '
            f'<code>bin/fm-slack.sh</code> / <code>fm-slack-post.py</code> commands posting and reacting. '
            f'The BEFORE panels run the same scenes against base commit 2c0391ea.</p>'
            f'<div class="grid">{"".join(sections)}</div></body>')


(OUT / "slack-dm.html").write_text(render())
print("wrote", OUT / "slack-dm.html")
