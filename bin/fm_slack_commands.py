"""Render the Slack Bearings canvas's reference for bundled commands."""

import re


def render(skill_files):
    commands = {}
    for path in skill_files:
        lines = path.read_text(encoding="utf-8").splitlines()
        if not lines or lines[0] != "---" or "---" not in lines[1:]:
            continue
        fields = "\n".join(lines[1:lines.index("---", 1)])
        if not re.search(r"^user-invocable: true\s*$", fields, re.MULTILINE):
            continue
        name = re.search(r"^name: ([a-z0-9-]+)[ \t]*$", fields, re.MULTILINE)
        # The synopsis is the first line of the repo's folded description,
        # or the inline description for skills without a separate trigger.
        description = re.search(r"^description: ([^\n]+)(?:\n +([^\n]+))?", fields, re.MULTILINE)
        synopsis = None
        if description:
            synopsis = description[1].strip()
            if re.fullmatch(r"[>|][+-]?", synopsis):
                synopsis = (description[2] or "").strip()
        if not name or not synopsis or name[1] in commands:
            raise ValueError("invalid invocable skill synopsis")
        commands[name[1]] = synopsis

    intro = "Send a command in this direct message, or just ask in plain language."
    rows = [f"- `!{name}` - {description}" for name, description in sorted(commands.items())]
    return "\n".join(["## Firstmate commands", "", intro, "", *rows]) + "\n"
