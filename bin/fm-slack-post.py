#!/usr/bin/env python3
"""Firstmate's outbound Slack helper, dispatched by bin/fm-slack.sh.

post reply <n> [--covers <m>[,<k>...]] [--notice] | post update task:<id>|decision:<id> [--from <n>]
    Read Markdown on stdin and persist a job before contacting the paired DM.
    Replies stay in the saved message's parent thread. --covers posts one
    copy per distinct parent thread and links the confirmed copies. A task or decision
    starts a thread if unbound and remembers its root. --from <n> binds an
    unbound key to collected message <n>'s thread, never refuses a bound one,
    and counts an update posted into that thread as answering <n>.
    --suggest-reply TEXT and --confirm-reply TEXT add suggested replies to
    the last part. Use the latter for wording that moves money: it asks the
    owner to confirm. Cross-thread copies carry buttons only in the primary
    thread. A saved click replaces all options with the selected reply; the
    session collecting it turns that line into a checked acknowledgement,
    and a refusal restores the options.
    --notice leaves reactions to the listener for an unhandled message.
react <n> eyes|check|warning
    React to the original message, not its parent. A successful reply adds
    check after its last part unless --notice leaves reactions to the
    listener, which requests warning for a refused record. A confirmed check
    clears the bot's eyes and warning on a best-effort basis, and a warning
    clears the eyes of a turn the bridge took but did not run. A standalone
    check answers the message only if it was already collected when the check
    was requested.
slash-root <generation> <dm>
    Private listener entry point. Post a literal slash invocation, or the
    listener's notice about one whose receipt it lost, from stdin to the
    paired DM, and print its confirmed root timestamp. Do not retry an
    unconfirmed post: the listener requires a receipt to admit the turn.
skydive-box <n>
    Private listener entry point. Show the owner other text found in
    Skydive's box, with the two choices about it, in saved !skydive message
    <n>'s thread. The text comes as JSON on stdin and is posted once, as plain
    text. It is never queued, because a queued job would keep it on disk.
skydive-stop <n>
    Private fm-screen.sh entry point. Post the literal text on stdin in saved
    message <n>'s thread with the Continue button of the stop that the Skydive
    watch saved for <n>. It is posted once and never queued. Only the owner's
    click on that button, which the listener handles, sends anything.
picture <n> --check | picture <n> [--close-up PATH] [--taken EPOCH] --image PATH...
picture-last <n> --into DIR | picture-access
    Private fm-screen.sh entry points. Reply to a collected owner DM with the
    literal text on stdin and 1 to 20 PNG files, in one message. If Slack does
    not take the pictures, post the text through the ordinary outbox with the
    reason, and exit 3. If Slack may have shared them without confirming it,
    post only a short note saying so, and exit 4.
    --close-up adds one more picture, shown first. --taken records the file
    IDs of the --image pictures in state/slack/pictures.json for that thread,
    or that the picture was refused or not confirmed, so an older one is not used for it.
    --check validates the DM without contacting Slack.
    picture-last downloads the pictures last recorded for that DM's thread, or
    else the newest recorded in the paired DM, when taken within the hour, as
    DIR/display-<k>.png and prints when they were taken. Exit 3: there are none, or Slack did not give them back, with
    a reason fit for the owner on stdout.
    picture-access exits 0 when the bot credential has files:write and 3 when
    it does not.
ask open <hold|review|decision|credential|blocker>:<occurrence>
    (--slack-thread <root-ts> [--already-posted] | --top-level)
ask close <hold|review|decision|credential|blocker>:<occurrence>
ask retire <hold|review|decision|credential|blocker>:<occurrence> <YYYY-MM-DD>
    [--title <text>]
    Open reads owner-facing Markdown on stdin and schedules one DM per
    occurrence. It states where that DM belongs: --slack-thread with the
    paired DM thread's root posts a reply there, and --top-level starts a new
    message. There is no default, so a question the owner already has in a
    thread is never duplicated by omission.
    --already-posted binds a question already asked in that thread without
    reading stdin or posting; it also cancels a pending copy. Close cancels
    a pending ask or marks the sent ask answered without sending a DM. A closed
    occurrence cannot reopen, while a given-up occurrence is named by status
    so it can be opened again. Retire postpones a superseded ask to the given
    date: a DM already sent for it gets one short reply in its thread, naming
    the decision when --title gives its owner-facing title so a thread holding
    several asks stays legible, a pending one is cancelled unsent, and the
    record is dropped either way, so
    the same occurrence can be opened afresh. Replies in the retired thread no
    longer carry the ask. Retire tolerates an absent record, so a retry
    converges. Every operation is quiet while switched off.
mirror on|off
    Copy subsequent completed terminal turns from the host dialog mirror.
drain
    Private listener entry point. Retry pending jobs and sample completed
    terminal turns without holding up Socket Mode intake. If a Bearings
    check is due, start a bounded one-shot in parallel with posting. Messages
    recorded by bin/fm-routines.sh join the outbox here, once each and in
    order, in one thread per run.
sweep-asks
    Private listener/switch entry point. Remove local ask records after 30 days.
bearings
    Private drain entry point. Coalesce status changes, including a change to
    the bundled skill files, with a five-minute floor and check periodically
    as a 30-minute backstop. A home with config/routines.json also gets a
    Routines part, refreshed when a routine changes state. The canvas is named
    Firstmate. One made under its earlier name, Bearings, is renamed in place
    once; a refused rename is named by status and tried again at the next
    check, and never holds back the content.
    Create the paired DM's canvas once
    and replace its body only when its rendered content (including the
    Firstmate command reference) differs from the last confirmed write.
    Replacing an existing body first publishes one placeholder paragraph, so
    no section of the previous revision survives the new Markdown; when only
    that placeholder lands, the next check republishes without waiting out
    the cadence.
    The home-local receipt keeps only the pairing IDs, canvas ID, digest,
    cadence, create generation and diagnostic in state/slack/bearings.json.
    The canvas Slack created is kept and reused wherever Slack attached it, and
    replaced only by an enable past the one that made it that still finds none
    there; a canvas Firstmate did not create is left alone. A missing scope, no
    canvas Slack will name there, or a canvas that is not Firstmate's suspends
    the check until the next enable generation and is named by status. A check
    whose content is unchanged confirms the canvas still resolves, and one that
    no longer does is dropped so the same check makes a new one.
status
    Private read-only diagnostic, safe to poll while the bridge is off. Print
    "posting failing: <error>" when a job was last given up, and any current
    canvas failure.
context-sample [--epoch <mark>] <home> [-- command [args...]] | context-reset <home>
    Private entry points for fm-claude-context.sh. Record the status-line
    sample or reset its thresholds after compaction. The listener moves
    crossed thresholds into the existing outbox on its next drain. A sample
    carries the compaction mark its wrapper read on entry, and is dropped when
    a compaction has replaced that mark while the sample was in flight.

The private spool and thread map are changed under one lock. Each accepted
part advances its job on disk. An ambiguous response may repeat a post on
retry. A job is given up at once on a credential or channel refusal, and after
a bounded number of attempts that made no progress; every retry waits out a
floor, so that bound spans elapsed time rather than sweep cadence, and an
accepted part resets it. Throttling only defers a job, to the point Slack
named or that floor, without waiting under the lock. The helper never reads
messages back from Slack. Jobs from a previous enable generation are
discarded. The shared outbox log records attempts and jobs given up, without
message bodies or credentials.
FM_SLACK_TEST_API switches transport to an exact loopback HTTP origin with a
synthetic bot credential. It also allows a fixture snapshot from
FM_SLACK_TEST_BEARINGS_SNAPSHOT and skill files in FM_SLACK_TEST_SKILLS.
"""

import argparse
from contextlib import suppress
import fcntl
from hashlib import sha256
import importlib.util
from http.client import HTTPException
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener
from uuid import uuid4

# Even a disabled invocation must leave the checkout untouched.
sys.dont_write_bytecode = True
from fm_slack_bearings import render as render_bearings
from fm_skydive_typing import continue_blocks, last_stop, question_blocks, typing_on
from fm_slack_commands import command_files as bundled_command_files
from fm_slack_commands import render as render_commands
from fm_slack_format import LIMIT, escape, render, split_at_breaks
import fm_routines


TIMESTAMP = re.compile(r"[0-9]+\.[0-9]+")
ASK_THREAD = re.compile(r"[1-9][0-9]{0,11}\.[0-9]{6}")
ASK_KEY = re.compile(r"(?:hold|review|decision|credential|blocker):[A-Za-z0-9][A-Za-z0-9._:/-]{0,239}")
ASK_DATE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")
ASK_RETENTION = 30 * 24 * 60 * 60
PAIRING_FIELDS = {
    "SLACK_WORKSPACE_ID": r"T[A-Z0-9]+",
    "SLACK_APP_ID": r"A[A-Z0-9]+",
    "SLACK_OWNER_USER_ID": r"[UW][A-Z0-9]+",
    "SLACK_DM_CHANNEL_ID": r"D[A-Z0-9]+",
}
REACTIONS = {"eyes": "eyes", "check": "white_check_mark", "warning": "warning"}
SUPERSEDED = {"check": ("eyes", "warning"), "warning": ("eyes",)}
# A refusal no retry can clear: the credential, the app, or the DM is gone.
TERMINAL_ERRORS = {"invalid_auth", "token_revoked", "account_inactive",
                   "channel_not_found", "not_in_channel", "is_archived"}
