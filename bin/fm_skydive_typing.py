"""Type the owner's Slack words into Skydive, for bin/fm-slack-listen.py only.

A paired DM that starts with !skydive is typed into OpenAI's Skydive, unchanged
and unmarked, by the Firstmate Screen app. A message that starts a new job ends
with one fixed line, LINE, about the Done and Question window; nothing else is
ever added. left_out() owns when the owner's words rule that line out.
!skydive-continue, with nothing after it, instead presses Skydive's Continue
button when it has paused for usage.
The owner's click on Continue, under the news that Skydive stopped without a
click of its own, sends the one word "continue" as if it were such a message.
There is deliberately no command line here: only a message or click the listener
itself admitted from Slack can start any of these, so no agent has a verb that
types or presses.

request() recovers the exact words from a Slack event or says why it cannot. Lists
keep the numbers and bullets that Slack shows; bold and italics leave only the words.
send() makes one attempt; a confirmed press counts as "sent" too. The
listener's saved DM record owns the rest: it holds the words, the state of the
attempt, its times, how it was sent and any check that stopped it. It is
written before the app starts, and expires with every other DM record.

Text that someone else left in Skydive's box is the owner's to decide about.
send() hands it back once, for question_blocks() to show in Slack, and only
fingerprint() of it is saved. The owner's yes is a click that
the listener admitted, and sends the saved words with that fingerprint, so the
app clears the box only if it still holds the text that was shown.

last_stop() is the one saved stop without a click. The watch writes it, the
screen check tells the owner about it, and the listener uses it up.
"""

from contextlib import contextmanager
import fcntl
from hashlib import sha256
from html import unescape
import json
import os
from pathlib import Path
import re
from secrets import token_hex
import shutil
import subprocess
import sys
import tempfile
import time

APP = Path.home() / "Applications" / "Firstmate Screen.app"
SWITCH = "skydive-typing"
SENT, NOT_SENT, UNCONFIRMED = "sent", "not-sent", "unconfirmed"

# The one thing ever added to the owner's words, and only here. The app adds it
# after them, unless Skydive turns out to be working on a job already.
LINE = ("When you're done, click Done in the Firstmate window."
        " If you have a question for me, click Question there instead.")
NOT = r"(?:not|don't|dont|never)"
MAC = r"(?:the|my|this) (?:mac|computer)"
# The set phrases that rule the line out, and what the owner then hears.
LEFT_OUT = [(why, re.compile(rf"\b(?:{'|'.join(phrases)})\b")) for why, phrases in (
    ("you said not to use the computer", (
        rf"{NOT} (?:use|touch|control|operate) {MAC}", rf"{NOT} use (?:a |any )?computer(?: use)?",
        rf"without (?:using|touching|controlling|operating) {MAC}", "without (?:using )?computer use", "no computer use")),
    ("you said not to click", (rf"{NOT} click", "without clicking", "no clicks?", "no clicking")),
    ("you said to do nothing on the Mac", (
        rf"{NOT} (?:do|change|open|touch) (?:anything|something) on {MAC}", rf"do nothing on {MAC}",
        rf"without doing anything on {MAC}", rf"leave {MAC} alone")),
)]
NO_WINDOW = "I couldn't show the buttons"
# How long the app gets to have its window ready, in seconds.
READY = 8

COMMAND = re.compile(r"\s*!skydive(?:\s|$)", re.IGNORECASE)
CONTINUE = re.compile(r"\s*!skydive-continue(?![\w-])", re.IGNORECASE)
MARKUP = re.compile(r"<([^<>]*)>")
HOST = re.compile(r"(https?://)[^/?#\\]+/")
BROADCAST = re.compile(r"!(here|channel|everyone)(?:\|.*)?", re.DOTALL)
# Without Slack's structured copy, these may be its formatting or typed characters.
AMBIGUOUS = re.compile(r"[*_~`•]|:[^\s:]+:|^\s*(?:>|\d+\.\s)", re.MULTILINE)

FORMATTED = "Slack changed its formatting or an emoji, so I can't tell exactly what you typed. Send it as plain text"
MENTIONED = ("it mentions a person or channel, and Slack doesn't say how you typed that."
             " Write the name without the mention")
