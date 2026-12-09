"""Render the Slack canvas using the Bearings skill's chat-response contract."""

import re


# Canvas labels come from task titles. Never render the free-form status,
# decision reason, contribution verdict, or local artifact path verbatim.
PRIVATE_TEXT = re.compile(
    r"(?i)\b(?:https?://\S+|(?:xox[a-z]|xapp|sk|gh[pousr]|github_pat)[-_][\w-]+"
    r"|(?:password|passphrase|token|secret|api[_ -]?key|authorization)\s*[:=]\s*.*"
    r"|bearer\s+\S+)|(?:~/|/(?=Users/|home/|var/|tmp/))\S+"
)
LINK = re.compile(r"https://[A-Za-z0-9.-]+(?::[0-9]+)?/[A-Za-z0-9_./%~@+:-]+")
READY = re.compile(r"^checks green: PR (?:ready for review|held for merge)\b")
# The delivery reports bin/fm-dod-lib.sh accepts from a ship, and the shape its
# status-log note takes: the report may carry trailing prose, and the snapshot's
# bound may have cut its tail.
REPORTS = ("checks green", "published for review", "uploaded for review")
REPORT_NOTE = re.compile(r"^(?:PR|review) (\S+) (.+)$")
WITH_DATE = re.compile(r"^until (\d{4}-\d{2}-\d{2})(?=[:T ]|$)")
WITH_AGE = re.compile(r"^held (\d+)d(?=[: ]|$)")


def linked(text, url):
    return f"{text} · [{url}]({url})" if url and LINK.fullmatch(url) else text


def section(title, rows, empty):
    return f"## {title}\n\n" + ("\n".join(f"- {row}" for row in rows) if rows else empty)


def render(snapshot):
    if snapshot["schema"] != "fm-bearings.v1":
        raise ValueError("unexpected Bearings snapshot schema")
    decisions = snapshot["decisions_open"]
    current = snapshot["in_flight"]
    landed = snapshot["landed"]
    gates = snapshot["gates"]
    homes = snapshot["secondmates"]
    contributions = snapshot.get("contributions") or {}
    actions = contributions.get("captain", [])
    recorded = {row["id"]: row["url"] for row in snapshot["recorded_prs"]}
    private_ids = {part for rows in (decisions, current, landed, gates, homes, actions)
                   for row in rows for part in (row.get("id") or row.get("task") or "").split("/")
                   if part}
    private_ids.update(part for row in gates for part in (row.get("blocked_by") or "").split(",")
                       if part and part != "-")
    id_pattern = re.compile(r"(?<![\w-])(?:" + "|".join(map(re.escape, sorted(private_ids)))
                            + r")(?![\w-])", re.IGNORECASE) if private_ids else None

    def title(value, fallback):
        value = " ".join((value or "").split())
        if value and value.endswith("…") and any(i.startswith(value[:-1]) for i in private_ids):
            return fallback
        value = PRIVATE_TEXT.sub("[private]", value)
        if id_pattern:
            value = id_pattern.sub("", value)
        value = value.strip(" /:-")
        # Preserve literal labels without allowing links, mentions, or formatting.
        return re.sub(r"([\\`*_\[\]<>@!~&#:])", r"\\\1", value) if value else fallback

    decision_keys = {(row["owner"], row.get("key")) for row in decisions}
    decision_ids = {row["id"] for row in decisions}
    action_links = {(row["owner"], row["task"]): row.get("url") for row in actions}
    calls = []
    call_links = set()
    for row in decisions:
        url = recorded.get(row["id"]) or action_links.get((row["owner"], row.get("key")))
        calls.append(linked(title(row.get("title"), "Decision awaiting your input"), url))
        if url:
            call_links.add(url)
    landed_links = {row.get("artifact") for row in landed}

    underway = []
    status = {"working": "In progress", "paused": "Waiting", "parked": "Waiting",
              "blocked": "Blocked", "failed": "Needs attention", "done": "Complete",
              "unknown": "Status unavailable"}
    for row in current:
        name = title(row.get("name"), "Work item")
        state = row.get("state")
        url = recorded.get(row["id"])
        doing = row.get("doing") or ""
        # Recently Landed already carries this work under its own record.
        landed_here = bool(url) and url in landed_links
        cut = doing.endswith("…")
        report = REPORT_NOTE.match(doing[:-1] if cut else doing)
        # A recorded PR alone does not establish that it is ready for review:
        # the note must name that PR and report its delivery as ready.
        ready = state == "done" and (READY.match(doing) or bool(
            report and report[1] == url
            and any(report[2].startswith(shape) or (cut and shape.startswith(report[2]))
                    for shape in REPORTS)))
        if url and ready and not landed_here:
            if row["id"] not in decision_ids and url not in call_links:
                calls.append(linked(f"Review {name}", url))
                call_links.add(url)
        elif state in status and not (state == "done" and landed_here):
            progress = status[state]
            if state == "working" and doing.startswith(("validating", "ci running")):
                progress = "Running checks"
            underway.append(linked(f"{name} · {progress}", url))

    for row in actions:
        url = row.get("url")
        if (row["owner"], row["task"]) not in decision_keys and url not in call_links:
            calls.append(linked("Contribution awaiting your input", url))
            if url:
                call_links.add(url)

    coverage = []
    if calls or contributions.get("known") or not contributions.get("proven_clear"):
        checked, known = contributions.get("checked"), contributions.get("known")
        coverage.append(f"Contributions checked: {checked} of {known}" if checked is not None
                        and known is not None else "Contribution coverage unavailable")
    for key, description in (("captain_omitted", "Additional items for you"),
                             ("unmeasured_homes", "Teams with no coverage"),
                             ("unmeasured", "Unchecked"), ("unreadable_records", "Unreadable"),
                             ("stale_verdicts", "Reviews out of date"), ("missing_verdicts", "Without a review")):
        if contributions.get(key):
            coverage.append(f"{description}: {contributions[key]}")

    charted = []
    for row in gates:
        if row["id"] == "(main-inventory)":
            charted.append("Some work records need repair. Current work may be missing.")
            continue
        if row["id"] == "(return-catchup)":
            charted.append("The return check is still in progress.")
            continue
        name = title(row.get("title"), "Work item")
        reason = row.get("reason") or ""
        date = WITH_DATE.match(reason)
        age = WITH_AGE.match(reason)
        if row.get("blocked_by") not in (None, "", "-"):
            detail = "Waiting on other work"
        elif date:
            detail = f"Waiting until {date[1]}"
        elif age:
            detail = f"On hold for {age[1]} days"
        else:
            detail = "Waiting"
        charted.append(linked(f"{name} · {detail}", recorded.get(row["id"])))
    for count, message in (
        (sum(row.get("state") == "unknown" for row in homes), "Team status unavailable"),
        (sum(row.get("state") == "externally_held" for row in homes), "Teams waiting on outside work"),
        (len(snapshot.get("secondmate_reconcile", [])), "Teams with work records to reconcile"),
    ):
        if count:
            charted.append(f"{message} ({count})")

    call_section = section("Captain's Call", calls,
                           "Nothing needs your action right now, captain." if contributions.get("proven_clear")
                           else "No decision is recorded, captain.")
    if coverage:
        call_section += "\n\n" + " · ".join(coverage) + "."
    return "\n\n".join((
        call_section,
        section("Recently Landed", [linked(title(row.get("what"), "Completed work"), row.get("artifact"))
                                    for row in landed], "No recent completions are in the current baseline."),
        section("Underway", underway, "Nothing is underway."),
        section("Charted Next", charted, "Nothing is queued."),
    )) + "\n"
