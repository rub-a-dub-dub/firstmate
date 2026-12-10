#!/usr/bin/env python3
"""Firstmate's outbound Slack helper, dispatched by bin/fm-slack.sh.

post reply <n> [--covers <m>[,<k>...]] | post update task:<id>|decision:<id> [--from <n>]
    Read Markdown on stdin and persist a job before contacting the paired DM.
    Replies stay in the saved message's parent thread. A task or decision
    starts a thread if unbound and remembers its root. --from binds a new
    key to the thread of a collected Slack message.
react <n> eyes|check|warning
    React to the original message, not its parent. A successful reply adds
    check after its last part except for a refused record, for which the
    listener requests warning. A confirmed check clears the bot's eyes
    reaction on a best-effort basis.
mirror on|off
    Copy subsequent completed terminal turns from the host dialog mirror.
drain
    Private listener entry point. Retry pending jobs and sample completed
    terminal turns without holding up Socket Mode intake. If a Bearings
    or commands check is due, start a bounded one-shot in parallel with posting.
bearings
    Private drain entry point. Coalesce status changes with a five-minute
    floor and check periodically as a 30-minute backstop. Create the paired
    DM's Bearings canvas once and replace its body only when its rendered
    content differs from the last confirmed write.
    The home-local receipt keeps only the pairing IDs, canvas ID, digest,
    cadence, create generation and diagnostic in state/slack/bearings.json.
    The canvas Slack created is kept and reused wherever Slack attached it, and
    replaced only by an enable past the one that made it that still finds none
    there; a canvas Firstmate did not create is left alone. A missing scope, no
    canvas Slack will name there, or a canvas that is not Firstmate's suspends
    the check until the next enable generation and is named by status. A check
    whose content is unchanged confirms the canvas still resolves, and one that
    no longer does is dropped so the same check makes a new one.
commands
    Private drain entry point. Maintain a separate Firstmate commands tab
    when the bridge is enabled or bundled skill files change. Keep its
    own pairing-scoped canvas ID and digest in state/slack/commands.json.
status
    Private read-only diagnostic, safe to poll while the bridge is off. Print
    "posting failing: <error>" when a job was last given up, and any current
    canvas failures.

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
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener
from uuid import uuid4

# Even a disabled invocation must leave the checkout untouched.
sys.dont_write_bytecode = True
from fm_slack_bearings import render as render_bearings
from fm_slack_commands import render as render_commands
from fm_slack_format import render


TIMESTAMP = re.compile(r"[0-9]+\.[0-9]+")
PAIRING_FIELDS = {
    "SLACK_WORKSPACE_ID": r"T[A-Z0-9]+",
    "SLACK_APP_ID": r"A[A-Z0-9]+",
    "SLACK_OWNER_USER_ID": r"[UW][A-Z0-9]+",
    "SLACK_DM_CHANNEL_ID": r"D[A-Z0-9]+",
}
REACTIONS = {"eyes": "eyes", "check": "white_check_mark", "warning": "warning"}
# A refusal no retry can clear: the credential, the app, or the DM is gone.
TERMINAL_ERRORS = {"invalid_auth", "token_revoked", "account_inactive",
                   "channel_not_found", "not_in_channel", "is_archived"}
RETRY_LIMIT = 10
RETRY_FLOOR = 30
BEARINGS_INTERVAL = 30 * 60
BEARINGS_DEBOUNCE = 5 * 60
BEARINGS_ERRORS = {
    "missing_scope": "add the canvases:write, im:read and files:read bot scopes, reinstall the"
                     " Slack app, and enable the bridge again",
    "not_attached": "Slack reports no canvas on the paired DM and would not make one;"
                    " enable the bridge again to retry",
    "not_ours": "the canvas on the paired DM is not Firstmate's and is left alone; remove"
                " that canvas from the direct message, then enable the bridge again",
    "snapshot_unavailable": "could not read current Bearings",
    "update_failed": "Slack did not confirm the canvas update",
}
# Only a fresh enable can clear these, so they wait for the owner's next one.
BEARINGS_ENABLE_ERRORS = {"missing_scope", "not_attached", "not_ours"}
# A canvas that no longer resolves is dropped so the next check makes a new one.
CANVAS_GONE_ERRORS = {"canvas_not_found", "file_not_found"}
CANVAS_TITLE = "Bearings"
CANVAS_ID = re.compile(r"F[A-Z0-9]+")
# Slack refuses a second channel canvas while the DM already carries one.
CANVAS_EXISTS_ERRORS = {"channel_canvas_already_exists", "free_team_canvas_tab_already_exists"}
COMMANDS_TITLE = "Firstmate commands"
COMMANDS_ERRORS = {
    "missing_scope": "add the canvases:write and files:read bot scopes, reinstall the Slack app,"
                     " and enable the bridge again",
    "tab_limit": "Slack allows only one canvas tab for this workspace; Bearings is still available",
    "not_attached": "Slack did not add the canvas tab to the paired DM",
    "create_unconfirmed": "Slack did not confirm canvas creation; check the paired DM",
    "skills_unavailable": "could not read the bundled command list",
    "update_failed": "Slack did not confirm the canvas update",
}
COMMANDS_ENABLE_ERRORS = {"missing_scope", "tab_limit", "not_attached", "create_unconfirmed"}
AMBIGUOUS_CREATE_ERRORS = {"unconfirmed_response", "invalid_response", "invalid_canvas_receipt",
                           "internal_error", "fatal_error"}


class Refusal(Exception):
    """A local precondition refused the operation."""


class DeliveryError(Exception):
    """Slack did not confirm the operation. The job remains queued."""

    def __init__(self, reason, retry_after=0):
        super().__init__(reason)
        self.retry_after = retry_after
        self.queued = True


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
                                     delete=False) as stream:
        temp = Path(stream.name)
        try:
            json.dump(value, stream, ensure_ascii=False)
            stream.write("\n")
            stream.close()
            temp.replace(path)
        finally:
            temp.unlink(missing_ok=True)


class Slack:
    def __init__(self, home):
        self.home = home
        self.state = home / "state" / "slack"
        self.config = home / "config"
        self.pending = self.state / "pending-posts"
        self.threads = self.state / "threads.json"
        self.mirror = self.state / "mirror"
        self.bearings_record = self.state / "bearings.json"
        self.commands_record = self.state / "commands.json"
        self.token = None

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
        ts = record.get("slack_ts") or ""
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

    def submit(self, args):
        generation = self.generation()
        pairing = self.pairing()
        job = {
            "generation": generation, "channel": pairing["SLACK_DM_CHANNEL_ID"],
            "target": args.target, "thread_ts": None, "parts": [], "sent": 0,
            "reaction": None, "reaction_ts": None,
        }
        if args.command == "post":
            job["parts"] = render(sys.stdin.read())
            if not job["parts"]:
                raise Refusal("Slack post text is empty")
        if args.message is not None:
            state, ts, parent = self.message(args.message, job["generation"], pairing)
            job["thread_ts"] = parent
            job["reaction_ts"] = ts
            if args.command == "react":
                job["reaction"] = args.reaction
            elif state != "refused":
                job["reaction"] = "check"
            if args.covers:
                timestamps = {ts: None}
                for number in dict.fromkeys([args.message, *args.covers]):
                    covered_state, covered_ts, _ = self.message(number, generation, pairing)
                    if covered_state != "read":
                        raise Refusal("a covered Slack message must be collected with read first")
                    timestamps[covered_ts] = None
                job["covered_ts"] = list(timestamps)[1:]
        if args.origin is not None and args.target not in read_json(self.threads, {}):
            state, _, parent = self.message(args.origin, job["generation"], pairing)
            if state != "read":
                raise Refusal("a Slack task origin must be a collected message")
            self.bind(args.target, parent)
        path = self.pending / f"{time.time_ns():024d}-{uuid4().hex}.json"
        replace_json(path, job)
        try:
            self.deliver(path, job)
        except DeliveryError as error:
            self.defer(path, job, error)
            raise

    def api(self, method, payload, job):
        if self.generation() != job["generation"]:
            raise Refusal("Slack enable generation changed")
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
                raise Refusal("Slack bot credential unavailable in Keychain") from None
            if secret.returncode or not re.fullmatch(r"xoxb-[A-Za-z0-9-]+", secret.stdout.strip()):
                raise Refusal("Slack bot credential unavailable in Keychain")
            self.token = secret.stdout.strip()
        request = Request(
            f"{origin}/api/{method}", json.dumps(payload).encode("utf-8"),
            {"Content-Type": "application/json; charset=utf-8",
             "Authorization": f"Bearer {self.token}"},
        )
        # Keychain retrieval can wait. Recheck at the actual outbound boundary.
        if self.generation() != job["generation"]:
            raise Refusal("Slack enable generation changed")
        try:
            with build_opener(ProxyHandler({}), NoRedirect()).open(request, timeout=10) as response:
                result = json.load(response)
        except HTTPError as error:
            raise DeliveryError(f"http_{error.code}", retry_delay(error.headers)) from None
        except (URLError, HTTPException, OSError, ValueError):
            raise DeliveryError("unconfirmed_response") from None
        if not isinstance(result, dict):
            raise DeliveryError("invalid_response")
        if result.get("ok") is True:
            return result
        error = result.get("error")
        if method == "reactions.add" and error == "already_reacted":
            return {}
        safe = isinstance(error, str) and re.fullmatch(r"[a-z_]{1,40}", error)
        raise DeliveryError(error if safe else "api_refused")

    def record(self, log):
        with (self.state / "outbox.jsonl").open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(log) + "\n")

    def attempt(self, kind, payload, job, parent):
        log = {"kind": kind, "target": job["target"], "thread_ts": parent,
               "time": int(time.time())}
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
        parent = job["thread_ts"]
        target = job["target"]
        if not parent and not job.get("mirror"):
            parent = read_json(self.threads, {}).get(target)
        if parent is not None and (not isinstance(parent, str) or not TIMESTAMP.fullmatch(parent)):
            raise Refusal("Slack thread binding is invalid")
        for part in job["parts"][job["sent"]:]:
            payload = {"channel": job["channel"], "text": part, "mrkdwn": True,
                       "unfurl_links": False, "unfurl_media": False, "link_names": False}
            if parent:
                payload["thread_ts"] = parent
            ts = self.attempt("post", payload, job, parent)
            if not parent:
                parent = ts
                if not job.get("mirror"):
                    self.bind(target, parent)
            job["thread_ts"] = parent
            job["sent"] += 1
            job["attempts"] = 0
            replace_json(path, job)
        reaction = job["reaction"]
        if not reaction:
            path.unlink()
            return
        timestamps = [job["reaction_ts"], *job.get("covered_ts", [])]
        reacted = job.get("reacted", 0)
        for index, timestamp in enumerate(timestamps[reacted:], start=reacted + 1):
            payload = {"channel": job["channel"], "timestamp": timestamp, "name": REACTIONS[reaction]}
            self.attempt("reaction", payload, job, parent)
            if reaction == "check":
                self.cancel_queued_eyes(job, timestamp)
            if index == len(timestamps):
                path.unlink()
            else:
                job["reacted"] = index
                job["attempts"] = 0
                replace_json(path, job)
            if reaction == "check":
                # Advance the job before best-effort cleanup so only unconfirmed checks are retried.
                with suppress(DeliveryError, Refusal, OSError, ValueError):
                    self.api("reactions.remove", {**payload, "name": REACTIONS["eyes"]}, job)

    def cancel_queued_eyes(self, job, timestamp):
        # Drop deferred adds so they cannot restore eyes after the check.
        for queued in self.pending.glob("*.json"):
            with suppress(OSError, ValueError):
                waiting = read_json(queued, {})
                if (isinstance(waiting, dict) and waiting.get("reaction") == "eyes"
                        and waiting.get("channel") == job["channel"]
                        and waiting.get("generation") == job["generation"]
                        and waiting.get("reaction_ts") == timestamp):
                    queued.unlink(missing_ok=True)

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
        for path in sorted(self.pending.glob("*.json")):
            job = read_json(path, {})
            if not job:
                continue
            if (job["generation"] != generation or job["channel"] != pairing["SLACK_DM_CHANNEL_ID"]
                    or (job.get("mirror") and job["mirror"] != read_json(self.mirror, {}).get("id"))):
                path.unlink()
                continue
            if job.get("not_before", 0) > time.time():
                continue
            try:
                self.deliver(path, job)
            except DeliveryError as error:
                failed = error
                if self.defer(path, job, error):
                    break
        if failed:
            raise failed

    @staticmethod
    def canvas_state(path, pairing):
        receipt = read_json(path, {})
        return receipt if receipt.get("pairing") == pairing else {"pairing": pairing}

    def bearings_events(self):
        # Supervision publishes only a change signal. Backlog changes also
        # cover transitions, such as landing, that update the books directly.
        events = []
        for path in (self.state / "bearings-changed", self.home / "data" / "backlog.md"):
            try:
                stat = path.lstat()
            except FileNotFoundError:
                events.append(None)
            else:
                events.append([stat.st_ino, stat.st_mtime_ns])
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
            if self.bearings_due(self.canvas_state(self.bearings_record, self.pairing()),
                                 self.generation(), self.bearings_events()):
                self.start_canvas_check("bearings")
        except (OSError, Refusal, ValueError, AttributeError, TypeError):
            pass  # Canvas maintenance cannot interrupt the message outbox.

    @staticmethod
    def start_canvas_check(command):
        subprocess.Popen([sys.executable, "-sE", __file__, command],
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True)

    @staticmethod
    def commands_inputs():
        root = Path(__file__).resolve().parent.parent / ".agents" / "skills"
        fixture = os.environ.get("FM_SLACK_TEST_SKILLS")
        if fixture and os.environ.get("FM_SLACK_TEST_API"):
            root = Path(fixture)
        if not root.is_dir():
            raise OSError("bundled skill directory is unavailable")
        # Each drain execs the installed helper afresh. File identities catch
        # new releases even when the listener stays running across self-update.
        files = sorted(root.glob("*/SKILL.md"))
        fingerprints = []
        for path in files:
            stat = path.stat()
            fingerprints.append([path.parent.name, stat.st_ino, stat.st_mtime_ns, stat.st_size])
        renderer = Path(__file__).with_name("fm_slack_commands.py").stat()
        return files, [renderer.st_ino, renderer.st_mtime_ns, fingerprints]

    @staticmethod
    def commands_due(receipt, generation, fingerprints):
        if receipt.get("generation") != generation:
            return True
        if receipt.get("error") in COMMANDS_ENABLE_ERRORS:
            return False
        return (time.time() >= receipt.get("retry_at", 0)
                and (receipt.get("error") or receipt.get("skills") != fingerprints))

    def schedule_commands(self):
        try:
            _, fingerprints = self.commands_inputs()
            if self.commands_due(self.canvas_state(self.commands_record, self.pairing()),
                                 self.generation(), fingerprints):
                self.start_canvas_check("commands")
        except (OSError, Refusal, ValueError, AttributeError, TypeError):
            pass  # Canvas maintenance cannot interrupt the message outbox.

    def refresh_commands(self):
        with (self.state / "commands.lock").open("a", encoding="utf-8") as lock:
            try:
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return
            pairing = self.pairing()
            generation = self.generation()
            receipt = self.canvas_state(self.commands_record, pairing)
            files, fingerprints = self.commands_inputs()
            if not self.commands_due(receipt, generation, fingerprints):
                return
            new_enable = receipt.get("generation") != generation
            receipt.update(generation=generation, skills=fingerprints, retry_at=time.time() + RETRY_FLOOR)
            try:
                markdown = render_commands(files)
            except (OSError, ValueError):
                receipt["error"] = "skills_unavailable"
            else:
                self.write_commands(receipt, markdown, new_enable)
            replace_json(self.commands_record, receipt)

    def write_commands(self, receipt, markdown, new_enable):
        digest = sha256(markdown.encode()).hexdigest()
        canvas_id = receipt.get("canvas_id")
        try:
            if self.pairing() != receipt["pairing"]:
                raise Refusal("Slack pairing changed")
            if canvas_id and new_enable and digest == receipt.get("digest"):
                if not self.canvas_resolves(receipt, canvas_id):
                    receipt.pop("canvas_id")
                    receipt.pop("digest")
                    canvas_id = None
            if canvas_id:
                if digest != receipt.get("digest"):
                    # A failed replacement may have changed the body anyway.
                    receipt.pop("digest", None)
                    receipt["error"] = "update_failed"
                    replace_json(self.commands_record, receipt)
                    self.edit_canvas(receipt, canvas_id, markdown)
            else:
                # Reserve the attempt before calling Slack. An ambiguous
                # create must not create more tabs on subsequent drains.
                receipt["error"] = "create_unconfirmed"
                replace_json(self.commands_record, receipt)
                result = self.api("canvases.create", {
                    "channel_id": receipt["pairing"]["SLACK_DM_CHANNEL_ID"],
                    "title": COMMANDS_TITLE,
                    "document_content": {"type": "markdown", "markdown": markdown},
                }, receipt)
                canvas_id = self.created_canvas_id(result)
                if self.canvas_attachment_failed(result):
                    receipt["error"] = "not_attached"
                    return
                receipt["canvas_id"] = canvas_id
        except DeliveryError as error:
            reason = str(error)
            receipt["retry_at"] = time.time() + max(RETRY_FLOOR, error.retry_after)
            if reason in CANVAS_GONE_ERRORS:
                receipt.pop("canvas_id", None)
            if reason == "missing_scope":
                receipt["error"] = reason
            elif reason in CANVAS_EXISTS_ERRORS or reason == "free_teams_cannot_create_standalone_canvases":
                receipt["error"] = "tab_limit"
            elif canvas_id or (reason not in AMBIGUOUS_CREATE_ERRORS and not reason.startswith("http_5")):
                receipt["error"] = "update_failed"
        except Refusal:
            receipt["error"] = "update_failed"
        else:
            receipt["digest"] = digest
            receipt.pop("error", None)
            receipt.pop("retry_at", None)

    def bearings_snapshot(self):
        fixture = os.environ.get("FM_SLACK_TEST_BEARINGS_SNAPSHOT")
        if fixture and os.environ.get("FM_SLACK_TEST_API"):
            return read_json(Path(fixture))
        env = {**os.environ, "FM_HOME": str(self.home)}
        for key in ("FM_ROOT_OVERRIDE", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE",
                    "FM_CONFIG_OVERRIDE", "FM_PROJECTS_OVERRIDE"):
            env.pop(key, None)
        return json.loads(subprocess.run(
            [str(Path(__file__).resolve().with_name("fm-bearings-snapshot.sh")), "--json", "--full-titles"],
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
            receipt = self.canvas_state(self.bearings_record, pairing)
            events = self.bearings_events()
            if not self.bearings_due(receipt, generation, events):
                return

            receipt.update(generation=generation, events=events)
            # Reserve the cadence before gathering or calling Slack. An
            # interrupted or ambiguous request is still an attempt.
            self.bearings_cooldown(receipt)
            replace_json(self.bearings_record, receipt)
            try:
                markdown = render_bearings(self.bearings_snapshot())
            except (OSError, subprocess.SubprocessError, ValueError, KeyError, AttributeError, TypeError):
                receipt["error"] = "snapshot_unavailable"
            else:
                self.write_bearings(receipt, markdown)
            replace_json(self.bearings_record, receipt)

    @staticmethod
    def bearings_cooldown(receipt, retry_after=0):
        now = time.time()
        receipt["next_check"] = now + max(BEARINGS_INTERVAL, retry_after)
        receipt["next_event_check"] = now + max(BEARINGS_DEBOUNCE, retry_after)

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
            result = self.api("conversations.canvases.create", {
                "channel_id": pairing["SLACK_DM_CHANNEL_ID"], "title": CANVAS_TITLE,
                "document_content": {"type": "markdown", "markdown": "Bearings will appear here."},
            }, receipt)
        except DeliveryError as error:
            if str(error) not in CANVAS_EXISTS_ERRORS:
                raise
        else:
            canvas_id = self.created_canvas_id(result)
            receipt["created"] = canvas_id
            receipt["created_generation"] = receipt.get("generation")
            replace_json(self.bearings_record, receipt)
            if not self.canvas_attachment_failed(result):
                return canvas_id
        return self.attached_canvas(receipt, pairing)

    @staticmethod
    def created_canvas_id(result):
        canvas_id = result.get("canvas_id")
        if not isinstance(canvas_id, str) or not CANVAS_ID.fullmatch(canvas_id):
            raise DeliveryError("invalid_canvas_receipt")
        return canvas_id

    @staticmethod
    def canvas_attachment_failed(result):
        warnings = (result.get("response_metadata") or {}).get("warnings") or []
        return (result.get("warning") == "failed_adding_canvas_to_tab"
                or "failed_adding_canvas_to_tab" in warnings)

    def attached_canvas(self, receipt, pairing):
        # Only the channel's own canvas record proves what the owner can open,
        # and only the canvas Firstmate created may have its body replaced.
        channel = pairing["SLACK_DM_CHANNEL_ID"]
        found = self.api("conversations.info", {"channel": channel}, receipt).get("channel") or {}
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
            found = self.api("files.info", {"file": canvas_id}, receipt).get("file") or {}
        except DeliveryError as error:
            if str(error) not in CANVAS_GONE_ERRORS:
                raise
            return False
        return found.get("id") == canvas_id

    def write_bearings(self, receipt, markdown):
        digest = sha256(markdown.encode()).hexdigest()
        pairing = receipt["pairing"]
        canvas_id = receipt.get("canvas_id")
        try:
            if self.pairing() != pairing:
                raise Refusal("Slack pairing changed")
            # Unchanged content still has to confirm the canvas is there: a
            # deleted one would otherwise never be noticed on a quiet home.
            if digest == receipt.get("digest"):
                if self.canvas_resolves(receipt, canvas_id):
                    receipt.pop("error", None)
                    return
                for key in ("canvas_id", "created", "created_generation", "digest"):
                    receipt.pop(key, None)
                canvas_id = None
            if not canvas_id:
                receipt.pop("error", None)
                canvas_id = self.open_canvas(receipt, pairing)
                if not canvas_id:
                    receipt.setdefault("error", "not_attached")
                    return
                receipt["canvas_id"] = canvas_id
                replace_json(self.bearings_record, receipt)

            if self.pairing() != pairing:
                raise Refusal("Slack pairing changed")
            # An interruption during replacement leaves the remote body
            # uncertain, even if the next snapshot renders the old digest.
            receipt.pop("digest", None)
            self.bearings_cooldown(receipt)
            replace_json(self.bearings_record, receipt)
            try:
                self.edit_canvas(receipt, canvas_id, markdown)
            except DeliveryError as error:
                if str(error) in CANVAS_GONE_ERRORS:
                    for key in ("canvas_id", "created", "created_generation"):
                        receipt.pop(key, None)
                raise
        except DeliveryError as error:
            self.bearings_cooldown(receipt, error.retry_after)
            receipt["error"] = "missing_scope" if str(error) == "missing_scope" else "update_failed"
        except Refusal:
            receipt["error"] = "update_failed"
        else:
            self.bearings_cooldown(receipt)
            receipt["digest"] = digest
            receipt.pop("error", None)

    def edit_canvas(self, receipt, canvas_id, markdown):
        if not isinstance(canvas_id, str) or not CANVAS_ID.fullmatch(canvas_id):
            raise Refusal("Slack canvas receipt is invalid")
        self.api("canvases.edit", {"canvas_id": canvas_id, "changes": [{
            "operation": "replace", "document_content": {"type": "markdown", "markdown": markdown},
        }]}, receipt)

    def canvas_status(self, title, path, errors, enable_errors):
        if not self.enabled() or not path.is_file():
            return
        try:
            receipt = self.canvas_state(path, self.pairing())
            error = receipt.get("error")
            if error in enable_errors and receipt.get("generation") != self.generation():
                return
            if error in errors:
                print(f"{title} canvas: {errors[error]}")
        except (OSError, Refusal, ValueError, AttributeError, TypeError):
            print(f"{title} canvas: status unavailable")

    def status(self):
        self.canvas_status(CANVAS_TITLE, self.bearings_record, BEARINGS_ERRORS, BEARINGS_ENABLE_ERRORS)
        self.canvas_status(COMMANDS_TITLE, self.commands_record, COMMANDS_ERRORS, COMMANDS_ENABLE_ERRORS)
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
            if log.get("terminal"):
                error = log.get("error")
                safe = isinstance(error, str) and re.fullmatch(r"[a-z_0-9]{1,40}", error)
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


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.set_defaults(message=None, origin=None, covers=[])
    commands = parser.add_subparsers(dest="command", required=True)
    post = commands.add_parser("post").add_subparsers(dest="kind", required=True)
    reply = post.add_parser("reply")
    reply.add_argument("message", type=message_number)
    reply.add_argument("--covers", type=message_numbers, metavar="M[,K...]")
    update = post.add_parser("update")
    update.add_argument("target")
    update.add_argument("--from", dest="origin", type=message_number)
    react = commands.add_parser("react")
    react.add_argument("message", type=message_number)
    react.add_argument("reaction", choices=REACTIONS)
    commands.add_parser("mirror").add_argument("mode", choices=("on", "off"))
    commands.add_parser("drain")
    commands.add_parser("bearings")
    commands.add_parser("commands")
    commands.add_parser("status")
    args = parser.parse_args()
    if args.message is not None:
        args.target = f"msg:{args.message}"
    elif args.command == "post":
        if not re.fullmatch(r"(task|decision):[A-Za-z0-9][A-Za-z0-9._:/-]*", args.target):
            parser.error("expected task:<id> or decision:<id>")
    return args


def main():
    args = parse_args()
    home = Path(os.environ.get("FM_HOME") or Path(__file__).resolve().parent.parent)
    mate = home / ".fm-secondmate-home"
    bridge = Slack(home)
    os.umask(0o077)
    try:
        if mate.exists() or mate.is_symlink():
            raise Refusal("the Slack bridge is primary-home only")
        if args.command == "status":
            bridge.status()
            return 0
        if not bridge.enabled():
            if args.command in {"drain", "bearings", "commands"}:
                return 0
            raise Refusal("Slack bridge is off")
        if args.command == "bearings":
            bridge.refresh_bearings()
            return 0
        if args.command == "commands":
            bridge.refresh_commands()
            return 0
        if args.command == "drain":
            bridge.schedule_bearings()
            bridge.schedule_commands()
        bridge.pending.mkdir(parents=True, exist_ok=True)
        with (bridge.state / "posting.lock").open("a", encoding="utf-8") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            if not bridge.enabled():
                raise Refusal("Slack bridge is off")
            if args.command == "drain":
                bridge.drain()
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
