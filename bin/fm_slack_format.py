"""Render the Markdown used in Firstmate replies as bounded Slack messages."""

import html
import re
from urllib.parse import quote


# Leave room below Slack's 4,000-character recommendation for code wrappers.
LIMIT = 3900
FENCE = re.compile(r"(?m)^[ \t]*(`{3,}|~{3,})[^\n]*\n")
INLINE = re.compile(
    r"(?P<code>`+)(?P<literal>[^`\n]+)(?P=code)"
    r"|\[(?P<label>[^\]\n]+)\]\((?P<url>https?://(?:[^\s()]|\([^\s()]*\))+)\)"
    r"|\*\*(?P<bold>[^*\n]+)\*\*|__(?P<bold_under>[^_\n]+)__"
    r"|(?<!\w)\*(?P<italic>[^*\n]+)\*(?!\w)|~~(?P<strike>[^~\n]+)~~"
)
SLACK_SPAN = re.compile(r"<https?://[^>\n]+>|`[^`\n]+`|&(?:amp|lt|gt);")


def escape(text):
    return html.escape(text, quote=False)


def inline(text):
    rendered = []
    end = 0
    for match in INLINE.finditer(text):
        rendered.append(escape(text[end:match.start()]))
        if match["code"]:
            rendered.append("`" + escape(match["literal"]) + "`")
        elif match["url"]:
            url = quote(match["url"], safe=":/?#[]@!$&'()*+,;=%")
            rendered.append(f"<{escape(url)}|{escape(match['label'])}>")
        else:
            for name, delimiter in (("bold", "*"), ("bold_under", "*"),
                                    ("italic", "_"), ("strike", "~")):
                if match[name]:
                    rendered.append(delimiter + escape(match[name]) + delimiter)
                    break
        end = match.end()
    rendered.append(escape(text[end:]))
    return "".join(rendered)


def prose(text):
    lines = []
    for line in text.splitlines(keepends=True):
        heading = re.fullmatch(r" {0,3}#{1,6}[ \t]+(.+?)(?: +#+)? *(\n?)", line)
        if heading:
            lines.append(f"*{inline(heading[1])}*{heading[2]}")
        elif line.startswith("> "):
            lines.append("> " + inline(line[2:]))
        else:
            lines.append(inline(line))
    return "".join(lines)


def split_at_breaks(text, limit):
    while len(text) > limit:
        # Prefer paragraphs, then lines and words. Keep short Slack markup
        # spans together even if the cut would otherwise land on a space.
        spans = [match.span() for match in SLACK_SPAN.finditer(text[:limit * 2])]
        cap = next((start for start, end in spans if 0 < start < limit < end), limit)
        for separator in ("\n\n", "\n", " "):
            position = text.rfind(separator, cap // 2, cap)
            cut = position + len(separator)
            if position >= 0 and not any(start < cut < end for start, end in spans):
                cap = cut
                break
        yield text[:cap]
        text = text[cap:]
    if text:
        yield text


def blocks(text, limit):
    start = 0
    while opening := FENCE.search(text, start):
        yield from split_at_breaks(prose(text[start:opening.start()]), limit)
        fence = opening[1]
        pattern = rf"(?m)^[ \t]*{fence[0]}{{{len(fence)},}}[ \t]*(?:\n|$)"
        closing = re.compile(pattern).search(text, opening.end())
        end = closing.start() if closing else len(text)
        literal = escape(text[opening.end():end])
        for chunk in split_at_breaks(literal, limit - 8):
            yield "```\n" + chunk + ("" if chunk.endswith("\n") else "\n") + "```"
        start = closing.end() if closing else len(text)
        if closing and text[closing.start():closing.end()].endswith("\n"):
            yield "\n"
    yield from split_at_breaks(prose(text[start:]), limit)


def render(text, limit=LIMIT):
    parts = []
    current = ""
    for block in blocks(text, limit):
        if len(current) + len(block) > limit:
            if current.strip():
                parts.append(current)
            current = ""
        current += block
    if current.strip():
        parts.append(current)
    return parts
