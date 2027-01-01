"""Render the shared command reference for the Slack canvas and slash help."""

import re
from html import escape
from pathlib import Path

# Owner-facing wording lives here. A skill description is the harness's
# always-loaded trigger index and is never shown to the owner.
SKILL_COMMANDS = {
    "afk": ("!afk", "Pause routine updates while you're away."),
    "ahoy": ("!ahoy", "Get a recap of this session and see what still needs your decision."),
    "bearings": ("!bearings", "See what's underway, what finished, what's next, and what needs your input."),
    "lavish-url": ("!lavish-url <url>",
                   "Open a web page in Lavish so you can mark it up and send feedback to the project."),
    "quiet": ("!quiet", "Reduce routine updates until you send `!quiet off`."),
    "stow": ("!stow", "Save what we've learned and catch up the records for open work."),
    "updatefirstmate": ("!updatefirstmate", "Update Firstmate and the teams it manages."),
}

# The listener answers these itself, even while no session is reachable.
BRIDGE_COMMANDS = [
    ("!help", "List the commands this direct message accepts."),
    ("!status", "Check the session, queued messages, and the mirror."),
    ("!mirror on", "Copy the session's completed terminal turns here."),
    ("!mirror off", "Stop copying terminal turns here."),
]


SKYDIVE_COMMANDS = [
    ("!skydive <text>", "Type your words into Skydive on the Mac, even while it's working."),
    ("!skydive-continue", "Press Skydive's Continue button when it has paused for usage."),
]


def command_files(root=None):
    if root is None:
        root = Path(__file__).resolve().parent.parent / ".agents" / "skills"
    if not root.is_dir():
        raise OSError("bundled skill directory is unavailable")
    return sorted(root.glob("*/SKILL.md"))


def render(skill_files, *, slash=False, typing_on=False):
    names = set()
    for path in skill_files:
        try:
            lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue  # A skill installed or removed under us is not this canvas's problem.
        if not lines or lines[0] != "---" or "---" not in lines[1:]:
            continue
        fields = "\n".join(lines[1:lines.index("---", 1)])
        if not re.search(r"^user-invocable: true\s*$", fields, re.MULTILINE):
            continue
        name = re.search(r"^name: ([a-z0-9-]+)[ \t]*$", fields, re.MULTILINE)
        if name:
            names.add(name[1])

    intro = ("Use `/fm <command> [args]` from a conversation's main composer." if slash else
             "Send a command in this direct message, or just ask in plain language.")
    commands = [SKILL_COMMANDS.get(name, (f"!{name}", "")) for name in sorted(names)]
    commands.extend(BRIDGE_COMMANDS)
    if typing_on and not slash:
        commands.extend(SKYDIVE_COMMANDS)
    rows = []
    for command, synopsis in commands:
        if slash:
            command = "/fm " + command[1:]
            synopsis = synopsis.replace("`!", "`/fm ")
        rows.append(f"- `{command}` - {synopsis}" if synopsis else f"- `{command}`")
    title = "*Firstmate commands*" if slash else "## Firstmate commands"
    reference = "\n".join([title, "", intro, "", *rows]) + "\n"
    return escape(reference, quote=False) if slash else reference