RETRY_LIMIT = 10
RETRY_FLOOR = 30
SUGGESTION_LIMIT = 25
BLOCK_LIMIT = 3000
BEARINGS_INTERVAL = 30 * 60
CONTEXT_WATERMARKS = [90, 95, 98, 99]
BEARINGS_DEBOUNCE = 5 * 60
BEARINGS_ERRORS = {
    "missing_scope": "add the canvases:write, im:read and files:read bot scopes, reinstall the"
                     " Slack app, and enable the bridge again",
    "not_attached": "Slack reports no canvas on the paired DM and would not make one;"
                    " enable the bridge again to retry",
    "not_ours": "the canvas on the paired DM is not Firstmate's and is left alone; remove"
                " that canvas from the direct message, then enable the bridge again",
    "snapshot_unavailable": "could not read current Bearings",
    "check_failed": "Slack did not confirm that the canvas is still there; its content had not changed",
    "lookup_failed": "Slack did not confirm which canvas the paired DM carries",
    "create_failed": "Slack did not confirm the new canvas",
    "update_failed": "Slack did not confirm the canvas update",
}
# The call that failed decides which of those errors status reports.
CANVAS_STEPS = {"files.info": "check_failed", "conversations.info": "lookup_failed",
                "conversations.canvases.create": "create_failed", "canvases.edit": "update_failed"}
# Only a fresh enable can clear these, so they wait for the owner's next one.
BEARINGS_ENABLE_ERRORS = {"missing_scope", "not_attached", "not_ours"}
# A canvas that no longer resolves is dropped so the next check makes a new one.
CANVAS_GONE_ERRORS = {"canvas_not_found", "file_not_found", "file_deleted"}
CANVAS_TITLE = "Firstmate"
CANVAS_PENDING = "Firstmate will appear here."
FILE_ID = re.compile(r"F[A-Z0-9]+")
PICTURE_LIMIT = 20
PICTURE_AGE = 60 * 60
PNG = b"\x89PNG\r\n\x1a\n"
UNKNOWN_OUTCOMES = {"unconfirmed_response", "invalid_response", "api_refused",
                    "internal_error", "fatal_error"}
ERROR_CODE_LIMIT = 80
CANVAS_ID = re.compile(r"F[A-Z0-9]+")
# Slack refuses a second channel canvas while the DM already carries one.
CANVAS_EXISTS_ERRORS = {"channel_canvas_already_exists", "free_team_canvas_tab_already_exists"}


class Refusal(Exception):
    """A local precondition refused the operation."""

    code = "refused_locally"


class CredentialUnavailable(Refusal):
    """Keychain did not supply the bot token, so nothing was sent."""

    code = "credential_unavailable"


class DeliveryError(Exception):
    """Slack did not confirm the operation. The job remains queued."""

    def __init__(self, reason, retry_after=0, code=None):
        super().__init__(reason)
        self.code = code or reason
        self.retry_after = retry_after
        self.queued = True


class UnknownOutcome(DeliveryError):
    """Slack may have completed the operation without confirming it."""


def unconfirmed(error):
    """Whether Slack may have done it anyway."""
    return str(error) in UNKNOWN_OUTCOMES or re.fullmatch(r"http_[^4].*", str(error)) is not None


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def read_json(path, default=None):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        if default is not None:
            return default
        raise


def retry_delay(headers):
    value = (headers.get("Retry-After") or "").strip() if headers else ""
    return int(value) if re.fullmatch(r"[0-9]{1,5}", value) else 0


def replace_json(path, value):
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                     prefix=f".{path.name}.", delete=False) as stream:
        temp = Path(stream.name)
        try:
            json.dump(value, stream, ensure_ascii=False)
            stream.write("\n")
            stream.close()
            temp.replace(path)
        finally:
            temp.unlink(missing_ok=True)


def context_watermark(mark):
    return type(mark) is int and 1 <= mark <= 100


def plain_text(text):
    return {"type": "plain_text", "text": text}


def offer_ack(offer):
    return f"✅ {offer['suggestions'][offer['used']][0]} — sent by you"


def suggestion_blocks(offer_id, offer):
    blocks = [{"type": "section", "text": {"type": "mrkdwn", "text": offer["text"], "verbatim": True}}]
    if offer.get("copy_note"):
        blocks.append({"type": "context", "elements": [{"type": "mrkdwn", "text": offer["copy_note"]}]})
    used = offer["used"]
    if used is not None:
        # One click spends the whole offer, so no button survives it.
        return [*blocks, {"type": "context", "elements": [plain_text(offer_ack(offer))]}]
    if "clicked" in offer:
        choice = offer["suggestions"][offer["clicked"][1]][0]
        return [*blocks, {"type": "context", "elements": [plain_text(f"{choice} — clicked")]}]
    buttons = []
    for index, (text, confirmed) in enumerate(offer["suggestions"]):
        button = {"type": "button", "text": plain_text(text), "action_id": f"fm_suggest_reply_{index}",
                  "value": f"{offer_id}:{index}"}
        if confirmed:
            button["confirm"] = {
                "title": plain_text("Are you sure?"), "text": plain_text(text),
                "confirm": plain_text("Send reply"), "deny": plain_text("Cancel"),
            }
        buttons.append(button)
    blocks.append({"type": "actions", "block_id": uuid4().hex, "elements": buttons})
    return blocks


def offer_update(offer_id, offer):
    text = offer["text"]
    if offer.get("copy_note"):
        text += "\n\n" + offer["copy_note"]
    return {"text": text, "blocks": suggestion_blocks(offer_id, offer)}