RENAMED_LINK = "it has a link whose text is different from its address. Send the address itself"
IN_LIST = "!skydive is inside a list. Put it on a line of its own, before the list"
# Slack's names for what is refused, in its structured copy.
REFUSED = {
    "rich_text_preformatted": "it has a code block. Send that part as plain text",
    "rich_text_quote": "it has a quote. Send that part as plain text",
    "code": "it has text in code style. Send that part as plain text",
    "strike": "it has crossed-out text. Take it out, or send it as plain text",
    "underline": "it has underlined text. Send that part as plain text",
    "emoji": "it has an emoji. Take it out",
    "color": "it has a color code, which Slack changed. Take it out",
    "date": "it has a date that Slack changed. Write it in words",
    "user": MENTIONED, "usergroup": MENTIONED, "channel": MENTIONED,
}
# Where Slack's text copy can have a mark of its own: these stand for bold, italics, a bullet, a number
# and, from one_break(), spaces beside a mark at a line's edge.
# Slack documents none of its list marks there, so any number or bullet does; the words must still agree.
MARKS = {"\1": re.compile(r"\*"), "\2": re.compile("_"),
         "\3": re.compile("[\u2022\u25e6\u25aa]\ufe0e? ?"), "\4": re.compile(r"(?:\d+|[a-z]+)\. ?"),
         "\5": re.compile(r"[^\S\n]+")}
REASONS = {
    "off": "typing into Skydive is switched off",
    "empty": "there was nothing after !skydive",
    "extra": "!skydive-continue takes nothing after it. To type words into Skydive, use !skydive",
    "file": "it came with a file. Send only text",
    "quoted": "it includes a quoted or forwarded message. Send only text",
    "bridge": "the Slack bridge was switched off or paired again",
    "app": "the Firstmate Screen app isn't installed or needs an update. Run fm-screen.sh setup at the Mac",
    "accessibility": "Accessibility is off for Firstmate Screen. Run fm-screen.sh setup at the Mac",
    "not_responsible": "macOS did not treat Firstmate Screen as its own program",
    "busy": "another send is still running",
    "locked": "the Mac is locked",
    "not_running": "Skydive isn't running",
    "several": "more than one copy of Skydive is running",
    "signature": "the running Skydive isn't signed by OpenAI",
    "no_box": "I couldn't find Skydive's text box",
    "unknown_state": "I couldn't tell whether Skydive is working",
    # Only from an app built before it could send then.
    "working": "Skydive is working, and the Firstmate Screen app needs an update to send then."
               " Run fm-screen.sh setup at the Mac",
    "voice": "Skydive's voice is on",
    "draft": "Skydive's box already has text in it",
    "focus": "Skydive's box didn't keep the keyboard",
    "secure_elsewhere": "another app is using secure keyboard entry, such as a password box",
    "mismatch": "the text in Skydive's box didn't match yours",
    "wiped": "my keyboard check replaced your text in Skydive's box twice, so I took it out again",
    "not_cleared": "I couldn't clear Skydive's box. Look at it before you send this again",
    "slow": "Skydive took too long to take the text",
    "no_text": "the Firstmate Screen app couldn't read the text",
    "unreadable": "I couldn't read all of Skydive's panel",
    "not_paused": "Skydive doesn't say that it paused for usage",
    "no_button": "Skydive's panel has no Continue button that is switched on",
    "several_buttons": "Skydive's panel has more than one Continue button",
    "no_press": "Skydive's Continue button doesn't let another app press it",
    "withdrawn": "the Firstmate Screen app was too late",
}

# What the owner can answer about other text in the box.
CHOICES = {"replace": "Replace it and send mine", "leave": "Leave it"}
CHOICE_ACTION = re.compile(r"fm_skydive_(replace|leave)")
CHOICE_VALUE = re.compile(r"([1-9][0-9]{0,17}):([0-9a-f]{32})")
GONE = "That choice no longer works, so nothing was done in Skydive."
USED = "You already answered that, so nothing more was done in Skydive."
NEWER = "A newer !skydive message of yours was sent, or may have been, so nothing was done in Skydive."
LEFT = "Left as it is. Your message was not sent."

# What the owner hears first about a stop without a click, and its button.
OPENING = "Skydive stopped without saying it was done. You may need to tell it to continue."
CONTINUE_WORD = "continue"
CONTINUE_ACTION = "fm_skydive_continue"
CONTINUE_GONE = "That Continue button no longer works, so nothing was sent to Skydive."
CONTINUE_USED = "You already pressed Continue for that stop, so nothing more was sent to Skydive."
CONTINUE_WORKING = "Skydive is working again, so nothing was sent."
# Slack takes 3,000 UTF-16 units in one text, and a character can need two.
SHOWN = 1500


