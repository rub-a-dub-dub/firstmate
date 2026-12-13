"""Render the Slack canvas adapted from the Bearings chat-response contract.

Running Workers precedes the four digest sections in their original order.
The coverage line keeps the checked/known total alone, without its per-actor
contribution counts, and labels use the snapshot's whole titles.
"""

import re


# Canvas labels come from task titles and recorded dispatch settings. Never
# render the free-form status, decision reason, verdict, or local path verbatim.
PRIVATE_TEXT = re.compile(
    r"(?i)\b(?:https?://\S+|(?:xox[a-z]|xapp|sk|gh[pousr]|github_pat)[-_][\w-]+"
    r"|(?:password|passphrase|token|secret|api[_ -]?key|authorization)\s*[:=]\s*.*"
    r"|bearer\s+\S+)|(?:~/|/(?=Users/|home/|var/|tmp/))\S+"
)
LINK = re.compile(r"https://[A-Za-z0-9.-]+(?::[0-9]+)?/[A-Za-z0-9_./%~@+:-]+")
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

    def title(value, fallback, ident):
        value = " ".join((value or "").split())
        # A row's own id is never a label, but another row's - its home's
        # included - is not its secret.
        ident = str(ident or "")
        own = [part for part in (ident, ident.rpartition("/")[2]) if part]
        if value and value.endswith("…") and any(part.startswith(value[:-1]) for part in own):
            return fallback
        value = PRIVATE_TEXT.sub("[private]", value)
        if own:
            value = re.sub(r"(?<![\w-])(?:" + "|".join(map(re.escape, own)) + r")(?![\w-])",
                           "", value, flags=re.IGNORECASE)
        value = " ".join(value.split()).strip(" /:-")
        # Preserve literal labels without allowing links, mentions, or formatting.
        return re.sub(r"([\\`*_\[\]<>@!~&#:])", r"\\\1", value) if value else fallback

    def tier_label(value):
        label = title(value, "", "")
        return f"Tier {label}" if label else "untiered"

    tier_counts = {}
    for row in snapshot.get("worker_tiers", []):
        label = tier_label(row["tier"])
        tier_counts[label] = tier_counts.get(label, 0) + row["count"]
    order = sorted(tier_counts, key=lambda tier: (-tier_counts[tier], tier))
    worker_rows = []
    for row in snapshot.get("workers", []):
        ident = row["id"]
        tier = tier_label(row.get("tier"))
        name = title(row.get("title"), "Work item", ident)
        model = title(row.get("model"), "default", ident)
        harness = title(row.get("harness"), "", ident)
        if model == "default":
            model = f"{harness} default model" if harness else "default model"
        effort = title(row.get("effort"), "default", ident)
        worker_rows.append((order.index(tier), f"- {name} · {tier} · {model} · {effort} effort"))
    workers = "No workers running"
    if worker_rows:
        counts = " · ".join(f"{tier}: {tier_counts[tier]}" for tier in order)
        worker_rows.sort(key=lambda row: row[0])
        workers = counts + "\n\n" + "\n".join(row for _, row in worker_rows)

    decision_keys = {(row["owner"], row.get("key")) for row in decisions}
    decision_ids = {row["id"] for row in decisions}
    action_links = {(row["owner"], row["task"]): row.get("url") for row in actions}
    calls = []
    call_links = set()
    for row in decisions:
        url = recorded.get(row["id"]) or action_links.get((row["owner"], row.get("key")))
        calls.append(linked(title(row.get("title"), "Decision awaiting your input", row["id"]), url))
        if url:
            call_links.add(url)
    landed_links = {row.get("artifact") for row in landed}

    underway = []
    status = {"working": "In progress", "paused": "Waiting", "parked": "Waiting",
              "blocked": "Blocked", "failed": "Needs attention", "done": "Complete",
              "unknown": "Status unavailable"}
    for row in current:
        name = title(row.get("name"), "Work item", row["id"])
        state = row.get("state")
        url = recorded.get(row["id"])
        doing = row.get("doing") or ""
        # Recently Landed already carries this work under its own record.
        landed_here = bool(url) and url in landed_links
        # The snapshot judges the delivery on the complete status note; the
        # bounded text here cannot tell a green PR from a failing one.
        merged = row.get("merged") is True
        if state == "done" and row.get("ready") is True and not merged and not landed_here:
            if row["id"] not in decision_ids and url not in call_links:
                calls.append(linked(f"Review {name}", url) if url
                             else f"{name} · Ready for your review")
                if url:
                    call_links.add(url)
        elif state in status and not (state == "done" and landed_here):
            progress = status[state]
            if state == "working" and doing.startswith(("validating", "ci running")):
                progress = "Running checks"
            elif state == "done" and merged:
                progress = "Merged"
            elif state == "done" and url:
                progress = "PR recorded"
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
        name = title(row.get("title"), "Work item", row["id"])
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
        f"## Running Workers\n\n{workers}",
        call_section,
        section("Recently Landed",
                [linked(title(row.get("what"), "Completed work", row.get("id")), row.get("artifact"))
                 for row in landed], "No recent completions are in the current baseline."),
        section("Underway", underway, "Nothing is underway."),
        section("Charted Next", charted, "Nothing is queued."),
    )) + "\n"