class Slack:
    def __init__(self, home):
        self.home = home
        self.state = home / "state" / "slack"
        self.config = home / "config"
        self.pending = self.state / "pending-posts"
        self.offers = self.state / "suggested-replies"
        self.asks = self.state / "asks"
        self.threads = self.state / "threads.json"
        self.mirror = self.state / "mirror"
        self.bearings_record = self.state / "bearings.json"
        self.context = self.state / "claude-context.json"
        self.epoch = self.state / "claude-context.epoch"
        self.token = None
        self.scopes = None

    def enabled(self):
        return (self.config / "slack-bridge.enabled").is_file()

    def generation(self):
        if not self.enabled():
            raise Refusal("Slack bridge is off")
        value = (self.state / "generation").read_text(encoding="utf-8").strip()
        if not re.fullmatch(r"[1-9][0-9]*", value):
            raise Refusal("Slack enable generation is invalid")
        return int(value)

    def pairing(self):
        fields = {}
        path = self.config / "slack-bridge.env"
        for line in path.read_text(encoding="utf-8").splitlines():
            key, _, value = line.strip().partition("=")
            if key in PAIRING_FIELDS:
                if key in fields or not re.fullmatch(PAIRING_FIELDS[key], value.strip("'\"")):
                    raise Refusal("Slack pairing is invalid")
                fields[key] = value.strip("'\"")
        if fields.keys() != PAIRING_FIELDS.keys():
            raise Refusal("Slack pairing is incomplete")
        return fields

    def message(self, n, generation, pairing):
        record = read_json(self.state / "inbox" / f"{n}.json")
        if (record.get("n") != n or record.get("generation") != generation
                or record.get("channel") != pairing["SLACK_DM_CHANNEL_ID"]
                or record.get("user") != pairing["SLACK_OWNER_USER_ID"]
                or record.get("state") not in {"saved", "read", "refused"}):
            raise Refusal("saved message does not match the active Slack pairing")
        ts = record.get("reaction_ts", record.get("slack_ts")) or ""
        parent = record.get("thread_ts") or ts
        if not isinstance(ts, str) or not isinstance(parent, str):
            raise Refusal("saved message timestamps are invalid")
        if not TIMESTAMP.fullmatch(ts) or not TIMESTAMP.fullmatch(parent):
            raise Refusal("saved message timestamps are invalid")
        return record["state"], ts, parent

    def bind(self, target, parent):
        bindings = read_json(self.threads, {})
        if target not in bindings:
            bindings[target] = parent
            replace_json(self.threads, bindings)
        elif bindings[target] != parent:
            raise Refusal("Slack thread binding changed")

    def slash_root(self, generation, channel, text):
        if channel != self.pairing()["SLACK_DM_CHANNEL_ID"]:
            raise Refusal("Slack slash command does not match the paired DM")
        payload = {"channel": channel, "text": escape(text), "mrkdwn": False,
                   "unfurl_links": False, "unfurl_media": False, "link_names": False}
        # One-shot root, never a reply: the log's reply_to stays empty.
        job = {"generation": generation, "channel": channel, "target": "slash-root",
               "sent": 0, "parts": [payload["text"]]}
        print(self.attempt("post", payload, job, None))

    def skydive_box(self, n, line, found):
        token = read_json(self.state / "inbox" / f"{n}.json")["skydive"]["box"]["token"]
        # Notifications show only this line, so the text stays inside its plain block.
        self.post_once(n, line, question_blocks(n, token, line, found))

    def skydive_stop(self, n, text):
        with last_stop(self.state) as stop:
            if stop.get("dm") != n or stop["generation"] != self.generation() or "used" in stop:
                raise Refusal("that message has no stop to continue from")
            token = stop["token"]
        self.post_once(n, text, continue_blocks(token, text))

    def post_once(self, n, line, blocks):
        generation, pairing = self.generation(), self.pairing()
        _, _, parent = self.message(n, generation, pairing)
        payload = {"channel": pairing["SLACK_DM_CHANNEL_ID"], "thread_ts": parent, "text": escape(line),
                   "blocks": blocks, "mrkdwn": False,
                   "unfurl_links": False, "unfurl_media": False, "link_names": False}
        job = {"generation": generation, "pairing": pairing, "channel": payload["channel"],
               "target": f"msg:{n}", "sent": 0, "parts": [payload["text"]]}
        try:
            self.attempt("post", payload, job, parent)
        except DeliveryError as error:
            error.queued = False
            raise

    def submit(self, args):
        generation = self.generation()
        pairing = self.pairing()
        job = {
            "generation": generation, "channel": pairing["SLACK_DM_CHANNEL_ID"],
            "target": args.target, "thread_ts": None, "parts": [], "sent": 0,
            "reaction": None, "reaction_ts": None,
        }
        if args.command == "post":
            body = sys.stdin.read()
            # An offer carries its part as a section block, which Slack caps at 3,000.
            job["parts"] = render(body, limit=BLOCK_LIMIT) if args.suggestions else render(body)
            if not job["parts"]:
                raise Refusal("Slack post text is empty")
            if args.suggestions:
                job.update(offer_id=uuid4().hex, pairing=pairing, suggestions=args.suggestions)
        if args.message is not None:
            state, ts, parent = self.message(args.message, job["generation"], pairing)
            job["thread_ts"] = parent
            job["reaction_ts"] = ts
            if args.command == "react":
                job["reaction"] = args.reaction
                job["checked_after_read"] = args.reaction == "check" and state == "read"
            elif not args.notice:
                job["reaction"] = "check"
            if args.covers:
                groups = {}
                for number in dict.fromkeys([args.message, *args.covers]):
                    covered_state, covered_ts, covered_parent = self.message(number, generation, pairing)
                    if covered_state != "read":
                        raise Refusal("a covered Slack message must be collected with read first")
                    groups.setdefault(covered_parent, {}).setdefault(covered_ts, number)
                job["covered_ts"] = list(groups[parent])[1:]
                if len(groups) > 1:
                    copies = []
                    for thread, timestamps in groups.items():
                        first, *covered = timestamps
                        copy = dict(job, thread_ts=thread, target=f"msg:{timestamps[first]}",
                                    reaction_ts=first, covered_ts=covered, answers=list(timestamps),
                                    pairing=pairing)
                        if thread != parent:
                            # A single actionable offer prevents duplicate approvals across copies.
                            copy.pop("offer_id", None)
                            copy.pop("suggestions", None)
                        copies.append(copy)
                    job["copies"] = copies
                    job["pairing"] = pairing
                    job["covered_ts"] = [stamp for copy in copies for stamp in copy["answers"] if stamp != ts]
            if state != "refused":
                job["answers"] = [ts, *job.get("covered_ts", [])]
        if args.origin is not None:
            bound = read_json(self.threads, {})
            if args.target not in bound:
                state, origin_ts, parent = self.message(args.origin, job["generation"], pairing)
                if state != "read":
                    raise Refusal("a Slack task origin must be a collected message")
                self.bind(args.target, parent)
                job["answers"] = [origin_ts]
            else:
                # An already bound key posts whatever became of the origin
                # record, so a stale one only loses the answered attribution.
                with suppress(Refusal, OSError, ValueError):
                    state, origin_ts, parent = self.message(args.origin, job["generation"], pairing)
                    if state == "read" and parent == bound[args.target]:
                        job["answers"] = [origin_ts]
        path = self.pending / f"{time.time_ns():024d}-{uuid4().hex}.json"
        replace_json(path, job)
        try:
            self.deliver(path, job)
        except DeliveryError as error:
            self.defer(path, job, error)
            raise

    def api(self, method, payload, job, *, get=False):
        # Slack ignores a JSON body on its read methods, such as files.info and
        # conversations.info. Those need get=True.
        if self.generation() != job["generation"]:
            raise Refusal("Slack enable generation changed")
        if "pairing" in job and self.pairing() != job["pairing"]:
            raise Refusal("Slack pairing changed")
        if job.get("mirror") and read_json(self.mirror, {}).get("id") != job["mirror"]:
            raise Refusal("Slack mirror is off or was toggled")
        fixture = os.environ.get("FM_SLACK_TEST_API")
        origin = "https://slack.com"
        if fixture:
            if not re.fullmatch(r"http://127\.0\.0\.1:[1-9][0-9]{0,4}", fixture):
                raise Refusal("Slack fixture API must be a loopback HTTP origin")
            origin = fixture
            self.token = "xoxb-fixture"
        elif self.token is None:
            try:
                secret = subprocess.run(
                    ["security", "find-generic-password", "-s", "firstmate-slack",
                     "-a", "bot-token", "-w"], capture_output=True, text=True,
                    check=False, timeout=5,
                )
            except (OSError, subprocess.SubprocessError):
                raise CredentialUnavailable("Slack bot credential unavailable in Keychain") from None
            if secret.returncode or not re.fullmatch(r"xoxb-[A-Za-z0-9-]+", secret.stdout.strip()):
                raise CredentialUnavailable("Slack bot credential unavailable in Keychain")
            self.token = secret.stdout.strip()
        url = f"{origin}/api/{method}"
        request = Request(
            f"{url}?{urlencode(payload)}" if get else url,
            None if get else json.dumps(payload).encode("utf-8"),
            {"Content-Type": "application/json; charset=utf-8",
             "Authorization": f"Bearer {self.token}"},
        )
        # Keychain retrieval can wait. Recheck at the actual outbound boundary.
        if self.generation() != job["generation"]:
            raise Refusal("Slack enable generation changed")
        if "pairing" in job and self.pairing() != job["pairing"]:
            raise Refusal("Slack pairing changed")
        try:
            with build_opener(ProxyHandler({}), NoRedirect()).open(request, timeout=10) as response:
                self.scopes = response.headers.get("X-OAuth-Scopes")
                result = json.load(response)
        except HTTPError as error:
            raise DeliveryError(f"http_{error.code}", retry_delay(error.headers)) from None
        except (URLError, HTTPException, OSError, ValueError) as error:
            timed_out = isinstance(getattr(error, "reason", error), TimeoutError)
            raise DeliveryError("unconfirmed_response", code="timeout" if timed_out else None) from None
        if not isinstance(result, dict):
            raise DeliveryError("invalid_response")
        if result.get("ok") is True:
            return result
        error = result.get("error")
        if method == "reactions.add" and error == "already_reacted":
            return {}
        safe = isinstance(error, str) and re.fullmatch(rf"[a-z_]{{1,{ERROR_CODE_LIMIT}}}", error)
        raise DeliveryError(error if safe else "api_refused")

    def picture_access(self):
        self.api("auth.test", {}, {"generation": self.generation()})
        if self.scopes is None:
            raise DeliveryError("scopes_unavailable")
        return "files:write" in re.split(r"[,\s]+", self.scopes)

    def picture_job(self, n):
        generation, pairing = self.generation(), self.pairing()
        state, ts, parent = self.message(n, generation, pairing)
        if state != "read":
            raise Refusal("the Slack message must be collected with read first")
        return {"generation": generation, "pairing": pairing, "channel": pairing["SLACK_DM_CHANNEL_ID"],
                "target": f"msg:{n}", "thread_ts": parent, "parts": [], "sent": 0, "plain": True,
                "reaction": "check", "reaction_ts": ts, "answers": [ts]}

    def upload(self, path, job):
        """Slack's first two upload steps. Nothing is shared until completion."""
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
            data = stream.read()
        if not data.startswith(PNG):
            raise Refusal("only PNG pictures can be posted")
        slot = self.api("files.getUploadURLExternal", {"filename": path.name, "length": len(data)},
                        job, get=True)
        url, file_id = slot.get("upload_url"), slot.get("file_id")
        fixture = os.environ.get("FM_SLACK_TEST_API")
        origin = re.escape(fixture) if fixture else r"https://files\.slack\.com"
        if (not isinstance(url, str) or not re.fullmatch(origin + r"/[!-~]+", url)
                or not isinstance(file_id, str) or not FILE_ID.fullmatch(file_id)):
            raise DeliveryError("invalid_upload_receipt")
        # The one-use URL is the credential here; the bot token is not sent.
        request = Request(url, data, {"Content-Type": "application/octet-stream"})
        try:
            with build_opener(ProxyHandler({}), NoRedirect()).open(request, timeout=60) as response:
                response.read()
        except HTTPError as error:
            raise DeliveryError(f"http_{error.code}") from None
        except (URLError, HTTPException, OSError):
            raise DeliveryError("unconfirmed_upload") from None
        return {"id": file_id, "title": path.stem.replace("-", " ").capitalize()}

    def share_pictures(self, images, text, job):
        files = [self.upload(path, job) for path in images]
        # plain_text keeps words read off the screen from becoming Slack
        # formatting, links or mentions; initial_comment would format them.
        try:
            result = self.api("files.completeUploadExternal", {
                "files": files, "channel_id": job["channel"], "thread_ts": job["thread_ts"],
                "blocks": json.dumps([{"type": "section", "text": {**plain_text(text), "emoji": False}}]),
            }, job)
        except DeliveryError as error:
            if unconfirmed(error):
                raise UnknownOutcome(str(error)) from None
            raise
        shared = result.get("files")
        if (not isinstance(shared, list) or not all(isinstance(item, dict) for item in shared)
                or {item.get("id") for item in shared} != {item["id"] for item in files}):
            raise UnknownOutcome("invalid_upload_receipt")
        return [item["id"] for item in files]

    def last_pictures(self, n, folder):
        """(when taken, None), or (None, why not) without an owner-visible effect."""
        job = self.picture_job(n)
        known = {thread: last for thread, last in read_json(self.state / "pictures.json", {}).items()
                 if last["generation"] == job["generation"] and last["channel"] == job["channel"]
                 and 0 <= time.time() - last["taken"] < PICTURE_AGE}
        last = known.get(job["thread_ts"])
        if not last or not last["files"]:
            last = max(known.values(), key=lambda item: (item["taken"], not item["files"]), default=None)
        if not last:
            return None, "there is no picture from the last hour in this DM"
        if not last["files"]:
            return None, "the last picture may not have reached Slack"
        # The listener owns fetching a Slack image.
        spec = importlib.util.spec_from_file_location("listener", Path(__file__).with_name("fm-slack-listen.py"))
        listener = importlib.util.module_from_spec(spec)
        sys.modules["listener"] = listener
        spec.loader.exec_module(listener)
        fixture = os.environ.get("FM_SLACK_TEST_API")
        if fixture:
            listener.slack_file_url = lambda url: url.startswith(fixture + "/")
        try:
            for index, file_id in enumerate(last["files"], 1):
                found = self.api("files.info", {"file": file_id}, job, get=True).get("file") or {}
                path = folder / f"display-{index}.png"
                listener.Slack(None, self.token).download_image(found.get("url_private_download") or "", path)
                if not path.read_bytes().startswith(PNG):
                    return None, "Slack returned something else for the last picture"
        except DeliveryError as error:
            return None, f"Slack did not give the last picture back ({error})"
        except listener.ImageRefused as error:
            return None, f"Slack did not give the last picture back ({error})"
        return last["taken"], None

    def remember_pictures(self, job, files, taken):
        path = self.state / "pictures.json"
        try:
            known = read_json(path, {})
        except ValueError:
            known = {}
        kept = {thread: last for thread, last in known.items()
                if time.time() - last["taken"] < PICTURE_AGE}
        kept[job["thread_ts"]] = {"generation": job["generation"], "channel": job["channel"],
                                  "taken": taken, "files": files}
        replace_json(path, kept)

    def picture(self, n, images, close_up=None, taken=None):
        text = sys.stdin.read().strip()
        if not text or len(text) > BLOCK_LIMIT:
            raise Refusal("picture text must be 1 to 3000 characters")
        # Uploads can be slow, so they never hold the posting lock.
        job = self.picture_job(n)
        failure, code, shared = None, 0, []
        try:
            shared = self.share_pictures([*([close_up] if close_up else []), *images], text, job)
        except UnknownOutcome as error:
            failure, code = str(error), 4
            text = ("Slack did not confirm the picture and its description. They may already be in this"
                    " thread. If they are not, ask me again.")
        except DeliveryError as error:
            failure, code = str(error), 3
            reason = ("The Firstmate Slack app needs the files:write scope and a reinstall."
                      if failure == "missing_scope" else f"Slack did not accept it ({failure}).")
            text += f"\n\nThe picture is not attached. {reason}"
        if taken is not None:
            job["pictures"] = shared[-len(images):], taken
        if failure:
            job["parts"] = list(split_at_breaks(escape(text), LIMIT))
        try:
            self.finish_picture(job, failure)
        except (DeliveryError, Refusal, OSError, ValueError) as error:
            if code == 3 and job["sent"] < len(job["parts"]):
                raise
            print(f"fm-slack-post: follow-up not finished: {error}", file=sys.stderr)
        if failure:
            print(f"fm-slack-post: picture not confirmed: {failure}", file=sys.stderr)
        return code

    def finish_picture(self, job, failure):
        self.pending.mkdir(parents=True, exist_ok=True)
        with (self.state / "posting.lock").open("a", encoding="utf-8") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            if failure:
                self.record({"kind": "picture", "target": job["target"],
                             "time": int(time.time()), "error": failure})
            else:
                # Slack returns no message timestamp for a shared file, so the
                # receipt that marks this DM answered carries the DM's own.
                self.record({"kind": "post", "target": job["target"], "thread_ts": job["thread_ts"],
                             "time": int(time.time()), "reply_to": job["answers"], "ts": job["reaction_ts"]})
            if "pictures" in job:
                self.remember_pictures(job, *job.pop("pictures"))
            path = self.pending / f"{time.time_ns():024d}-{uuid4().hex}.json"
            replace_json(path, job)
            try:
                self.deliver(path, job)
            except DeliveryError as error:
                self.defer(path, job, error)
                raise

    def record(self, log):
        with (self.state / "outbox.jsonl").open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(log) + "\n")

    def attempt(self, kind, payload, job, parent):
        log = {"kind": kind, "target": job["target"], "thread_ts": parent,
               "time": int(time.time())}
        if kind == "reaction":
            log["reaction"] = job["reaction"]
            if job.get("checked_after_read") is True:
                log["checked_after_read"] = True
        else:
            # Only the final part confirms a reply, including messages it covers.
            log["reply_to"] = job.get("answers", []) if job["sent"] + 1 == len(job["parts"]) else []
        try:
            if kind == "post":
                answer = self.api("chat.postMessage", payload, job)
                ts = answer.get("ts")
                if (answer.get("channel") != job["channel"] or not isinstance(ts, str)
                        or not TIMESTAMP.fullmatch(ts)):
                    raise DeliveryError("invalid_post_receipt")
            else:
                self.api("reactions.add", payload, job)
                ts = payload["timestamp"]
            log["ts"] = ts
            return ts
        except DeliveryError as error:
            log["error"] = str(error)
            raise
        finally:
            if "ts" in log or "error" in log:
                self.record(log)

    def deliver(self, path, job):
        if "button_record" in job:
            self.replace_button(path, job)
            return
        if "note_text" in job:
            self.post_note(path, job)
            return
        if "copies" in job:
            self.deliver_copies(path, job)
            return
        self.post_parts(job, lambda: replace_json(path, job))
        if not job["reaction"]:
            if job.get("ask"):
                self.finish_ask(path, job, "sent")
            else:
                path.unlink()
            return
        self.react_to_messages(job, lambda: replace_json(path, job), path.unlink)

    def post_parts(self, job, save):
        parent = job["thread_ts"]
        target = job["target"]
        standalone = job.get("mirror") or job.get("standalone") or job.get("ask")
        if not parent and not standalone:
            parent = read_json(self.threads, {}).get(target)
        if parent is not None and (not isinstance(parent, str) or not TIMESTAMP.fullmatch(parent)):
            raise Refusal("Slack thread binding is invalid")
        for part in job["parts"][job["sent"]:]:
            payload = {"channel": job["channel"], "text": part, "mrkdwn": not job.get("plain"),
                       "unfurl_links": False, "unfurl_media": False, "link_names": False}
            if parent:
                payload["thread_ts"] = parent
            if job.get("offer_id") and job["sent"] == len(job["parts"]) - 1:
                ts = self.post_offer(payload, job, parent)
            else:
                ts = self.attempt("post", payload, job, parent)
            if not parent:
                parent = ts
                if not standalone:
                    self.bind(target, parent)
            job["thread_ts"] = parent
            job["last_ts"] = ts
            job["sent"] += 1
            job["attempts"] = 0
            save()

    def react_to_messages(self, job, save, finish):
        reaction = job["reaction"]
        timestamps = [job["reaction_ts"], *job.get("covered_ts", [])]
        reacted = job.get("reacted", 0)
        superseded = SUPERSEDED.get(reaction, ())
        for index, timestamp in enumerate(timestamps[reacted:], start=reacted + 1):
            payload = {"channel": job["channel"], "timestamp": timestamp, "name": REACTIONS[reaction]}
            self.attempt("reaction", payload, job, job["thread_ts"])
            if superseded:
                self.cancel_pending_reactions(job, timestamp, superseded)
            job["reacted"] = index
            job["attempts"] = 0
            if index == len(timestamps):
                finish()
            else:
                save()
            # Advance the job before best-effort cleanup so only unconfirmed adds are retried.
            for stale in superseded:
                with suppress(DeliveryError, Refusal, OSError, ValueError):
                    self.api("reactions.remove", {**payload, "name": REACTIONS[stale]}, job)

    def deliver_copies(self, path, job):
        def save():
            job["attempts"] = 0
            replace_json(path, job)

        copies = job["copies"]
        failure = None
        for copy in copies:
            try:
                self.post_parts(copy, save)
                if copy["reaction"]:
                    self.react_to_messages(copy, save, save)
            except DeliveryError as error:
                if str(error) == "http_429" or str(error) in TERMINAL_ERRORS:
                    raise
                failure = failure or error
        if any(copy["sent"] < len(copy["parts"]) for copy in copies):
            raise failure
        for copy in copies:
            if "permalink" not in copy:
                result = self.api("chat.getPermalink", {"channel": job["channel"],
                                  "message_ts": copy["last_ts"]}, job, get=True)
                url = result.get("permalink")
                if (result.get("channel") != job["channel"] or not isinstance(url, str)
                        or not re.fullmatch(r"https://[A-Za-z0-9.-]+\.slack\.com/archives/"
                                            rf"{job['channel']}/p{copy['last_ts'].replace('.', '')}"
                                            r"(?:\?[A-Za-z0-9._=&%+-]+)?", url)):
                    raise DeliveryError("invalid_permalink")
                copy["permalink"] = url
                save()
        for copy in copies:
            if copy.get("linked"):
                continue
            links = [f"<{escape(other['permalink'])}|thread {index}>"
                     for index, other in enumerate(copies, 1) if other is not copy]
            note = "Also posted in " + ", ".join(links) + "."
            tail = copy["parts"][-1]
            budget = BLOCK_LIMIT if copy.get("offer_id") else LIMIT
            try:
                if len(tail) + len(note) + 2 > budget:
                    for chunk in list(split_at_breaks(note, LIMIT))[copy.get("noted", 0):]:
                        self.attempt("post", {"channel": job["channel"], "text": chunk,
                                              "mrkdwn": True, "unfurl_links": False,
                                              "unfurl_media": False, "link_names": False,
                                              "thread_ts": copy["thread_ts"]},
                                     copy, copy["thread_ts"])
                        copy["noted"] = copy.get("noted", 0) + 1
                        save()
                else:
                    payload = {"channel": job["channel"], "ts": copy["last_ts"],
                               "text": tail + "\n\n" + note}
                    if copy.get("offer_id"):
                        offer_id = copy["offer_id"]
                        receipt = self.offers / f"{offer_id}.json"
                        offer = read_json(receipt, {})
                        if offer:
                            offer["copy_note"] = note
                            replace_json(receipt, offer)
                            payload.update(offer_update(offer_id, offer))
                    self.api("chat.update", payload, job)
                copy["linked"] = True
                save()
            except DeliveryError as error:
                if str(error) == "http_429" or str(error) in TERMINAL_ERRORS:
                    raise
                failure = failure or error
        if failure:
            raise failure
        path.unlink()

    def post_offer(self, payload, job, parent):
        self.offers.mkdir(exist_ok=True)
        if self.offers.is_symlink():
            raise Refusal("Slack suggested-reply directory is redirected")
        offer_id = job["offer_id"]
        path = self.offers / f"{offer_id}.json"
        receipt = read_json(path, {})
        if receipt:
            # The post was confirmed before the job advanced on disk.
            return receipt["ts"]
        offer = {key: job[key] for key in ("generation", "pairing", "suggestions")}
        offer.update(text=payload["text"], used=None)
        ts = self.attempt("post", {**payload, "blocks": suggestion_blocks(offer_id, offer)}, job, parent)
        replace_json(path, {**offer, "ts": ts, "thread_ts": parent or ts})
        return ts

    def replace_button(self, path, job):
        number = job["button_record"]
        inbox = self.state / "inbox"
        # Never hold the listener's lock across a Slack request.
        fd = os.open(inbox, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH)
            record = read_json(inbox / f"{number}.json", {})
        finally:
            os.close(fd)
        if not record:
            # Retention can reach the record before a failing update clears.
            if time.time() - path.stat().st_mtime > RETRY_FLOOR:
                path.unlink()
            return
        offer_id, index = record["button"]
        receipt = self.offers / f"{offer_id}.json"
        offer = read_json(receipt, {})
        if (not offer or offer["generation"] != job["generation"]
                or offer["pairing"] != job["pairing"] or offer["ts"] != record["reaction_ts"]):
            path.unlink()
            return
        state = record["state"]
        if (state != job.get("button_state", state)
                or (offer["used"] is not None and state != "read")):
            path.unlink()
            return
        if state == "read":
            # Keep the offer spent even if this update has to be retried.
            offer["used"] = index
            offer.pop("clicked", None)
        elif state == "saved":
            offer["clicked"] = [number, index]
        elif offer.get("clicked") == [number, index]:
            # Retain the marker until Slack confirms restoration. A later
            # click can supersede a deferred restore on this same message.
            offer.pop("clicked")
        else:
            path.unlink()
            return
        if state != "refused":
            replace_json(receipt, offer)
        log = {"kind": "button", "target": job["target"], "time": int(time.time())}
        try:
            self.api("chat.update", {"channel": job["channel"], "ts": offer["ts"],
                                     **offer_update(offer_id, offer)}, job)
        except DeliveryError as error:
            self.record({**log, "error": str(error)})
            raise
        if state == "refused":
            replace_json(receipt, offer)
        self.record({**log, "ts": offer["ts"]})
        path.unlink()

    def post_note(self, path, job):
        log = {"kind": "note", "target": job["target"], "time": int(time.time())}
        try:
            answer = self.api("chat.postEphemeral",
                              {"channel": job["channel"], "user": job["user"],
                               "text": job["note_text"]}, job)
        except DeliveryError as error:
            self.record({**log, "error": str(error)})
            raise
        self.record({**log, "ts": answer.get("message_ts", "")})
        path.unlink()

    def cancel_pending_reactions(self, job, timestamp, superseded):
        # Drop deferred adds so they cannot restore a superseded state.
        for queued in self.pending.glob("*.json"):
            with suppress(OSError, ValueError):
                waiting = read_json(queued, {})
                if (isinstance(waiting, dict) and waiting.get("reaction") in superseded
                        and waiting.get("channel") == job["channel"]
                        and waiting.get("generation") == job["generation"]
                        and waiting.get("reaction_ts") == timestamp):
                    queued.unlink(missing_ok=True)

    def ask(self, args):
        generation = self.generation()
        pairing = self.pairing()
        digest = sha256(f"{pairing['SLACK_DM_CHANNEL_ID']}:{args.key}".encode()).hexdigest()
        if self.asks.is_symlink():
            raise Refusal("Slack ask directory is redirected")
        self.asks.mkdir(exist_ok=True)
        path = self.asks / f"{digest}.json"
        if path.is_symlink():
            raise Refusal("Slack ask record is redirected")
        if args.action == "retire":
            prior = read_json(path, {})
            if prior.get("thread_ts") and prior.get("state") == "sent":
                subject = f"{escape(args.title)}: postponed" if args.title else "Postponed"
                replace_json(self.pending / f"postponed-{digest}-{args.date}.json", {
                    "generation": generation, "channel": pairing["SLACK_DM_CHANNEL_ID"],
                    "target": f"ask:{digest}:postponed", "standalone": True,
                    "thread_ts": prior["thread_ts"], "reaction": None, "sent": 0,
                    "parts": [f"{subject} to {args.date}."
                              " I'll ask again then; nothing needed now."],
                })
            path.unlink(missing_ok=True)
            return
        prior = read_json(path, {})
        if args.action == "close":
            if not prior:
                prior = {"ask": args.key, "generation": generation, "channel": pairing["SLACK_DM_CHANNEL_ID"],
                         "expires": time.time() + ASK_RETENTION, "thread_ts": None}
            if prior.get("state") != "closed":
                self.finish_ask(path, prior, "closed")
            return
        if args.slack_thread is None and not args.top_level:
            raise Refusal("Slack ask requires --slack-thread <root-ts> or --top-level for its placement")
        now = time.time()
        expires = now + ASK_RETENTION
        if prior and prior["expires"] > now:
            if prior["state"] == "closed":
                return
            if prior["generation"] == generation:
                if prior["state"] == "sent" or (prior["state"] == "pending" and not args.already_posted):
                    return
        job = {
            "ask": args.key, "generation": generation, "channel": pairing["SLACK_DM_CHANNEL_ID"],
            "expires": expires, "thread_ts": args.slack_thread,
            "shared_thread": args.slack_thread is not None,
        }
        if args.already_posted:
            self.finish_ask(path, job, "sent")
            return
        text = sys.stdin.read(4001)
        parts = render(text.strip())
        if len(text) > 4000 or len(parts) != 1:
            raise Refusal("Slack ask requires owner-facing text that fits one message")
        replace_json(path, {
            **job, "target": f"ask:{digest}", "state": "pending", "parts": parts,
            "not_before": 0, "sent": 0, "reaction": None,
        })

    @staticmethod
    def finish_ask(path, job, state):
        receipt = {key: job[key] for key in ("ask", "generation", "channel", "expires", "thread_ts")}
        if job.get("shared_thread"):
            receipt["shared_thread"] = True
            if state == "closed":
                receipt["thread_ts"] = None
        replace_json(path, {**receipt, "state": state})

    def sweep_asks(self):
        if self.asks.is_symlink():
            raise Refusal("Slack ask directory is redirected")
        now = time.time()
        for path in self.asks.iterdir():
            if path.is_symlink() or not path.is_file():
                continue
            with suppress(FileNotFoundError):
                if re.fullmatch(r"\.[0-9a-f]{64}\.json\.[0-9a-z_]+", path.name):
                    if path.stat().st_mtime + ASK_RETENTION <= now:
                        path.unlink(missing_ok=True)
                    continue
                if not re.fullmatch(r"[0-9a-f]{64}\.json", path.name):
                    continue
                try:
                    stale = read_json(path, {}).get("expires", 0) <= now
                except (AttributeError, TypeError, ValueError):
                    stale = path.stat().st_mtime + ASK_RETENTION <= now
                if stale:
                    path.unlink(missing_ok=True)

    def mirror_entries(self):
        # The host atomically replaces this file. Consume one snapshot and keep
        # an independent cursor so Slack cannot advance the supervision feed.
        source = self.home / "state" / ".host-mirror.jsonl"
        try:
            raw = source.read_text(encoding="utf-8")
            if raw and not raw.endswith("\n"):
                raise Refusal("host dialog mirror has an incomplete record")
            entries = [json.loads(line) for line in raw.split("\n") if line]
        except FileNotFoundError:
            return []
        except ValueError:
            raise Refusal("host dialog mirror has an invalid record") from None
        previous = 0
        for entry in entries:
            seq = entry.get("seq")
            if (type(seq) is not int or seq <= previous or entry.get("tag") not in {"captain", "main"}
                    or not isinstance(entry.get("key"), str)
                    or not isinstance(entry.get("text"), str)):
                raise Refusal("host dialog mirror has an invalid record")
            previous = seq
        return entries

    def toggle(self, mode):
        if mode == "off":
            self.mirror.unlink(missing_ok=True)
        elif not self.mirror.exists():
            entries = self.mirror_entries()
            replace_json(self.mirror, {"id": uuid4().hex,
                                       "after": entries[-1]["seq"] if entries else 0,
                                       "generation": self.generation()})

    def sample_mirror(self, pairing, generation):
        marker = read_json(self.mirror, {})
        if not marker:
            return
        entries = self.mirror_entries()
        head = entries[-1]["seq"] if entries else 0
        if marker["generation"] != generation:
            # After bridge re-enable, resume mirroring at the current dialog
            # head, rather than revealing turns typed while Slack was off.
            replace_json(self.mirror, {"id": uuid4().hex, "after": head,
                                       "generation": generation})
            return
        prompt = None
        after = min(marker["after"], head)
        for entry in entries:
            if entry["seq"] <= after:
                continue
            if entry["tag"] == "captain":
                prompt = entry
                continue
            if prompt and entry["key"] == prompt["key"] and entry["seq"] == prompt["seq"] + 1:
                self.queue_turn(marker["id"], pairing, generation, prompt, entry)
            prompt = None
            after = entry["seq"]
        if after != marker["after"]:
            replace_json(self.mirror, {**marker, "after": after})

    def queue_turn(self, marker, pairing, generation, prompt, reply):
        if prompt.get("id") and reply.get("id") and prompt["id"] != reply["id"]:
            return
        seq = reply["seq"]
        path = self.pending / f"mirror-{marker}-{seq:024d}.json"
        if not path.exists():
            text = f"**Terminal**\n{prompt['text']}\n\n**Firstmate**\n{reply['text']}"
            replace_json(path, {
                "generation": generation, "channel": pairing["SLACK_DM_CHANNEL_ID"],
                "target": f"mirror:{seq}", "mirror": marker, "thread_ts": None,
                "parts": render(text), "sent": 0, "reaction": None,
            })

    def defer(self, path, job, error):
        reason = str(error)
        throttled = reason == "http_429"
        if not throttled:
            job["attempts"] = job.get("attempts", 0) + 1
        if reason in TERMINAL_ERRORS or job.get("attempts", 0) >= RETRY_LIMIT:
            self.record({"kind": "failed", "target": job["target"], "terminal": True,
                         "time": int(time.time()), "error": reason})
            if job.get("ask"):
                self.finish_ask(path, job, "failed")
            else:
                path.unlink(missing_ok=True)
            error.queued = False
            return False
        job["not_before"] = time.time() + (error.retry_after or RETRY_FLOOR)
        replace_json(path, job)
        return throttled

    def drain(self):
        pairing = self.pairing()
        generation = self.generation()
        failed = None
        try:
            self.sample_mirror(pairing, generation)
        except Refusal as error:
            failed = error
        except (OSError, ValueError, KeyError, AttributeError, TypeError):
            failed = Refusal("Slack transcript mirror state is invalid")
        self.queue_context(pairing, generation)
        # Until a transfer is recorded, the next drain repeats it, so nothing
        # it wrote may be sent yet.
        routines_ready = False
        try:
            self.queue_routines(pairing, generation)
            routines_ready = True
        except (fm_routines.Problem, OSError, ValueError, KeyError, AttributeError, TypeError):
            failed = failed or Refusal("routine messages could not be read")
        paths = []
        if not self.asks.is_symlink():
            paths = sorted(path for path in self.asks.glob("*.json") if not path.is_symlink())
        paths += sorted(self.pending.glob("*.json"))
        waiting = set()
        for path in paths:
            job = read_json(path, {})
            if not job:
                continue
            if job.get("ask") and (job["state"] != "pending" or job["expires"] <= time.time()):
                continue
            if (job["generation"] != generation or job["channel"] != pairing["SLACK_DM_CHANNEL_ID"]
                    or ("pairing" in job and job["pairing"] != pairing)
                    or (job.get("mirror") and job["mirror"] != read_json(self.mirror, {}).get("id"))):
                path.unlink()
                continue
            # A run's first message makes its thread, so later ones wait for it.
            routine = str(job.get("target")) if str(job.get("target")).startswith("routine:") else None
            if routine and (not routines_ready or routine in waiting):
                continue
            if job.get("not_before", 0) > time.time():
                waiting.add(routine or path)
                continue
            try:
                self.deliver(path, job)
            except DeliveryError as error:
                failed = error
                if self.defer(path, job, error):
                    break
                if error.queued:
                    waiting.add(routine or path)
        if failed:
            raise failed

    def capture_context(self, raw, reset, epoch):
        if not self.enabled():
            return
        sample = json.loads(raw)
        session = sample.get("session_id")
        if not isinstance(session, str) or not session or len(session) > 128:
            return
        if reset:
            if sample.get("hook_event_name") != "PostCompact":
                return
        else:
            percent = (sample.get("context_window") or {}).get("used_percentage")
            if type(percent) not in (int, float) or not 0 <= percent <= 100:
                return
        self.state.mkdir(parents=True, exist_ok=True)
        with (self.state / "claude-context.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            record = self.context_record()
            same_session = record.get("session_id") == session
            if reset:
                replace_json(self.epoch, time.time_ns())
                if same_session:
                    replace_json(self.context, {"session_id": session, "fired": [], "pending": {}})
                return
            if self.context_epoch() != epoch:
                return
            watermarks = read_json(self.config / "slack-context-watermarks.json", CONTEXT_WATERMARKS)
            if not isinstance(watermarks, list) or not all(map(context_watermark, watermarks)):
                return
            pending = record["pending"] if same_session else {}
            fired = set(record["fired"]) if same_session else set()
            crossed = sorted({mark for mark in watermarks if percent >= mark} - fired)
            if crossed:
                pending[f"{time.time_ns():024d}-{uuid4().hex}"] = crossed[-1]
                fired.update(crossed)
            latest = {"session_id": session, "fired": sorted(fired), "pending": pending}
            if latest != record:
                replace_json(self.context, latest)

    def context_epoch(self):
        try:
            return self.epoch.read_text(encoding="utf-8").strip()
        except OSError:
            return ""

    def context_record(self):
        try:
            record = read_json(self.context, {})
        except ValueError:
            return {}
        if not isinstance(record, dict):
            return {}
        fired = record.get("fired")
        pending = record.get("pending")
        if (not isinstance(fired, list) or not all(map(context_watermark, fired))
                or not isinstance(pending, dict) or not all(
                    re.fullmatch(r"[0-9]{24}-[0-9a-f]{32}", event) and context_watermark(mark)
                    for event, mark in pending.items())):
            return {}
        return record

    def queue_context(self, pairing, generation):
        if not self.context.is_file():
            return
        # The capture lock spans disk writes only. Drain holds posting.lock
        # until these jobs are transferred, so an interrupted transfer reuses
        # the same filenames before any of the jobs can be sent.
        with (self.state / "claude-context.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            record = self.context_record()
            if not record.get("pending"):
                return
            for event, mark in record["pending"].items():
                replace_json(self.pending / f"{event}.json", {
                    "generation": generation, "channel": pairing["SLACK_DM_CHANNEL_ID"],
                    "target": f"context:{mark}", "standalone": True, "thread_ts": None,
                    "parts": [f"Context is at {mark}%. Good time to !stow."],
                    "sent": 0, "reaction": None,
                })
            record["pending"] = {}
            replace_json(self.context, record)

    def queue_routines(self, pairing, generation):
        # The caller holds posting.lock, so an interrupted transfer rewrites
        # the same job files before any of them can be sent.
        state = self.home / "state"
        if not fm_routines.load_records(state)["messages"]:
            return
        with fm_routines.records(state) as data:
            for message in data["messages"]:
                if message["generation"] == generation:
                    replace_json(self.pending / f"{message['name']}.json", {
                        "generation": generation, "channel": pairing["SLACK_DM_CHANNEL_ID"],
                        "target": message["target"], "thread_ts": None,
                        "parts": render(message["text"]), "sent": 0, "reaction": None,
                    })
            data["messages"] = []
            kept = {f"routine:{name}:{run['day']}"
                    for name, entry in data["routines"].items() for run in entry["runs"]}
        bindings = read_json(self.threads, {})
        current = {target: thread for target, thread in bindings.items()
                   if not target.startswith("routine:") or target in kept}
        if current != bindings:
            replace_json(self.threads, current)

    def bearings_state(self, pairing):
        receipt = read_json(self.bearings_record, {})
        return receipt if receipt.get("pairing") == pairing else {"pairing": pairing}

    @staticmethod
    def command_files():
        fixture = os.environ.get("FM_SLACK_TEST_SKILLS")
        if fixture and os.environ.get("FM_SLACK_TEST_API"):
            return bundled_command_files(Path(fixture))
        return bundled_command_files()

    def bearings_events(self, command_files):
        # Supervision publishes only a change signal. Backlog changes also
        # cover transitions, such as landing, that update the books directly.
        events = []
        for path in (self.state / "bearings-changed", self.home / "data" / "backlog.md",
                     self.config / "routines.json", fm_routines.runs_path(self.home / "state")):
            try:
                stat = path.lstat()
            except FileNotFoundError:
                events.append(None)
            else:
                events.append([stat.st_ino, stat.st_mtime_ns])
        # Compare file identities without reading skills on each drain. This
        # includes changes installed while the Slack listener stays running.
        for path in command_files:
            try:
                stat = path.lstat()
            except FileNotFoundError:
                events.append(None)
            else:
                events.append([path.parent.name, stat.st_ino, stat.st_mtime_ns, stat.st_size])
        return events

    @staticmethod
    def bearings_due(receipt, generation, events):
        if receipt.get("error") in BEARINGS_ENABLE_ERRORS:
            return receipt.get("generation") != generation
        now = time.time()
        return (now >= receipt.get("next_check", 0)
                or (events != receipt.get("events") and now >= receipt.get("next_event_check", 0)))

    def schedule_bearings(self):
        # No wait here or under the posting lock. The listener bounds each
        # drain call and could cancel it during a reconnect or a slow send.
        try:
            if self.bearings_due(self.bearings_state(self.pairing()), self.generation(),
                                 self.bearings_events(self.command_files())):
                subprocess.Popen([sys.executable, "-sE", __file__, "bearings"],
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, start_new_session=True)
        except (OSError, Refusal, ValueError, AttributeError, TypeError):
            pass  # Canvas maintenance cannot interrupt the message outbox.

    def bearings_snapshot(self):
        fixture = os.environ.get("FM_SLACK_TEST_BEARINGS_SNAPSHOT")
        if fixture and os.environ.get("FM_SLACK_TEST_API"):
            return read_json(Path(fixture))
        env = {**os.environ, "FM_HOME": str(self.home)}
        for key in ("FM_ROOT_OVERRIDE", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE",
                    "FM_CONFIG_OVERRIDE", "FM_PROJECTS_OVERRIDE"):
            env.pop(key, None)
        return json.loads(subprocess.run(
            [str(Path(__file__).resolve().with_name("fm-bearings-snapshot.sh")),
             "--json", "--full-titles", "--fields", "workers"],
            env=env, stdout=subprocess.PIPE,
            stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60, check=True,
        ).stdout)

    def refresh_bearings(self):
        with (self.state / "bearings.lock").open("a", encoding="utf-8") as lock:
            try:
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return
            pairing = self.pairing()
            generation = self.generation()
            receipt = self.bearings_state(pairing)
            command_files = self.command_files()
            events = self.bearings_events(command_files)
            if not self.bearings_due(receipt, generation, events):
                return

            receipt.update(generation=generation, events=events)
            # Reserve the cadence before gathering or calling Slack. An
            # interrupted or ambiguous request is still an attempt.
            self.bearings_cooldown(receipt)
            replace_json(self.bearings_record, receipt)
            try:
                markdown = "\n".join(filter(None, (
                    render_bearings(self.bearings_snapshot()),
                    fm_routines.render(self.config, self.home / "state"),
                    render_commands(command_files, typing_on=typing_on(self.config)))))
            except (OSError, subprocess.SubprocessError, ValueError, KeyError, AttributeError, TypeError):
                self.clear_canvas_error(receipt)
                receipt["error"] = "snapshot_unavailable"
            else:
                self.write_bearings(receipt, markdown)
            replace_json(self.bearings_record, receipt)

    @staticmethod
    def bearings_cooldown(receipt, retry_after=0):
        now = time.time()
        receipt["next_check"] = now + max(BEARINGS_INTERVAL, retry_after)
        receipt["next_event_check"] = now + max(BEARINGS_DEBOUNCE, retry_after)

    @staticmethod
    def clear_canvas_error(receipt):
        receipt.pop("error", None)
        receipt.pop("error_code", None)

    def canvas_api(self, method, payload, receipt, *, get=False):
        self.canvas_step = CANVAS_STEPS[method]
        return self.api(method, payload, receipt, get=get)

    def open_canvas(self, receipt, pairing):
        # Slack refuses outright when the DM already carries a canvas, and can
        # report success with a warning that it did not add the tab. Reuse the
        # one it made wherever the DM names it, and leave it behind for a new
        # one only once an enable past the one that made it still finds none.
        if receipt.get("created"):
            canvas_id = self.attached_canvas(receipt, pairing)
            if canvas_id or receipt.get("error") == "not_ours":
                return canvas_id
            if receipt.get("created_generation") == receipt.get("generation"):
                return None
        try:
            result = self.canvas_api("conversations.canvases.create", {
                "channel_id": pairing["SLACK_DM_CHANNEL_ID"], "title": CANVAS_TITLE,
                "document_content": {"type": "markdown", "markdown": CANVAS_PENDING},
            }, receipt)
        except DeliveryError as error:
            if str(error) not in CANVAS_EXISTS_ERRORS:
                raise
        else:
            canvas_id = result.get("canvas_id")
            if not isinstance(canvas_id, str) or not CANVAS_ID.fullmatch(canvas_id):
                raise DeliveryError("invalid_canvas_receipt")
            receipt["created"] = canvas_id
            receipt["created_generation"] = receipt.get("generation")
            receipt["title"] = CANVAS_TITLE
            receipt.pop("title_error", None)
            replace_json(self.bearings_record, receipt)
            warnings = (result.get("response_metadata") or {}).get("warnings") or []
            if not (result.get("warning") == "failed_adding_canvas_to_tab"
                    or "failed_adding_canvas_to_tab" in warnings):
                return canvas_id
        return self.attached_canvas(receipt, pairing)

    def attached_canvas(self, receipt, pairing):
        # Only the channel's own canvas record proves what the owner can open,
        # and only the canvas Firstmate created may have its body replaced.
        channel = pairing["SLACK_DM_CHANNEL_ID"]
        found = self.canvas_api("conversations.info", {"channel": channel}, receipt, get=True).get("channel") or {}
        canvas_id = ((found.get("properties") or {}).get("canvas") or {}).get("file_id")
        if (found.get("id") != channel or not isinstance(canvas_id, str)
                or not CANVAS_ID.fullmatch(canvas_id)):
            return None
        if canvas_id == receipt.get("created"):
            return canvas_id
        receipt["error"] = "not_ours"
        return None

    def canvas_resolves(self, receipt, canvas_id):
        if not canvas_id:
            return False
        try:
            found = self.canvas_api("files.info", {"file": canvas_id}, receipt, get=True).get("file") or {}
        except DeliveryError as error:
            if str(error) not in CANVAS_GONE_ERRORS:
                raise
            return False
        return found.get("id") == canvas_id

    def rename_canvas(self, receipt, canvas_id):
        # A receipt from before titles were recorded names a Bearings canvas.
        if receipt.get("title") != CANVAS_TITLE:
            try:
                self.api("canvases.edit", {"canvas_id": canvas_id, "changes": [{
                    "operation": "rename", "title_content": {"type": "markdown", "markdown": CANVAS_TITLE},
                }]}, receipt)
            except (DeliveryError, Refusal):
                receipt["title_error"] = True
                return
            receipt["title"] = CANVAS_TITLE
        receipt.pop("title_error", None)

    def write_bearings(self, receipt, markdown):
        # Refresh pre-reset receipts once, even when they recorded identical Markdown.
        digest = sha256(b"reset-body\0" + markdown.encode()).hexdigest()
        pairing = receipt["pairing"]
        canvas_id = receipt.get("canvas_id")
        blanked = False
        retry_after = 0
        self.canvas_step = "update_failed"
        try:
            if self.pairing() != pairing:
                raise Refusal("Slack pairing changed")
            # Unchanged content still has to confirm the canvas is there: a
            # deleted one would otherwise never be noticed on a quiet home.
            if digest == receipt.get("digest"):
                if self.canvas_resolves(receipt, canvas_id):
                    self.clear_canvas_error(receipt)
                    self.rename_canvas(receipt, canvas_id)
                    return
                for key in ("canvas_id", "created", "created_generation", "digest"):
                    receipt.pop(key, None)
                canvas_id = None
            previous_canvas = canvas_id or receipt.get("created")
            if not canvas_id:
                self.clear_canvas_error(receipt)
                canvas_id = self.open_canvas(receipt, pairing)
                if not canvas_id:
                    receipt.setdefault("error", "not_attached")
                    return
                receipt["canvas_id"] = canvas_id
                replace_json(self.bearings_record, receipt)

            if self.pairing() != pairing:
                raise Refusal("Slack pairing changed")
            if not isinstance(canvas_id, str) or not CANVAS_ID.fullmatch(canvas_id):
                raise Refusal("Slack canvas receipt is invalid")
            # An interruption during replacement leaves the remote body
            # uncertain, even if the next snapshot renders the old digest.
            receipt.pop("digest", None)
            self.bearings_cooldown(receipt)
            replace_json(self.bearings_record, receipt)
            try:
                # Reset existing bodies to one paragraph before publishing to avoid
                # carrying stale headings across structured revisions.
                bodies = (CANVAS_PENDING, markdown) if canvas_id == previous_canvas else (markdown,)
                for body in bodies:
                    self.canvas_api("canvases.edit", {"canvas_id": canvas_id, "changes": [{
                        "operation": "replace",
                        "document_content": {"type": "markdown", "markdown": body},
                    }]}, receipt)
                    blanked = body is not markdown
            except DeliveryError as error:
                if str(error) in CANVAS_GONE_ERRORS:
                    for key in ("canvas_id", "created", "created_generation"):
                        receipt.pop(key, None)
                raise
        except DeliveryError as error:
            self.bearings_cooldown(receipt, error.retry_after)
            receipt["error"] = "missing_scope" if str(error) == "missing_scope" else self.canvas_step
            receipt["error_code"] = error.code
            retry_after = error.retry_after
        except Refusal as error:
            receipt["error"] = self.canvas_step
            receipt["error_code"] = error.code
        else:
            self.bearings_cooldown(receipt)
            receipt["digest"] = digest
            self.clear_canvas_error(receipt)
            self.rename_canvas(receipt, canvas_id)
            return
        if blanked:
            receipt["next_check"] = receipt["next_event_check"] = time.time() + retry_after

    def bearings_status(self):
        if not self.enabled() or not self.bearings_record.is_file():
            return
        try:
            receipt = self.bearings_state(self.pairing())
            error = receipt.get("error")
            if receipt.get("title_error"):
                print(f"{CANVAS_TITLE} canvas: Slack did not accept its new name; its content is still updated")
            if error in BEARINGS_ENABLE_ERRORS and receipt.get("generation") != self.generation():
                return
            if error in BEARINGS_ERRORS:
                code = receipt.get("error_code")
                shown = (error in CANVAS_STEPS.values() and isinstance(code, str)
                         and re.fullmatch(rf"[a-z_0-9]{{1,{ERROR_CODE_LIMIT}}}", code))
                print(f"{CANVAS_TITLE} canvas: {BEARINGS_ERRORS[error]}{f' ({code})' if shown else ''}")
        except (OSError, Refusal, ValueError, AttributeError, TypeError):
            print(f"{CANVAS_TITLE} canvas: status unavailable")

    def asks_status(self):
        if not self.enabled() or self.asks.is_symlink() or not self.asks.is_dir():
            return
        generation = self.generation()
        for path in sorted(self.asks.glob("*.json")):
            if path.is_symlink():
                continue
            with suppress(OSError, ValueError, AttributeError, TypeError):
                job = read_json(path, {})
                if (job.get("state") == "failed" and job.get("generation") == generation
                        and job.get("expires", 0) > time.time() and isinstance(job.get("ask"), str)
                        and ASK_KEY.fullmatch(job["ask"])):
                    print(f"owner ask not delivered: {job['ask']}; open it again to post it")

    def status(self):
        self.bearings_status()
        with suppress(OSError, Refusal, ValueError, AttributeError, TypeError):
            self.asks_status()
        try:
            lines = (self.state / "outbox.jsonl").read_text(encoding="utf-8").splitlines()
        except OSError:
            return
        for line in reversed(lines):
            try:
                log = json.loads(line)
            except ValueError:
                continue
            if not isinstance(log, dict):
                continue
            target = log.get("target")
            if target == "note" or (isinstance(target, str) and target.startswith("button:")):
                continue
            if log.get("terminal"):
                error = log.get("error")
                safe = isinstance(error, str) and re.fullmatch(rf"[a-z_0-9]{{1,{ERROR_CODE_LIMIT}}}", error)
                print(f"posting failing: {error if safe else 'api_refused'}")
                return
            if log.get("ts"):
                return


def message_number(value):
    if not re.fullmatch(r"[1-9][0-9]{0,17}", value):
        raise argparse.ArgumentTypeError("expected a positive local message number")
    return int(value)


def message_numbers(value):
    return [message_number(part) for part in value.split(",")]


class SuggestReply(argparse.Action):
    def __call__(self, parser, namespace, value, option_string=None):
        if not value.strip() or len(value) > 75 or not value.isprintable():
            parser.error("a suggested reply must be one printable line of 1 to 75 characters")
        suggestions = namespace.suggestions or []
        if len(suggestions) == SUGGESTION_LIMIT:
            parser.error("a post supports up to 25 suggested replies")
        if any(value == reply for reply, _ in suggestions):
            parser.error("suggested replies must be distinct")
        namespace.suggestions = [*suggestions, (value, bool(self.const))]


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.set_defaults(message=None, origin=None, covers=[], notice=False)
    commands = parser.add_subparsers(dest="command", required=True)
    post = commands.add_parser("post").add_subparsers(dest="kind", required=True)
    reply = post.add_parser("reply")
    reply.add_argument("message", type=message_number)
    reply.add_argument("--covers", type=message_numbers, metavar="M[,K...]")
    reply.add_argument("--notice", action="store_true")
    update = post.add_parser("update")
    update.add_argument("target")
    update.add_argument("--from", dest="origin", type=message_number)
    for kind in (reply, update):
        kind.add_argument("--suggest-reply", dest="suggestions", metavar="TEXT", action=SuggestReply)
        kind.add_argument("--confirm-reply", dest="suggestions", metavar="TEXT", action=SuggestReply,
                          const=True)
    react = commands.add_parser("react")
    react.add_argument("message", type=message_number)
    react.add_argument("reaction", choices=REACTIONS)
    picture = commands.add_parser("picture")
    picture.add_argument("message", type=message_number)
    picture.add_argument("--check", action="store_true")
    picture.add_argument("--image", dest="images", type=Path, action="append", default=[])
    picture.add_argument("--close-up", type=Path)
    picture.add_argument("--taken", type=int)
    last = commands.add_parser("picture-last")
    last.add_argument("message", type=message_number)
    last.add_argument("--into", type=Path, required=True)
    commands.add_parser("picture-access")
    slash_root = commands.add_parser("slash-root")
    slash_root.add_argument("generation", type=message_number)
    slash_root.add_argument("dm")
    for name in ("skydive-box", "skydive-stop"):
        commands.add_parser(name).add_argument("message", type=message_number)
    commands.add_parser("mirror").add_argument("mode", choices=("on", "off"))
    ask = commands.add_parser("ask")
    ask.add_argument("action", choices=("open", "close", "retire"))
    ask.add_argument("key")
    ask.add_argument("date", nargs="?", default="")
    ask.add_argument("--slack-thread")
    ask.add_argument("--already-posted", action="store_true")
    ask.add_argument("--top-level", action="store_true")
    ask.add_argument("--title", default="")
    commands.add_parser("sweep-asks")
    commands.add_parser("drain")
    commands.add_parser("bearings")
    commands.add_parser("status")
    for name in ("context-sample", "context-reset"):
        context = commands.add_parser(name)
        context.add_argument("--epoch", default="")
        context.add_argument("home", type=Path)
        context.add_argument("chain", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.command == "picture" and not args.check and (
            not args.images or len(args.images) + bool(args.close_up) > PICTURE_LIMIT):
        parser.error("a post needs 1 to 20 pictures")
    if args.message is not None:
        args.target = f"msg:{args.message}"
    elif args.command == "post":
        if not re.fullmatch(r"(task|decision):[A-Za-z0-9][A-Za-z0-9._:/-]*", args.target):
            parser.error("expected task:<id> or decision:<id>")
    elif args.command == "ask":
        if not ASK_KEY.fullmatch(args.key):
            parser.error("expected hold|review|decision|credential|blocker:<occurrence>")
        if (args.action == "retire") != bool(ASK_DATE.fullmatch(args.date)):
            parser.error("ask retire expects the new YYYY-MM-DD date; open and close take none")
        if args.already_posted and args.slack_thread is None:
            parser.error("--already-posted requires --slack-thread")
        if args.slack_thread is not None and (args.action != "open" or not ASK_THREAD.fullmatch(args.slack_thread)):
            parser.error("--slack-thread requires ask open and a Slack thread root timestamp")
        if args.top_level and (args.action != "open" or args.slack_thread is not None):
            parser.error("--top-level requires ask open and excludes --slack-thread")
        if args.title and args.action != "retire":
            parser.error("--title requires ask retire")
    return args


def main():
    args = parse_args()
    home = getattr(args, "home", None) or Path(os.environ.get("FM_HOME") or Path(__file__).resolve().parent.parent)
    mate = home / ".fm-secondmate-home"
    bridge = Slack(home)
    if args.command in {"context-sample", "context-reset"}:
        raw = sys.stdin.buffer.read()
        old_umask = os.umask(0o077)
        try:
            parent = home / ".fm-secondmate-parent"
            if not any(marker.exists() or marker.is_symlink() for marker in (mate, parent)):
                bridge.capture_context(raw, args.command == "context-reset", args.epoch)
        except (Refusal, OSError, ValueError, KeyError, AttributeError, TypeError):
            # A bad or unavailable sample must not break the owner's status line.
            pass
        finally:
            os.umask(old_umask)
        chain = args.chain[1:] if args.chain[:1] == ["--"] else args.chain
        if chain:
            try:
                result = subprocess.run(chain, input=raw, check=False)
            except OSError as error:
                print(f"{chain[0]}: {error.strerror}", file=sys.stderr)
                return 127 if isinstance(error, FileNotFoundError) else 126
            return result.returncode if result.returncode >= 0 else 128 - result.returncode
        return 0
    os.umask(0o077)
    try:
        if mate.exists() or mate.is_symlink():
            raise Refusal("the Slack bridge is primary-home only")
        if args.command == "status":
            bridge.status()
            return 0
        if args.command == "sweep-asks":
            if bridge.asks.is_dir():
                bridge.sweep_asks()
            return 0
        if not bridge.enabled():
            if args.command in {"drain", "bearings", "ask"}:
                return 0
            raise Refusal("Slack bridge is off")
        if args.command == "bearings":
            bridge.refresh_bearings()
            return 0
        if args.command == "picture-access":
            return 0 if bridge.picture_access() else 3
        if args.command == "picture":
            if args.check:
                bridge.picture_job(args.message)
                return 0
            return bridge.picture(args.message, args.images, args.close_up, args.taken)
        if args.command == "picture-last":
            taken, problem = bridge.last_pictures(args.message, args.into)
            print(problem or taken)
            return 3 if problem else 0
        if args.command == "slash-root":
            bridge.slash_root(args.generation, args.dm, sys.stdin.read())
            return 0
        if args.command == "skydive-box":
            body = json.load(sys.stdin)
            bridge.skydive_box(args.message, body["line"], body["found"])
            return 0
        if args.command == "skydive-stop":
            bridge.skydive_stop(args.message, sys.stdin.read())
            return 0
        if args.command == "drain":
            bridge.schedule_bearings()
        bridge.pending.mkdir(parents=True, exist_ok=True)
        with (bridge.state / "posting.lock").open("a", encoding="utf-8") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            if not bridge.enabled():
                if args.command == "ask":
                    return 0
                raise Refusal("Slack bridge is off")
            if args.command == "drain":
                bridge.drain()
            elif args.command == "ask":
                bridge.ask(args)
            elif args.command == "mirror":
                bridge.toggle(args.mode)
            else:
                bridge.submit(args)
    except DeliveryError as error:
        outcome = "queued for retry" if error.queued else "failed, no longer queued"
        print(f"fm-slack-post: {error}; {outcome}", file=sys.stderr)
        return 1
    except Refusal as error:
        print(f"fm-slack-post: {error}", file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, AttributeError, TypeError):
        print("fm-slack-post: could not read or update local Slack state", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