class Unclear(Exception):
    """The exact words cannot be recovered from what Slack delivered."""


def typing_on(config):
    return (config / SWITCH).is_file()


def is_command(text):
    return isinstance(text, str) and (COMMAND.match(text) or CONTINUE.match(text)) is not None


def link(url, label):
    # Slack adds the scheme to a bare address and keeps what was typed as its label.
    if not label or label == url:
        return url
    if url.rstrip("/") in (scheme + label.rstrip("/") for scheme in ("http://", "https://", "mailto:", "tel:")):
        return label
    # Slack may cut a long address short, ending it with one "…". The whole host
    # must still show, so that the label cannot pass for another site.
    host = HOST.match(url)
    if host and label.endswith("…"):
        shown = label[:-1]
        for start in (0, host.end(1)):
            if url.startswith(shown, start) and host.end() <= start + len(shown) < len(url):
                return url
    raise Unclear(RENAMED_LINK)


def decoded(text):
    def plain(match):
        body = match[1]
        if body[:1] in ("@", "#") or body.startswith("!subteam"):
            raise Unclear(MENTIONED)
        broadcast = BROADCAST.fullmatch(body)
        if broadcast:
            return "@" + broadcast[1]
        if body.startswith("!"):
            raise Unclear(FORMATTED)
        url, _, label = body.partition("|")
        return link(url, label)
    # Slack escapes only these three, and escapes a typed "&amp;" again.
    return re.sub(r"&(?:amp|lt|gt);", lambda match: unescape(match[0]), MARKUP.sub(plain, text))


def marker(style, indent, number):
    """The bullet or number that Slack shows. It changes with the level, and starts over at the fourth."""
    level = indent % 3
    if style == "bullet":
        return "\u2022\u25e6\u25aa"[level]
    if level == 0:
        return f"{number}."
    name = ""
    if level == 1:
        while number:
            number, letter = divmod(number - 1, 26)
            name = chr(ord("a") + letter) + name
    else:
        for value, letters in ((1000, "m"), (900, "cm"), (500, "d"), (400, "cd"), (100, "c"), (90, "xc"),
                               (50, "l"), (40, "xl"), (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i")):
            count, number = divmod(number, value)
            name += letters * count
    return name + "."


def section(part):
    """One paragraph or list item: its words, and the same with MARKS where bold or italics start and end."""
    if part["type"] != "rich_text_section":
        raise Unclear(REFUSED.get(part["type"], FORMATTED))
    words = form = ""
    for item in part["elements"]:
        if item["type"] == "text":
            text = item["text"]
        elif item["type"] == "link":
            text = link(item["url"], item.get("text"))
        elif item["type"] == "broadcast":
            text = "@" + item["range"]
        else:
            raise Unclear(REFUSED.get(item["type"], FORMATTED))
        styles = {name for name, on in (item.get("style") or {}).items() if on}
        for name in sorted(styles - {"bold", "italic"}):
            raise Unclear(REFUSED.get(name, FORMATTED))
        if any(mark in text for mark in MARKS):
            raise Unclear(FORMATTED)
        words += text
        # Slack doesn't say which mark comes first when text is both.
        mark = {0: "", 1: "\1" if "bold" in styles else "\2", 2: "\1\2\1"}[len(styles)]
        core = text.strip()
        if mark and core:
            # A mark can be on either side of a space at the end, and around each line.
            before, after = text[:text.index(core)], text[text.index(core) + len(core):]
            core = re.sub(r"[^\S\n]*\n\s*", lambda gap: mark + gap[0] + mark, core)
            text = ((mark if before and "\n" not in before else "") + before + mark + core
                    + mark + after + (mark if after and "\n" not in after else ""))
        form += text
    return words, form


def structured(blocks):
    """The message from Slack's rich text, which also names its formatting.

    (the words, with each list item on its own line behind its number or bullet,
    the same with MARKS in place of what Slack may have added, whether it has a list)
    """
    words = form = ""
    lists = after = False
    for block in blocks:
        if block["type"] != "rich_text":
            raise Unclear(FORMATTED)
        for part in block["elements"]:
            listed = part["type"] == "rich_text_list"
            if listed or after:
                form += "\n"
                # Text before a list can already end its own line.
                if words and (after or not words.endswith("\n")):
                    words += "\n"
            after = listed
            if not listed:
                text, marked = section(part)
                words, form = words + text, form + marked
                continue
            lists = True
            if part.get("border"):
                # Slack draws a list inside a quote this way.
                raise Unclear(REFUSED["rich_text_quote"])
            indent, first = part.get("indent") or 0, (part.get("offset") or 0) + 1
            mark = {"bullet": "\3", "ordered": "\4"}[part["style"]]
            rows = [section(item) for item in part["elements"]]
            words += "\n".join(f"{'    ' * indent}{marker(part['style'], indent, number)} {text}"
                               for number, (text, _) in enumerate(rows, first))
            form += "\n".join(mark + marked for _, marked in rows)
    return words, form, lists


def one_break(text):
    """Text with no blank lines, and no spaces around its line breaks. Slack's two copies of a list differ in those."""
    def gap(match):
        # Only the structured copy has MARKS here. A space beside one may be inside Slack's own mark.
        return "\n".join(re.sub(r"\s+", "\5" if edge.strip() else "", edge) for edge in match[0].split("\n", 1))
    return re.sub("[\\s\1\2]*\n[\\s\1\2]*", gap, f"\n{text}\n")


def agrees(text, form):
    """Whether text is form, with or without a mark at each of its MARKS."""
    ends = {0}
    for piece in re.split("([\1-\5])", form):
        if piece in MARKS:
            ends |= {found.end() for end in ends if (found := MARKS[piece].match(text, end))}
        else:
            ends = {end + len(piece) for end in ends if text.startswith(piece, end)}
    return len(text) in ends


def request(event):
    """What a message is_command() accepts asks for.

    {"text": exact words} to type or {"continue": True} to press, with
    {"refused": why} in place of the words or beside "continue".
    """
    return {**({"continue": True} if CONTINUE.match(event["text"]) else {}), **asked(event)}


def asked(event):
    if event.get("files"):
        return {"refused": REASONS["file"]}
    try:
        if any(item.get("is_share") or item.get("is_msg_unfurl") for item in event.get("attachments") or ()):
            return {"refused": REASONS["quoted"]}
        pressing = CONTINUE.match(event["text"])
        if pressing and event["text"][pressing.end():].strip():
            return {"refused": REASONS["extra"]}
        blocks = event.get("blocks")
        # First, because only the structured copy names what is refused.
        shown, form, lists = structured(blocks) if blocks else (None, None, False)
        words = decoded(event["text"])
        if blocks:
            if not (agrees(one_break(words), one_break(form)) if lists else agrees(words, form)):
                raise Unclear(FORMATTED)
            words = shown
            if not is_command(words):
                raise Unclear(IN_LIST if lists else FORMATTED)
        elif AMBIGUOUS.search(words):
            raise Unclear(FORMATTED)
    except Unclear as error:
        return {"refused": str(error)}
    except (AttributeError, KeyError, TypeError):
        return {"refused": FORMATTED}
    if pressing:
        return {}
    words = words[COMMAND.match(words).end():]
    return {"text": words} if words.strip() else {"refused": REASONS["empty"]}


def left_out(words):
    """Why the button line cannot go with these words, or None. Unusual wording can be missed."""
    plain = " ".join(re.sub("[\u2018\u2019\u02bc\u00b4`]", "'", words).lower().split())
    return next((why for why, phrases in LEFT_OUT if phrases.search(plain)), None)


def window(root, number):
    """The directory that the window for this message's job shares with the watch."""
    return root / SWITCH / f"buttons-{number}"


def window_ready(folder):
    """Start the window, still hidden. False means that Skydive must not be told about it."""
    shutil.rmtree(folder, ignore_errors=True)
    answer = folder / "result.json"
    try:
        folder.mkdir(mode=0o700)
        # Not launch(): this one stays open until its job ends.
        subprocess.run(["open", "-n", "-g", str(APP), "--args", "buttons", str(folder)],
                       stdin=subprocess.DEVNULL, capture_output=True, timeout=READY, check=True)
        end = time.monotonic() + READY
        while not answer.exists() and time.monotonic() < end:
            time.sleep(0.05)
        ready = json.loads(answer.read_text()).get("status") == "ok"
        answer.unlink()
    except (AttributeError, OSError, ValueError, subprocess.SubprocessError):
        ready = False
    if not ready:
        shutil.rmtree(folder, ignore_errors=True)
    return ready


def launch(name, work):
    """Ask the app for one thing. None means that it did not answer.

    LaunchServices starts it, so macOS checks the app's own permissions.
    """
    try:
        subprocess.run(["open", "-W", "-n", "-g", str(APP), "--args", name, str(work)],
                       stdin=subprocess.DEVNULL, capture_output=True, timeout=30, check=False)
        answer = work / "result.json"
        result = json.loads(answer.read_text())
        answer.unlink()
        return result if isinstance(result, dict) and isinstance(result.get("status"), str) else None
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def clean(root):
    """Remove text left by a power loss before the app took it."""
    for stale in (root / SWITCH).glob("send-*"):
        shutil.rmtree(stale, ignore_errors=True)


def send(root, words, number, agreed=None):
    """One attempt: (outcome, reason or None, detail, found).

    Call it again for one message only after the owner agreed to replace other
    text in the box, with that text's fingerprint as agreed. found is such
    text, or None. It is for the owner alone: never save, log or print it.

    The window is ready before anything is typed, so the line never names one
    that isn't there. It stays hidden until the watch of message `number` shows
    it, and goes again here if the line surely did not go with the words.
    """
    why = None if words is None else left_out(words)
    folder = None if words is None or why else window(root, number)
    if folder and sys.platform == "darwin" and APP.is_dir():
        folder.parent.mkdir(mode=0o700, exist_ok=True)
        if not window_ready(folder):
            folder, why = None, NO_WINDOW
    outcome, reason, detail, found = attempt(root, words, LINE if folder else None, agreed)
    if folder and (outcome == NOT_SENT or (detail or {}).get("joined")):
        shutil.rmtree(folder, ignore_errors=True)
    if why and outcome != NOT_SENT and not (detail or {}).get("joined"):
        detail = {**(detail or {}), "no_line": why}
    return outcome, reason, detail, found


def attempt(root, words, line, agreed):
    """send() without the window.

    words is None to press Continue instead. detail says how the app did it or
    which check stopped it, with its description of the focus or the panel
    then. "joined" there means that Skydive was already working, so the words
    went into that job. The app puts no text from Skydive in it.
    """
    if sys.platform != "darwin":
        return NOT_SENT, "typing into Skydive works only on macOS", {"check": "macos"}, None
    if not APP.is_dir():
        return NOT_SENT, REASONS["app"], {"check": "app"}, None
    folder = root / SWITCH
    folder.mkdir(mode=0o700, exist_ok=True)
    clean(root)
    name, file = ("continue", "once") if words is None else ("replace" if agreed else "send", "text")
    with tempfile.TemporaryDirectory(prefix="send-", dir=folder, ignore_cleanup_errors=True) as temp:
        draft = Path(temp) / file
        with os.fdopen(os.open(draft, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as handle:
            handle.write((words or "").encode())
        if line:
            (Path(temp) / "line").write_text("\n\n" + line)
        if agreed:
            (Path(temp) / "agreed").write_text(json.dumps({key: agreed[key] for key in ("salt", "hash", "length")}))
        result = launch(name, Path(temp))
        if result is None:
            # The app removes the file before it types or presses. Removing it
            # first proves that it did neither and stops an app that starts late.
            try:
                draft.unlink()
            except FileNotFoundError:
                return UNCONFIRMED, None, {"check": "no_answer"}, None
            return NOT_SENT, REASONS["app"], {"check": "app"}, None
    status = result["status"]
    if status == "ok":
        return SENT, None, result.get("detail") or None, None
    detail = {"check": status, "left": result.get("left"), **(result.get("detail") or {})}
    if status not in REASONS:
        return UNCONFIRMED, None, detail, None
    left = result.get("left") and status != "not_cleared"
    return (NOT_SENT, REASONS[status] + (". Some of it may still be in the box" if left else ""), detail,
            result.get("found") or None)


def fingerprint(text):
    """What is saved about text in the box: enough for the app to know it again, and not the text."""
    salt = token_hex(16)
    return {"salt": salt, "hash": sha256((salt + text).encode()).hexdigest(),
            "length": len(text.encode("utf-16-le")) // 2}


def question(request, again):
    """The line above text found in the box. again means that the owner had agreed to replace other text."""
    detail = request["detail"]
    if detail["check"] == "draft":
        line = ("The text in Skydive's box changed, so I didn't clear it or send yours."
                if again and not detail.get("replaced") else
                "Not sent to Skydive: its box already has text in it.")
    else:
        line = "Not sent to Skydive: the text in its box didn't match yours."
    if detail.get("replaced"):
        line += " The text you agreed to replace was cleared."
    # Text in its box can make an idle Skydive look busy.
    working = {True: "Skydive may be working.", False: "Skydive has stopped."}.get(
        detail.get("working"), "I couldn't tell whether Skydive is working.")
    return f"{line} {working}"


def question_blocks(number, token, line, found):
    """Plain text throughout, so nothing in the box can format, mention anyone or become a link."""
    def plain(text):
        return {"type": "plain_text", "text": text, "emoji": False}
    note = f"Shortened: this is the first {SHOWN:,} of {len(found):,} characters."
    return [
        {"type": "section", "text": plain(line)},
        {"type": "section", "text": plain(found[:SHOWN] if found[:SHOWN].strip() else "(only spaces or line breaks)")},
        *([{"type": "context", "elements": [plain(note)]}] if len(found) > SHOWN else []),
        {"type": "actions", "elements": [
            {"type": "button", "text": plain(label), "action_id": f"fm_skydive_{name}", "value": f"{number}:{token}"}
            for name, label in CHOICES.items()]},
    ]


def maybe_typed(request):
    """Whether a saved request's words were sent to Skydive, or may have been."""
    return "text" in request and (request.get("state") == "attempting"
                                  or request.get("outcome") in (SENT, UNCONFIRMED))


def joined(request):
    """Whether a saved request's words went into a job that was already running, or may have."""
    return bool((request.get("detail") or {}).get("joined"))


@contextmanager
def last_stop(root):
    """The last stop without a click, or {}, under its lock. A change made to it is saved.

    token names it and its button, dm and thread_ts say whose job it was, stop is when
    Skydive went quiet, told is set once the owner heard, and used is the number of the
    owner's press, unless that surely sent nothing.
    """
    path = root / "skydive-stop.json"
    with (root / "skydive-stop.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            saved = json.loads(path.read_text())
        except (FileNotFoundError, ValueError):
            saved = {}
        stop = dict(saved)
        yield stop
        if stop != saved:
            with tempfile.NamedTemporaryFile("w", dir=root, prefix=".skydive-stop.", delete=False) as handle:
                handle.write(json.dumps(stop) + "\n")
            os.replace(handle.name, path)


def sent_since(stop, number, request):
    """Whether a saved request reached Skydive after this stop, or may have.

    A message into the running job, or a press of Continue, from before the stop is part of that job.
    """
    if number == stop["dm"] or not (request.get("state") == "attempting"
                                    or request.get("outcome") in (SENT, UNCONFIRMED)):
        return False
    return (request.get("attempted_at", 0) >= stop["stop"]
            or "text" in request and number > stop["dm"] and not joined(request))


def continue_blocks(token, text):
    return [
        {"type": "section", "text": {"type": "plain_text", "text": text, "emoji": False}},
        {"type": "actions", "elements": [
            {"type": "button", "text": {"type": "plain_text", "text": "Continue", "emoji": False},
             "action_id": CONTINUE_ACTION, "value": token}]},
    ]


def reply(request):
    outcome, reason, pressing = request["outcome"], request["reason"], "continue" in request
    no_line = (request.get("detail") or {}).get("no_line")
    if outcome == SENT:
        if pressing:
            return "Skydive continued."
        if joined(request):
            return "Sent to Skydive while it was working."
        return f"Sent to Skydive without the button line, because {no_line}." if no_line else "Sent to Skydive."
    if outcome == NOT_SENT:
        if pressing:
            return f"Continue was not pressed: {reason}."
        cleared = (request.get("detail") or {}).get("replaced")
        return f"Not sent to Skydive: {reason}." + (" The text you agreed to replace was cleared." if cleared else "")
    if pressing:
        return "I couldn't confirm that Skydive continued. Look at Skydive before you send this again."
    return ("I couldn't confirm it was sent to Skydive. Look at Skydive before you send it again."
            + (f" The button line was left out, because {no_line}." if no_line else ""))
