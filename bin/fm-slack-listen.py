#!/usr/bin/env python3
"""Primary-home Slack Socket Mode listener and read-once inbox.

fm-procevent-slack.sh owns startup and one machine-wide source per Slack app.
python3 -I fm-slack-listen.py read N prints one private record as JSON.
The show verb reprints an already collected record, changing no state, so a
listed message outlives the turn that collected it.
The unanswered verb lists every retained current message without a confirmed
reply or a check requested after collection, oldest first, and marks one whose
reply is still queued, without collecting messages or contacting Slack.
All three leave out !skydive messages, which the listener handles itself.
The listener needs Python 3.10+ and the fm-slack-requirements.txt pins in
the private venv at state/slack/venv, shared with attended pairing.
fm-procevent-slack.sh verifies that interpreter and starts the socket with
it; no path here installs anything.
All sends and reactions go through fm-slack.sh. Slack text and credentials
never appear in a queued wake, the process-event output, or a process argument.
Owner images are best-effort during delivery and stored in state/slack/images.
The heartbeat expires handled records, suggested-reply offers, and
unreferenced images after 30 days; the enable and disable switch runs
that same pass through the sweep verb, so retention does not depend on
a live listener.
"""

import asyncio
from contextlib import contextmanager, suppress
from dataclasses import dataclass
from datetime import datetime
from decimal import Decimal
import fcntl
from hashlib import sha256
from http.client import HTTPException
import json
import os
from pathlib import Path
import re
from secrets import token_hex
import signal
import stat
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


BIN = Path(__file__).resolve().parent
# The Socket Mode entry point uses -I. Import only from the trusted code tree.
sys.dont_write_bytecode = True
sys.path.insert(0, str(BIN))
from fm_slack_commands import command_files, render as render_commands
import fm_skydive_typing as skydive

MAX_AGE = 90
SKEW = 300
RETENTION = 24 * 60 * 60
LOCAL_RETENTION = 30 * 24 * 60 * 60
QUEUE_MAX_AGE = 4 * 60 * 60
RETENTION_SWEEP_INTERVAL = 60 * 60
HEARTBEAT = 10
MISSED_BEATS = 3
POLL = 2
MAX_WAKE_BACKOFF = 30
MAX_ATTACHMENTS = 10
IMAGE_DOWNLOADS = 2
MAX_IMAGE_BYTES = 20_000_000
IMAGE_IDLE_SECONDS = 15
IMAGE_TOTAL_SECONDS = 120
IMAGE_EXTENSIONS = {"gif": "gif", "jpeg": "jpg", "png": "png", "webp": "webp"}
IMAGE_NOTICE = "[Slack image: "
# Slack's wire timestamps are decimal strings. Keep their precision for replay
# identity and comparisons across a connection or enable boundary.
TIMESTAMP = re.compile(r"[1-9][0-9]{0,11}\.[0-9]{6}")
IDS = {
    "SLACK_WORKSPACE_ID": re.compile(r"T[A-Z0-9]{1,31}"),
    "SLACK_APP_ID": re.compile(r"A[A-Z0-9]{1,31}"),
    "SLACK_OWNER_USER_ID": re.compile(r"[UW][A-Z0-9]{1,31}"),
    "SLACK_DM_CHANNEL_ID": re.compile(r"D[A-Z0-9]{1,31}"),
}
EVENT_ID = re.compile(r"Ev[A-Za-z0-9]{1,80}")
FILE_ID = re.compile(r"F[A-Z0-9]{1,31}")
NUMBER = re.compile(r"[1-9][0-9]{0,17}")
SUGGESTION_ID = re.compile(r"[0-9a-f]{32}")
SUGGESTION_VALUE = re.compile(r"([0-9a-f]{32}):(0|[1-9][0-9]?)")
CLICK_GONE = "That suggested reply is no longer available. Send the text as a message if you still need it."
CLICK_USED = "That suggestion was already used. Send the text as a message if you need it again."
TYPE_IT_YOURSELF = "Send that !skydive command as your own message in this chat. Nothing was done in Skydive."
CLICK_PENDING = ("A click on this suggestion is already being handled."
                 " If it isn't accepted, you can try again.")
LINK = re.compile(r"<((?:https?://|mailto:|tel:)[^<>|\s]+)(?:\|[^<>]*)?>")
ENTITIES = {"&amp;": "&", "&lt;": "<", "&gt;": ">"}
SUBTYPES = ("file_share", "thread_broadcast")


class Refused(Exception):
    """Expected, safe-to-display local refusal."""


class Disconnected(Exception):
    """The socket can no longer safely admit a new turn."""


class SlackError(Exception):
    """Report a generic transport diagnostic without Slack response bytes."""


class ImageRefused(Exception):
    """A short attachment notice safe to include in the collected text."""


class RateLimited(SlackError):
    def __init__(self, seconds):
        super().__init__("Slack rate limit reached.")
        self.seconds = seconds


def now():
    return Decimal(time.time_ns()).scaleb(-9)


def slash_help():
    try:
        files = command_files()
    except OSError:
        files = ()
    return render_commands(files, slash=True)


@dataclass(frozen=True)
class SlashCommand:
    event_id: str
    text: str
    received: Decimal


@dataclass(frozen=True)
class Pairing:
    workspace: str
    app: str
    owner: str
    dm: str

    @classmethod
    def load(cls, path):
        values = {}
        for line in path.read_text().splitlines():
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            name, sep, value = line.partition("=")
            if not sep or name not in IDS or name in values or not IDS[name].fullmatch(value):
                raise Refused("Invalid Slack pairing config.")
            values[name] = value
        if values.keys() != IDS.keys():
            raise Refused("Incomplete Slack pairing config.")
        return cls(*(values[key] for key in IDS))

    def envelope_message(self, envelope):
        payload = envelope.get("payload")
        if not isinstance(payload, dict) or envelope.get("type") != "events_api":
            return None, None
        event_id = payload.get("event_id")
        if (payload.get("type") != "event_callback"
                or payload.get("team_id") != self.workspace
                or payload.get("api_app_id") != self.app
                or payload.get("is_ext_shared_channel")
                or not isinstance(event_id, str) or not EVENT_ID.fullmatch(event_id)):
            return None, None
        event = payload.get("event")
        if (not isinstance(event, dict) or event.get("channel") != self.dm
                or event.get("channel_type") != "im"
                or event.get("team", self.workspace) != self.workspace
                or event.get("source_team", self.workspace) != self.workspace):
            return None, None
        return self.message(event, event_id)

    def owner_record(self, ts, event_id, text=""):
        return {"slack_event_id": event_id, "slack_ts": ts, "channel": self.dm,
                "thread_ts": ts, "user": self.owner, "text": text}

    def interactive(self, payload):
        # The owner clicking in the paired DM: an explanation may be sent back.
        if not isinstance(payload, dict) or payload.get("type") != "block_actions":
            return False
        team, user = payload.get("team"), payload.get("user")
        channel, container = payload.get("channel", {}), payload.get("container")
        return (all(isinstance(field, dict) for field in (team, user, channel, container))
                and payload.get("api_app_id") == self.app and team.get("id") == self.workspace
                and user.get("id") == self.owner and user.get("team_id", self.workspace) == self.workspace
                and channel.get("id", self.dm) == self.dm and container.get("channel_id") == self.dm)

    def pressed(self, payload):
        """(action, value, posted, thread, sent) of one button on a message, or None."""
        container, message = payload["container"], payload.get("message", {})
        actions = payload.get("actions")
        if (not isinstance(message, dict) or container.get("type") != "message"
                or container.get("is_ephemeral") or container.get("is_app_unfurl")
                or not isinstance(actions, list) or len(actions) != 1):
            return None
        action = actions[0]
        if not isinstance(action, dict) or action.get("type") != "button":
            return None
        name, value = action.get("action_id"), action.get("value")
        sent, posted = action.get("action_ts"), container.get("message_ts")
        thread = message.get("thread_ts", container.get("thread_ts"))
        if (not isinstance(name, str) or not isinstance(value, str)
                or not all(isinstance(ts, str) and TIMESTAMP.fullmatch(ts) for ts in (sent, posted))
                or posted != message.get("ts", posted) or thread != container.get("thread_ts", thread)
                or Decimal(posted) > Decimal(sent)):
            return None
        return name, value, posted, thread, sent

    def button(self, payload):
        name, value, *rest = self.pressed(payload) or (None, "")
        key = SUGGESTION_VALUE.fullmatch(value)
        if not key or name != f"fm_suggest_reply_{key[2]}":
            return None
        return key[1], int(key[2]), *rest

    def fields(self):
        return dict(zip(IDS, (self.workspace, self.app, self.owner, self.dm)))

    def message(self, event, event_id=None):
        # History omits channel and channel_type. Its caller makes the query
        # against the pinned DM with the workspace-checked bot credential.
        # Owner messages return (record fields, refusal reason); anything this
        # bridge must not touch at all returns (None, None).
        ts = event.get("ts")
        if (event.get("type") != "message" or event.get("user") != self.owner
                or not isinstance(ts, str) or not TIMESTAMP.fullmatch(ts)
                or any(key in event for key in ("bot_id", "bot_profile", "app_id", "edited",
                                                "hidden", "message", "previous_message"))):
            return None, None
        fields = self.owner_record(ts, event_id)
        thread, text = event.get("thread_ts", ts), event.get("text")
        shared = event.get("files") if isinstance(event.get("files"), list) else ()
        if (event.get("subtype") not in (None, *SUBTYPES)
                or not isinstance(thread, str) or not TIMESTAMP.fullmatch(thread)
                or Decimal(thread) > Decimal(ts) or not isinstance(text, str)
                or not (text.strip() or shared)):
            return fields, "unsupported"
        clean = re.sub(r"&(?:amp|lt|gt);", lambda match: ENTITIES[match[0]], LINK.sub(r"\1", text))
        if skydive.is_command(text):
            # Only this path, a message the owner typed, can fill this field.
            fields["skydive"] = skydive.request(event)
        elif shared:
            # Only the live bridge uses this metadata. It never enters the inbox.
            fields["files"] = shared
        fields.update(thread_ts=thread, text=clean)
        return fields, None


def read_json(path, default=None):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return default


def answered_messages(outbox, timestamps_by_number):
    answered, legacy_numbers = set(), set()
    with suppress(FileNotFoundError), outbox.open(encoding="utf-8") as stream:
        for line in stream:
            # A concurrent append can leave an incomplete tail in this scan.
            if not line.endswith("\n"):
                break
            try:
                receipt = json.loads(line)
            except ValueError:
                continue
            if not isinstance(receipt, dict) or not receipt.get("ts") or "error" in receipt:
                continue
            target = receipt.get("target")
            if receipt.get("kind") == "post":
                if "reply_to" not in receipt:
                    # Older posts identify only the primary message by number.
                    if isinstance(target, str) and target.startswith("msg:"):
                        legacy_numbers.add(target[4:])
                elif isinstance(receipt["reply_to"], list):
                    answered.update(ts for ts in receipt["reply_to"] if isinstance(ts, str))
            elif receipt.get("kind") == "reaction" and isinstance(receipt["ts"], str):
                if receipt.get("reaction") == "check" and receipt.get("checked_after_read") is True:
                    answered.add(receipt["ts"])
                elif "reaction" not in receipt:
                    # A legacy standalone reaction uses its own message as
                    # target. Only a reply's covered checks use another target,
                    # and they are attempted after posting the full reply.
                    primary_ts = timestamps_by_number.get(target) if isinstance(target, str) else None
                    if primary_ts and primary_ts != receipt["ts"]:
                        answered.add(receipt["ts"])
    return answered, legacy_numbers


def queued_replies(spool):
    timestamps = set()
    for path in spool.glob("*.json"):
        with suppress(OSError, ValueError):
            job = read_json(path, {})
            if isinstance(job, dict) and job.get("parts") and isinstance(job.get("answers"), list):
                timestamps.update(ts for ts in job["answers"] if isinstance(ts, str))
    return timestamps


def atomic_write(path, payload):
    fd, name = tempfile.mkstemp(dir=path.parent, prefix="." + path.name + ".")
    try:
        with os.fdopen(fd, "w") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(name, path)
        with directory_fd(path.parent) as directory:
            os.fsync(directory)
    finally:
        Path(name).unlink(missing_ok=True)


def write_json(path, value):
    atomic_write(path, json.dumps(value, ensure_ascii=True, separators=(",", ":")) + "\n")


@contextmanager
def directory_fd(path, *, dir_fd=None):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=dir_fd)
    try:
        yield fd
    finally:
        os.close(fd)


def private_directory(path):
    path.mkdir(mode=0o700, exist_ok=True)
    require_private_directory(path.lstat())


def require_private_directory(metadata):
    if not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid != os.getuid() or metadata.st_mode & 0o077:
        raise Refused("Slack state directory must be private.")


def entry_stat(directory, name):
    with suppress(FileNotFoundError):
        return os.stat(name, dir_fd=directory, follow_symlinks=False)
    return None


def attachment_notice(reason):
    return f"[Slack attachment not delivered: {reason}]"


def message_text(text, notices):
    return "\n".join([text, *notices] if text.strip() else notices)


def image_destination(file, directory):
    if not isinstance(file, dict) or not isinstance(file.get("mimetype"), str):
        raise ImageRefused("file details unavailable")
    mime_type = file["mimetype"]
    if not mime_type.startswith("image/"):
        raise ImageRefused("non-image file")
    suffix = IMAGE_EXTENSIONS.get(mime_type[6:])
    if suffix is None:
        raise ImageRefused(f"{mime_type} is not a viewable image")
    if file.get("is_external") or file.get("mode") == "external":
        raise ImageRefused("external file")
    size = file.get("size")
    if type(size) is int and size > MAX_IMAGE_BYTES:
        raise ImageRefused("image exceeds 20 MB")
    file_id = file.get("id")
    if not isinstance(file_id, str) or not FILE_ID.fullmatch(file_id):
        raise ImageRefused("invalid file ID")
    return directory / f"{file_id}.{suffix}"


def downloaded_image(name):
    # download_image stages bytes as ".<published name>.<random>" and publishes
    # them under the published name. Nothing else writes this directory.
    published = name[1:].rsplit(".", 1)[0] if name.startswith(".") else name
    file_id, suffix = os.path.splitext(published)
    return bool(FILE_ID.fullmatch(file_id)) and suffix[1:] in IMAGE_EXTENSIONS.values()


def slack_file_url(url):
    if not isinstance(url, str) or re.search(r"[\x00-\x20\x7f\\]", url):
        return False
    try:
        parts = urlsplit(url)
        return (parts.scheme == "https" and parts.username is None
                and parts.port in (None, 443) and not parts.fragment
                and parts.hostname == "files.slack.com")
    except ValueError:
        return False


class Inbox:
    def __init__(self, home, config, state):
        if os.path.lexists(home / ".fm-secondmate-home"):
            raise Refused("Slack is available in the primary home only.")
        self.pair_path = config / "slack-bridge.env"
        self.marker = config / "slack-bridge.enabled"
        self.root = state / "slack"
        self.messages = self.root / "inbox"
        self.images = (self.root / "images").absolute()
        self.status_path = self.root / "status.json"
        self.binding = self.root / "threads.json"
        self.sequence = self.root / "next-id"
        self.marks = self.root / "marks"
        self.generation = self.root / "generation"

    def enabled(self):
        try:
            before = self.marker.lstat()
            if not stat.S_ISREG(before.st_mode):
                return None
            generation = self.generation.read_text().strip()
            after = self.marker.lstat()
        except FileNotFoundError:
            return None
        if not NUMBER.fullmatch(generation) or before != after:
            return None
        return int(generation), Decimal(before.st_mtime_ns).scaleb(-9)

    @contextmanager
    def locked(self):
        with directory_fd(self.messages) as fd:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield

    def prepare(self):
        with suppress(FileExistsError):
            self.root.parent.mkdir(parents=True, mode=0o700)
        private_directory(self.root)
        private_directory(self.messages)
        private_directory(self.marks)

    def mark(self, number, name):
        private_directory(self.marks)
        atomic_write(self.marks / f"{number}.{name}", "")

    def unmark(self, number, name):
        (self.marks / f"{number}.{name}").unlink(missing_ok=True)

    def marked(self, number, name):
        return (self.marks / f"{number}.{name}").exists()

    def marks_named(self, name):
        return sorted(int(path.stem) for path in self.marks.glob(f"*.{name}")
                      if NUMBER.fullmatch(path.stem))

    def numbers(self):
        return (int(path.stem) for path in self.messages.glob("*.json")
                if NUMBER.fullmatch(path.stem))

    def bindings(self):
        try:
            bound = read_json(self.binding, {})
        except ValueError:
            bound = None
        bound = bound if isinstance(bound, dict) else {}
        enabled = self.enabled()
        if not enabled:
            return bound
        asks = self.root / "asks"
        if asks.is_symlink():
            return bound
        active, closed = {}, {}
        for path in asks.glob("*.json"):
            if path.is_symlink():
                continue
            with suppress(OSError, ValueError, TypeError):
                ask = read_json(path, {})
                if (isinstance(ask, dict) and ask.get("generation") == enabled[0]
                        and ask.get("state") in {"sent", "closed"}
                        and ask.get("expires", 0) > time.time() and isinstance(ask.get("ask"), str)
                        and isinstance(ask.get("thread_ts"), str)):
                    target = active if ask["state"] == "sent" else closed
                    target[f"ask:{ask['ask']}"] = ask["thread_ts"]
        # A follow-up in a closed standalone ask's thread keeps its context
        # unless a new open ask is now waiting for an answer there.
        active_threads = set(active.values())
        bound.update({key: thread for key, thread in closed.items() if thread not in active_threads})
        bound.update(active)
        return bound

    def records(self):
        # A sweep can retire a record between the lazy scan and this read.
        # An unreadable record must not hold up other admitted turns.
        for number in self.numbers():
            with suppress(OSError, ValueError):
                record = self.get(number)
                if isinstance(record, dict) and record.get("n") == number:
                    yield record

    def expire(self, cutoff):
        # A saved record can only ever be collected by the generation that
        # admitted it, so any other generation's saved records are expirable.
        live = self.enabled()
        # Anchor every cleanup operation to open directories. A redirected
        # directory or entry must never send cleanup outside them.
        with (directory_fd(self.root) as root,
              directory_fd("inbox", dir_fd=root) as messages,
              directory_fd("marks", dir_fd=root) as marks):
            for directory in (root, messages, marks):
                require_private_directory(os.fstat(directory))
            fcntl.flock(messages, fcntl.LOCK_EX | fcntl.LOCK_NB)
            keep_images = self.expire_records(messages, marks, cutoff, live[0] if live else None)
            self.expire_images(root, keep_images, cutoff)
            self.expire_offers(root, cutoff)

    def expire_records(self, messages, marks, cutoff, live):
        keep_images = set()
        with os.scandir(messages) as entries:
            for entry in entries:
                # atomic_write stages a record as ".<published name>.<random>";
                # an orphaned stage is unreachable, so it owns no mark.
                if entry.name.startswith("."):
                    staged, suffix = os.path.splitext(entry.name[1:].rsplit(".", 1)[0])
                    if suffix == ".json" and NUMBER.fullmatch(staged):
                        metadata = entry_stat(messages, entry.name)
                        if (metadata is not None and stat.S_ISREG(metadata.st_mode)
                                and metadata.st_mtime < cutoff):
                            with suppress(FileNotFoundError):
                                os.unlink(entry.name, dir_fd=messages)
                    continue
                number, suffix = os.path.splitext(entry.name)
                if suffix != ".json" or not NUMBER.fullmatch(number) or not entry.is_file(follow_symlinks=False):
                    continue
                record = metadata = None
                try:
                    fd = os.open(entry.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=messages)
                    with os.fdopen(fd, encoding="utf-8") as handle:
                        metadata = os.fstat(handle.fileno())
                        if not stat.S_ISREG(metadata.st_mode):
                            continue
                        record = json.load(handle)
                except (OSError, ValueError):
                    metadata = entry_stat(messages, entry.name)
                notices = record.get("attachment_notices", []) if isinstance(record, dict) else None
                # A record the sweep cannot read can never be collected either,
                # so it expires on age alone and holds no image back.
                if (isinstance(record, dict) and record.get("n") == int(number)
                        and isinstance(notices, list)):
                    dead = record.get("generation") != live
                    handled = dead or record.get("state") in ("read", "refused")
                    owed = not dead and entry_stat(marks, f"{number}.unreported") is not None
                else:
                    notices, handled, owed = (), True, False
                if metadata is None or not stat.S_ISREG(metadata.st_mode):
                    continue
                if handled and not owed and metadata.st_mtime < cutoff:
                    os.unlink(entry.name, dir_fd=messages)
                    for name in (f"{number}.waked", f"{number}.unreported"):
                        mark = entry_stat(marks, name)
                        if mark is not None and stat.S_ISREG(mark.st_mode):
                            with suppress(FileNotFoundError):
                                os.unlink(name, dir_fd=marks)
                    continue
                # The listener that wrote the notice may spell the home
                # differently, so only the file name is comparable.
                keep_images.update(os.path.basename(notice[len(IMAGE_NOTICE):-1]) for notice in notices
                                   if isinstance(notice, str) and notice.startswith(IMAGE_NOTICE)
                                   and notice.endswith("]"))
        return keep_images

    def expire_images(self, root, keep_images, cutoff):
        if entry_stat(root, "images") is None:
            return
        with directory_fd("images", dir_fd=root) as images:
            require_private_directory(os.fstat(images))
            # A download stages its bytes before taking this lock to publish.
            fcntl.flock(images, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with os.scandir(images) as entries:
                for entry in entries:
                    if entry.name in keep_images or not downloaded_image(entry.name):
                        continue
                    metadata = entry_stat(images, entry.name)
                    if metadata is None or not stat.S_ISREG(metadata.st_mode) or metadata.st_mtime >= cutoff:
                        continue
                    with suppress(FileNotFoundError):
                        os.unlink(entry.name, dir_fd=images)

    def expire_offers(self, root, cutoff):
        if entry_stat(root, "suggested-replies") is None:
            return
        with directory_fd("suggested-replies", dir_fd=root) as offers:
            require_private_directory(os.fstat(offers))
            with os.scandir(offers) as entries:
                for entry in entries:
                    name, suffix = os.path.splitext(entry.name)
                    if suffix != ".json" or not SUGGESTION_ID.fullmatch(name):
                        continue
                    metadata = entry_stat(offers, entry.name)
                    if metadata and stat.S_ISREG(metadata.st_mode) and metadata.st_mtime < cutoff:
                        with suppress(FileNotFoundError):
                            os.unlink(entry.name, dir_fd=offers)

    def offer(self, offer_id):
        try:
            with directory_fd(self.root / "suggested-replies") as offers:
                require_private_directory(os.fstat(offers))
                fd = os.open(f"{offer_id}.json", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=offers)
                with os.fdopen(fd, encoding="utf-8") as stream:
                    if stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                        return json.load(stream)
        except (OSError, ValueError, Refused):
            pass
        return None

    def put(self, record):
        write_json(self.messages / f"{record['n']}.json", record)

    def stage(self, name, enable, pairing, job):
        # The outbox owns every send; a click only leaves it work to apply.
        if self.enabled() != enable or Pairing.load(self.pair_path) != pairing:
            return
        pending = self.root / "pending-posts"
        private_directory(pending)
        write_json(pending / name, {"generation": enable[0], "pairing": pairing.fields(),
                                    "channel": pairing.dm, **job})

    def transition(self, record, enable, pairing=None):
        # Publish each transition under its own name before committing the
        # record. The sender snapshots it under the same short inbox lock.
        # A retry can never overwrite a newer transition's job.
        if "button" in record and enable and record["generation"] == enable[0]:
            number = record["n"]
            state = record["state"]
            suffix = "" if state == "read" else f"-{state}"
            self.stage(f"button-{number:024d}{suffix}.json", enable, pairing or Pairing.load(self.pair_path),
                       {"button_record": number, "button_state": state, "target": f"button:{number}"})
        self.put(record)

    def note(self, text, enable, pairing):
        self.stage(f"note-{time.time_ns():024d}.json", enable, pairing,
                   {"note_text": text, "target": "note", "user": pairing.owner})

    def save(self, message, enable, reason, *, button_pairing=None, queued=False):
        # One listener owns admission; the directory lock serializes saves and
        # collect/refusal across processes. A reserved number may be skipped.
        with self.locked():
            if self.enabled() != enable:
                return None
            if button_pairing is not None and Pairing.load(self.pair_path) != button_pairing:
                return None
            try:
                next_id = self.sequence.read_text().strip()
            except FileNotFoundError:
                next_id = "1"
            if not NUMBER.fullmatch(next_id):
                raise Refused("Invalid Slack message sequence.")
            number = max(int(next_id), max(self.numbers(), default=0) + 1)
            atomic_write(self.sequence, str(number + 1) + "\n")
            matches = [key.split(":", 1) for key, thread in self.bindings().items()
                       if key.startswith(("task:", "decision:", "routine:", "ask:")) and thread == message["thread_ts"]]
            matches = [match for match in matches if match[0] == "ask"] or matches
            kind, bound_id = matches[0] if len(matches) == 1 else (None, None)
            record = {
                **message,
                "n": number,
                "generation": enable[0],
                "saved_at": float(now()),
                "state": "refused" if reason else "saved",
                "refuse_reason": reason,
                "bound_kind": kind,
                "bound_id": bound_id,
            }
            if len(matches) > 1 and matches[0][0] == "ask":
                record["ask_ids"] = sorted(match[1] for match in matches)
            if queued and not reason:
                record["wake_due"] = 0
            self.transition(record, enable, button_pairing)
            if reason == "offline-unreported":
                self.mark(number, "unreported")
            return record

    def get(self, number):
        path = self.messages / f"{number}.json"
        return None if path.is_symlink() else read_json(path)

    def update_attachments(self, number, enable, notices):
        with self.locked():
            record = self.get(number)
            if self.enabled() == enable and record and record["state"] == "saved":
                record["attachment_notices"] = notices
                self.put(record)

    def change(self, number, expected, state, reason=None):
        with self.locked():
            record = self.get(number)
            if not record or record["state"] != expected:
                return False
            record.update(state=state, refuse_reason=reason)
            self.transition(record, self.enabled())
            return True

    def advance_typing(self, number, expected, state, enable=None, **fields):
        """Durably move a !skydive record on, or return None if it is elsewhere."""
        with self.locked():
            record = self.get(number)
            if (not record or record["skydive"].get("state") != expected
                    or (enable is not None and self.enabled() != enable)):
                return None
            record["state"] = "read"
            record["skydive"].update(fields, state=state)
            self.put(record)
            return record

    def answer_box(self, number, token, choice, enable):
        """Use up the owner's one answer about other text in Skydive's box, or return why it no longer counts.

        "replace" also returns the message to "attempting". It was surely not
        sent before, and from here on it again never goes back.
        """
        with self.locked():
            record = self.get(number)
            request = (record or {}).get("skydive") or {}
            box = request.get("box") or {}
            if (self.enabled() != enable or not box or record["generation"] != enable[0]
                    or box["token"] != token or box.get("answer") == "unasked"):
                return skydive.GONE
            if box.get("answer"):
                return skydive.USED
            if request["state"] != "replied":
                return skydive.GONE
            # The newer one may be the same job, sent again by hand. Presses of one Continue send once in all.
            if choice == "replace" and any(
                    skydive.maybe_typed(other["skydive"])
                    and (Decimal(other["slack_ts"]) > Decimal(record["slack_ts"])
                         or "stop" in request and other["skydive"].get("stop") == request["stop"])
                    for other in self.records() if other["generation"] == enable[0] and "skydive" in other):
                return skydive.NEWER
            box["answer"] = choice
            if choice == "replace":
                for key in ("outcome", "reason", "detail", "finished_at", "watched"):
                    request.pop(key, None)
                request.update(state="attempting", attempted_at=time.time())
            self.put(record)
            return None

    def press_continue(self, number, enable):
        """Use up the owner's one click on Continue for a stop, or return why it no longer counts.

        The click's own record then goes on as a !skydive message that is being sent.
        """
        with self.locked(), skydive.last_stop(self.root) as stop:
            record = self.get(number)
            if (self.enabled() != enable or not record or record["state"] != "saved"
                    or stop.get("token") != record["skydive"]["stop"] or stop["generation"] != enable[0]):
                return skydive.CONTINUE_GONE
            if "used" in stop:
                return skydive.CONTINUE_USED
            if any(skydive.sent_since(stop, other["n"], other["skydive"])
                   for other in self.records() if other["generation"] == enable[0] and "skydive" in other):
                return skydive.NEWER
            stop["used"] = record["n"]
            record["state"] = "read"
            record["skydive"].update(state="attempting", attempted_at=time.time())
            self.put(record)
            return None

    @staticmethod
    def delivery_expired(record):
        return "wake_due" in record and time.time() - record["saved_at"] >= QUEUE_MAX_AGE

    def retry(self, number, enable):
        with self.locked():
            record = self.get(number)
            if not record or record["state"] != "saved" or self.enabled() != enable:
                return None
            delay = min(record.get("wake_backoff", 1) * 2, MAX_WAKE_BACKOFF)
            record.update(wake_backoff=delay, wake_due=time.time() + delay)
            self.put(record)
            return record

    def uncollectable(self, record, enabled):
        sent = Decimal(record["slack_ts"])
        if record["generation"] != enabled[0] or sent < enabled[1]:
            return "previous-enable"
        age = now() - sent
        if age < -SKEW:
            return "expired"
        # An admitted turn stays the session's for its whole delivery window,
        # waked or not. A record an older listener admitted carries no window
        # and lapses on admission age alone once no wake has reached a session.
        if "wake_due" in record:
            if self.delivery_expired(record):
                return "expired"
        elif age > MAX_AGE and not self.marked(record["n"], "waked"):
            return "expired"
        return None

    def can_wake(self, number):
        enabled = self.enabled()
        record = self.get(number) if enabled else None
        return (record and record["state"] == "saved" and "skydive" not in record
                and not self.uncollectable(record, enabled) and self.enabled() == enabled)

    def unanswered(self):
        enabled = self.enabled()
        if not enabled:
            return
        pairing = Pairing.load(self.pair_path)
        now_s = time.time()
        rows = []
        for number in self.numbers():
            path = self.messages / f"{number}.json"
            try:
                metadata = path.lstat()
                if not stat.S_ISREG(metadata.st_mode):
                    continue
                record = self.get(number)
            except (FileNotFoundError, ValueError):
                continue
            if not isinstance(record, dict) or record.get("n") != number:
                continue
            if (record.get("generation") != enabled[0] or record.get("channel") != pairing.dm
                    or record.get("user") != pairing.owner or record.get("state") not in ("saved", "read")
                    or "skydive" in record):
                continue
            text, timestamp = record.get("text"), record.get("slack_ts")
            # A suggestion click is answered on the bot message that carried
            # the button, the same target bin/fm-slack-post.py records.
            answer_ts = record.get("reaction_ts") or timestamp
            if (not isinstance(text, str) or not isinstance(timestamp, str)
                    or not TIMESTAMP.fullmatch(timestamp) or not isinstance(answer_ts, str)
                    or not TIMESTAMP.fullmatch(answer_ts)):
                continue
            age = int(max(0, now_s - float(timestamp)))
            # One line of readable owner text: control characters become spaces
            # here, while fm-wake-drain.sh owns the cut and its shared marker.
            preview = " ".join(re.sub(r"[\x00-\x1f\x7f-\x9f]", " ", text).split())
            if record.get("attachment_notices"):
                # Local attachment paths belong to collection, never the drain.
                preview = " ".join(filter(None, (preview, "[Slack attachment]")))
            rows.append((number, timestamp, answer_ts, record["state"], age, preview))
        if not rows:
            return
        # Send order, the same key queued delivery uses, so the session handles
        # the owner's turns in the order the owner sent them.
        rows.sort(key=lambda row: (Decimal(row[1]), row[0]))
        timestamps_by_number = {f"msg:{number}": ts for number, _, ts, _, _, _ in rows}
        answered, legacy_numbers = answered_messages(self.root / "outbox.jsonl", timestamps_by_number)
        queued = queued_replies(self.root / "pending-posts")
        lines = []
        for number, _, ts, state, age, preview in rows:
            if ts in answered or str(number) in legacy_numbers:
                continue
            if ts in queued:
                state += ", reply queued"
            lines.append(f"Slack DM {number} ({state}, age {age}s): {preview}")
        if lines and self.enabled() == enabled:
            print("UNANSWERED SLACK DMS: handle oldest first")
            print("\n".join(lines))

    def collect(self, number):
        if not self.enabled():
            raise Refused("Slack is switched off.")
        with self.locked():
            enabled = self.enabled()
            if not enabled:
                raise Refused("Slack is switched off.")
            record = self.get(number)
            if not record or record["state"] != "saved":
                raise Refused("Slack message is unavailable or was already read.")
            if "skydive" in record:
                raise Refused("That Slack message is for Skydive only.")
            reason = self.uncollectable(record, enabled)
            if self.enabled() != enabled:
                raise Refused("Slack switched off during collection.")
            record.update(state="refused" if reason else "read", refuse_reason=reason)
            self.transition(record, enabled)
            if reason:
                if reason != "previous-enable":
                    self.mark(number, "unreported")
                raise Refused(f"Slack message refused ({reason}).")
            if self.enabled() != enabled:
                raise Refused("Slack switched off during collection.")
            return self.presented(record)

    def presented(self, record):
        record.pop("attachment_images", None)
        notices = record.pop("attachment_notices", None)
        if notices:
            record["text"] = message_text(record["text"], notices)
        return record

    def show(self, number):
        enabled = self.enabled()
        record = self.get(number) if enabled else None
        if (not isinstance(record, dict) or record.get("generation") != enabled[0]
                or record.get("state") != "read" or "skydive" in record):
            raise Refused("Slack message is unavailable or was not collected.")
        return self.presented(record)

    def status(self, *, connected, swept=True):
        write_json(self.status_path,
                   {"pid": os.getpid(), "heartbeat_at": int(now()), "connected": connected,
                    "retention_swept": swept})


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Slack:
    def __init__(self, app_token, bot_token):
        self.app_token = app_token
        self.bot_token = bot_token

    def download_image(self, url, path):
        if not slack_file_url(url):
            raise ImageRefused("Slack download URL unavailable")
        request = Request(url, headers={"Authorization": "Bearer " + self.bot_token})
        try:
            private_directory(path.parent)
            deadline = time.monotonic() + IMAGE_TOTAL_SECONDS
            with build_opener(NoRedirect).open(request, timeout=IMAGE_IDLE_SECONDS) as response:
                if response.status != 200 or not response.headers.get_content_type().startswith("image/"):
                    raise ImageRefused("unexpected download response")
                length = response.headers.get("Content-Length")
                length = int(length) if length is not None else None
                if length is not None and length > MAX_IMAGE_BYTES:
                    raise ImageRefused("image exceeds 20 MB")
                fd, name = tempfile.mkstemp(dir=path.parent, prefix="." + path.name + ".")
                try:
                    with os.fdopen(fd, "wb") as output:
                        received = 0
                        while time.monotonic() < deadline:
                            chunk = response.read1(min(64 * 1024, MAX_IMAGE_BYTES + 1 - received))
                            if not chunk:
                                break
                            received += len(chunk)
                            if received > MAX_IMAGE_BYTES:
                                raise ImageRefused("image exceeds 20 MB")
                            output.write(chunk)
                        else:
                            raise ImageRefused("download timed out")
                        if not received or (length is not None and received != length):
                            raise ImageRefused("incomplete download")
                    with directory_fd(path.parent) as directory:
                        fcntl.flock(directory, fcntl.LOCK_EX)
                        os.replace(name, path)
                finally:
                    Path(name).unlink(missing_ok=True)
        except HTTPError as error:
            with error:
                if error.code in (401, 403):
                    raise ImageRefused("download denied (check files:read)") from None
                raise ImageRefused("download failed") from None
        except TimeoutError:
            raise ImageRefused("download timed out") from None
        except (OSError, HTTPException, Refused, ValueError):
            raise ImageRefused("download failed") from None

    def request(self, method, arguments, *, app=False):
        request = Request("https://slack.com/api/" + method, data=urlencode(arguments).encode(),
                          headers={"Authorization": "Bearer " + (self.app_token if app else self.bot_token)})
        try:
            with build_opener(NoRedirect).open(request, timeout=10) as response:
                result = json.loads(response.read(4 * 1024 * 1024))
            if isinstance(result, dict) and result.get("ok") is True:
                return result
        except HTTPError as error:
            with error:
                if error.code == 429:
                    delay = error.headers.get("Retry-After", "")
                    raise RateLimited(max(1, int(delay)) if delay.isdecimal() else 30) from None
        except (OSError, ValueError):
            pass
        raise SlackError(f"Slack {method} failed.")

    async def open(self, pairing):
        auth = await asyncio.to_thread(self.request, "auth.test", {})
        if auth.get("team_id") != pairing.workspace or not auth.get("bot_id"):
            raise SlackError("Slack bot credential does not match the paired workspace.")
        result = await asyncio.to_thread(self.request, "apps.connections.open", {}, app=True)
        url = result.get("url")
        if isinstance(url, str):
            parts = urlsplit(url)
            if parts.scheme == "wss" and parts.hostname and parts.hostname.endswith(".slack.com") \
                    and not parts.username and not parts.password and parts.port in (None, 443):
                return url
        raise SlackError("Slack returned an invalid Socket Mode URL.")

    async def pages(self, method, arguments):
        cursor = ""
        seen = set()
        while True:
            try:
                page = await asyncio.to_thread(self.request, method, {**arguments, "cursor": cursor, "limit": 200})
            except RateLimited as error:
                await asyncio.sleep(error.seconds)
                continue
            yield from_page(page)
            next_cursor = page.get("response_metadata", {}).get("next_cursor", "")
            if not next_cursor:
                if page.get("has_more"):
                    raise SlackError(f"Slack {method} did not return a continuation cursor.")
                return
            if not isinstance(next_cursor, str) or next_cursor in seen:
                raise SlackError(f"Slack {method} repeated its continuation cursor.")
            seen.add(next_cursor)
            cursor = next_cursor

    async def missed(self, pairing, start, end, roots=()):
        # Replies on an older root can be new. Bound the channel scan to the
        # catch-up window; reach older roots only through known threads, never
        # by walking history back past the window to discover them.
        window = {"channel": pairing.dm, "oldest": str(start), "latest": str(end)}
        queried = set()
        async for page in self.pages("conversations.history", window):
            for event in page:
                root = event.get("ts")
                if not isinstance(root, str) or not TIMESTAMP.fullmatch(root) or Decimal(root) >= end:
                    continue
                if in_window(root, start, end):
                    yield event
                latest_reply = event.get("latest_reply")
                if in_window(latest_reply, start, None) or (not latest_reply and event.get("reply_count")):
                    queried.add(root)
                    async for reply in self.thread(pairing, root, start, end):
                        yield reply
        for root in roots:
            if (root in queried or not isinstance(root, str)
                    or not TIMESTAMP.fullmatch(root) or Decimal(root) >= start):
                continue
            # One unreachable thread must not hold up the reconnect notice.
            with suppress(SlackError):
                async for reply in self.thread(pairing, root, start, end):
                    yield reply

    async def thread(self, pairing, root, start, end):
        args = {"channel": pairing.dm, "ts": root, "oldest": str(start), "latest": str(end)}
        async for page in self.pages("conversations.replies", args):
            for reply in page:
                if reply.get("ts") != root and in_window(reply.get("ts"), start, end):
                    yield reply


def from_page(page):
    messages = page.get("messages")
    if not isinstance(messages, list) or not all(isinstance(message, dict) for message in messages):
        raise SlackError("Slack returned invalid conversation history.")
    return messages


def in_window(value, start, end):
    return (isinstance(value, str) and TIMESTAMP.fullmatch(value)
            and Decimal(value) >= start and (end is None or Decimal(value) < end))


def bridge_command(record):
    return (not record.get("attachment_images")
            and record["text"].strip() in ("!help", "!status", "!mirror on", "!mirror off"))


async def command(script, *args, body=None):
    # -sE keeps user-site and environment isolation while allowing sibling imports.
    executable = (sys.executable, "-sE", str(BIN / script)) if script.endswith(".py") else (str(BIN / script),)
    process = await asyncio.create_subprocess_exec(
        *executable, *args, stdin=asyncio.subprocess.PIPE if body is not None else asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
    )
    try:
        output, _ = await asyncio.wait_for(process.communicate(None if body is None else body.encode()), 12)
    except (asyncio.CancelledError, asyncio.TimeoutError):
        with suppress(ProcessLookupError):
            process.kill()
        await process.wait()
        raise
    return output if process.returncode == 0 else None


class Bridge:
    def __init__(self, inbox, pairing, enable, slack, call=command, clock=now, beat=HEARTBEAT):
        self.inbox = inbox
        self.pairing = pairing
        self.enable = enable
        self.slack = slack
        self.call = call
        self.clock = clock
        self.beat = beat
        self.connected = False
        self.swept = True
        self.pulse = None
        # The refusal fence belongs to this process, not to one socket: a
        # routine reconnect must not turn a live DM into an unrun one.
        self.fence = clock()
        self.baseline = (self.fence, time.monotonic())
        self.started = False
        # A transport observation, not a published event time. It lives as long
        # as this process and the enable/retention bounds cover a cold start.
        self.checkpoint = None
        # The process-event runner guarantees one saving process for this app.
        self.event_ids = set()
        self.message_ids = set()
        self.pending_slashes = {}
        self.post_ready = asyncio.Event()
        self.image_downloads = set()
        self.image_slots = asyncio.Semaphore(IMAGE_DOWNLOADS)
        for record in inbox.records():
            self.remember(record)

    def remember(self, record):
        if record["slack_event_id"]:
            self.event_ids.add(record["slack_event_id"])
        self.message_ids.add((record["channel"], record["slack_ts"]))

    def defer(self, number):
        if self.inbox.change(number, "saved", "refused", "offline-unreported"):
            self.inbox.mark(number, "unreported")

    def enabled(self):
        return self.inbox.enabled() == self.enable

    def publish(self, *, connected):
        self.connected = connected
        self.inbox.status(connected=connected, swept=self.swept)

    async def heartbeat(self):
        # A listener that cannot publish its liveness must stop admitting
        # rather than keep taking DMs while the status consumer reads it dead.
        failures = 0
        next_sweep = 0
        while True:
            await asyncio.sleep(self.beat)
            try:
                self.inbox.status(connected=self.connected, swept=self.swept)
            except OSError:
                failures += 1
                if failures >= MISSED_BEATS:
                    raise
            else:
                failures = 0
            tick = time.monotonic()
            if tick >= next_sweep and self.enabled():
                # A sweep that cannot run is reported through status rather
                # than left to keep expired DMs silently.
                try:
                    # Waked clicks leave the delivery queue, but their
                    # collection window still closes even without a reader.
                    for record in self.uncollected():
                        if "button" in record and self.inbox.delivery_expired(record):
                            self.defer(record["n"])
                    self.inbox.expire(time.time() - LOCAL_RETENTION)
                    swept = await self.call("fm-slack-post.py", "sweep-asks") is not None
                except BlockingIOError:
                    continue
                except (OSError, Refused, asyncio.TimeoutError):
                    swept = False
                next_sweep = tick + RETENTION_SWEEP_INTERVAL
                if swept != self.swept:
                    self.swept = swept
                    with suppress(OSError):
                        self.inbox.status(connected=self.connected, swept=swept)

    def save(self, message, reason=None):
        if ((message["channel"], message["slack_ts"]) in self.message_ids
                or message["slack_event_id"] in self.event_ids):
            return None
        files = message.get("files", ())
        if files:
            message = {key: value for key, value in message.items() if key != "files"}
        downloads = []
        if files and not reason:
            notices, downloads = self.prepare_attachments(files)
            message["attachment_notices"] = notices
            message["attachment_images"] = bool(downloads)
        if files and reason == "offline-unreported":
            message["attachment_notices"] = [attachment_notice("message missed")]
        record = self.inbox.save(message, self.enable, reason, queued=True,
                                 button_pairing=self.pairing if "button" in message else None)
        if record:
            self.remember(record)
            for index, url, path in downloads:
                task = asyncio.create_task(self.download_attachment(record["n"], notices, index, url, path))
                self.image_downloads.add(task)
                task.add_done_callback(self.image_downloads.discard)
        return record

    def clicked_choice(self, payload):
        """(turn, note) for a button about text in Skydive's box, or None for any other button."""
        name, value, posted, _, sent = self.pairing.pressed(payload) or (None, "", None, None, None)
        choice = name and skydive.CHOICE_ACTION.fullmatch(name)
        if not choice:
            return None
        key = skydive.CHOICE_VALUE.fullmatch(value)
        asked = key and self.inbox.get(int(key[1]))
        if not asked:
            return None, skydive.GONE
        return {
            "slack_event_id": None, "slack_ts": sent, "reaction_ts": posted, "thread_ts": asked["thread_ts"],
            "channel": self.pairing.dm, "user": self.pairing.owner, "source": "button",
            "text": skydive.CHOICES[choice[1]],
            "skydive": {"choice": choice[1], "for": int(key[1]), "token": key[2]},
        }, None

    def clicked_continue(self, payload):
        """(turn, note) for Continue under the news of a stop, or None for any other button."""
        name, value, posted, _, sent = self.pairing.pressed(payload) or (None, "", None, None, None)
        if name != skydive.CONTINUE_ACTION:
            return None
        with skydive.last_stop(self.inbox.root) as stop:
            if stop.get("token") != value:
                return None, skydive.CONTINUE_GONE
            thread = stop["thread_ts"]
        return {
            "slack_event_id": None, "slack_ts": sent, "reaction_ts": posted, "thread_ts": thread,
            "channel": self.pairing.dm, "user": self.pairing.owner, "source": "button",
            "text": f"!skydive {skydive.CONTINUE_WORD}",
            "skydive": {"text": skydive.CONTINUE_WORD, "stop": value},
        }, None

    def prepare_attachments(self, files):
        notices, downloads = [], []
        for index, file in enumerate(files[:MAX_ATTACHMENTS]):
            try:
                path = image_destination(file, self.inbox.images)
            except ImageRefused as error:
                notices.append(attachment_notice(error))
            else:
                notices.append(attachment_notice("download incomplete at collection"))
                downloads.append((index, file.get("url_private_download"), path))
        if len(files) > MAX_ATTACHMENTS:
            notices.append(attachment_notice(f"{len(files) - MAX_ATTACHMENTS} over the 10-file limit"))
        return notices, downloads

    async def download_attachment(self, number, notices, index, url, path):
        # The ack, wake, and read-once collection never wait on file I/O.
        async with self.image_slots:
            if not self.enabled():
                return
            try:
                await asyncio.to_thread(self.slack.download_image, url, path)
            except ImageRefused as error:
                notices[index] = attachment_notice(error)
            else:
                notices[index] = f"{IMAGE_NOTICE}{path}]"
        with suppress(OSError):
            self.inbox.update_attachments(number, self.enable, notices)

    async def effects(self, *args, body=None):
        if not self.enabled():
            return False
        try:
            return await self.call("fm-slack.sh", *args, body=body) is not None
        except (OSError, asyncio.TimeoutError):
            return False

    async def readiness(self):
        try:
            response = await self.call("fm-inbox.sh", "ready")
            ready = json.loads(response or "{}")
            if ready.get("schema") == "fm-primary-ready.v1":
                if ready["lock"]["state"] in ("free", "stale"):
                    return "no-session"
                if ready["lock"]["state"] == "held" and ready.get("can_receive") is True:
                    return "ready"
        except (AttributeError, KeyError, OSError, TypeError, ValueError, asyncio.TimeoutError):
            pass
        return "busy"

    def observe(self):
        # Wall time this process never watched pass is a sleep rather than a
        # gap in one socket, so nothing sent across it may run.
        wall, monotonic = self.baseline
        observed, tick = self.clock(), time.monotonic()
        self.baseline = (observed, tick)
        drifted = abs(float(observed - wall) - (tick - monotonic)) > 0.5
        if drifted:
            self.fence = max(self.fence, observed)
        return observed, drifted

    def refusal(self, message):
        sent, observed = Decimal(message["slack_ts"]), now()
        if sent < self.enable[1]:
            return "previous-enable"
        if sent - observed > SKEW:
            return "expired"
        if sent < self.fence or observed - sent > MAX_AGE:
            return "offline-unreported"
        return None

    def pending_note(self, offer_id):
        # The offer is spent by the click a session collects. One still being
        # handled holds the others off; a refused click leaves them all live.
        states = {record["state"] for record in self.inbox.records()
                  if record.get("button") and record["button"][0] == offer_id}
        if "read" in states:
            return CLICK_USED
        return CLICK_PENDING if "saved" in states else None

    def button_message(self, payload):
        # (turn, note): a click the bridge cannot run is explained privately.
        click = self.pairing.button(payload)
        if click is None:
            return None, CLICK_GONE
        offer_id, index, posted, thread, sent = click
        if (self.pairing.dm, sent) in self.message_ids:
            return None, None
        offer = self.inbox.offer(offer_id)
        if (not isinstance(offer, dict) or offer.get("generation") != self.enable[0]
                or offer.get("pairing") != self.pairing.fields() or offer.get("ts") != posted
                or (thread is not None and thread != offer["thread_ts"])
                or index >= len(offer["suggestions"])
                or now() - Decimal(posted) > LOCAL_RETENTION):
            return None, CLICK_GONE
        if offer["used"] is not None:
            return None, CLICK_USED
        if skydive.is_command(offer["suggestions"][index][0]):
            # The offered words are Firstmate's, not the owner's.
            return None, TYPE_IT_YOURSELF
        note = self.pending_note(offer_id)
        if note:
            return None, note
        # The click's time controls admission; only the bot's source message
        # exists in Slack as a target for the ordinary reaction lifecycle.
        return {
            "slack_event_id": None, "slack_ts": sent, "reaction_ts": posted, "thread_ts": offer["thread_ts"],
            "channel": self.pairing.dm, "user": self.pairing.owner, "source": "button",
            "button": [offer_id, index], "text": offer["suggestions"][index][0],
        }, None

    def note(self, text):
        with suppress(OSError, Refused):
            self.inbox.note(text, self.enable, self.pairing)

    async def admit(self, socket, envelope, queue):
        envelope_id = envelope.get("envelope_id")
        if not isinstance(envelope_id, str) or not envelope_id:
            return
        if envelope.get("type") == "slash_commands":
            await self.admit_slash(socket, envelope, queue, envelope_id)
            return
        if envelope.get("type") == "interactive":
            # Slack's acknowledgement deadline is independent of filesystem
            # locks, Slack Web API requests and the session's readiness.
            await socket.send(json.dumps({"envelope_id": envelope_id}))
            payload = envelope.get("payload")
            if self.enabled() and self.pairing.interactive(payload):
                message, note = (self.clicked_choice(payload) or self.clicked_continue(payload)
                                 or self.button_message(payload))
                if message and self.refusal(message):
                    message, note = None, (CLICK_GONE if "skydive" not in message else skydive.CONTINUE_GONE
                                           if "stop" in message["skydive"] else skydive.GONE)
                record = self.save(message) if message else None
                if record:
                    self.post_ready.set()
                    queue.put_nowait(record)
                elif note:
                    self.note(note)
            return
        message, reason = self.pairing.envelope_message(envelope)
        record = None
        if message and self.enabled():
            if not reason:
                reason = self.refusal(message)
            if reason and reason != "offline-unreported":
                message = {key: value for key, value in message.items() if key != "skydive"} | {"text": ""}
            record = self.save(message, reason)
        # Any failed save raises before this line, leaving Slack free to retry.
        await socket.send(json.dumps({"envelope_id": envelope_id}))
        # A refusal is reacted to by the worker: this loop must stay responsive.
        if record and (record["state"] == "saved" or record["refuse_reason"] != "offline-unreported"):
            queue.put_nowait(record)

    async def admit_slash(self, socket, envelope, queue, envelope_id):
        ack = {"envelope_id": envelope_id}
        payload = envelope.get("payload")
        if (envelope.get("accepts_response_payload") is not True
                or not isinstance(payload, dict) or payload.get("command") != "/fm"):
            await socket.send(json.dumps(ack))
            return
        # Socket Mode authenticates the app in hello. Slack can omit the
        # payload's app ID, but an explicitly different ID never matches.
        invocation = None
        if (payload.get("team_id") != self.pairing.workspace
                or payload.get("api_app_id", self.pairing.app) != self.pairing.app
                or payload.get("user_id") != self.pairing.owner):
            reply = "This command is not available to you."
        elif not self.enabled():
            reply = "The Firstmate Slack bridge is off."
        elif not isinstance(payload.get("text"), str):
            reply = "Use /fm help for the available commands."
        else:
            text = payload["text"].lstrip()
            if text.rstrip() in ("", "help"):
                reply = slash_help()
            elif skydive.is_command("!" + text):
                reply = TYPE_IT_YOURSELF
            else:
                trigger = payload.get("trigger_id")
                identity = ("trigger:" + trigger if isinstance(trigger, str) and trigger
                            else "envelope:" + envelope_id)
                event_id = "slash:" + sha256(identity.encode()).hexdigest()
                if event_id not in self.event_ids and event_id not in self.pending_slashes:
                    invocation = SlashCommand(event_id, text, self.clock())
                reply = "Check your Firstmate DM for the command thread. If it does not appear, try again."
        ack["payload"] = {"response_type": "ephemeral", "text": reply}
        await socket.send(json.dumps(ack))
        if invocation:
            self.pending_slashes[invocation.event_id] = invocation
            queue.put_nowait(invocation)

    async def deliver_slash(self, invocation):
        record = None
        unconfirmed = False
        try:
            if (not self.enabled() or invocation.received < self.fence
                    or self.clock() - invocation.received > MAX_AGE):
                return
            unconfirmed = True
            receipt = await self.call("fm-slack.sh", "slash-root", str(self.enable[0]),
                                      self.pairing.dm, body="/fm " + invocation.text)
            ts = receipt.decode("utf-8", errors="replace").strip() if receipt else ""
            if not TIMESTAMP.fullmatch(ts):
                return
            message = self.pairing.owner_record(ts, invocation.event_id, "!" + invocation.text)
            record = self.save(message, self.refusal(message))
            unconfirmed = False
        except (OSError, asyncio.TimeoutError):
            pass
        finally:
            # A timed-out or interrupted API call may have made the root.
            # Replaying that invocation could create a second one, so an
            # unconfirmed invocation is reported to the owner instead.
            self.event_ids.add(invocation.event_id)
            del self.pending_slashes[invocation.event_id]
            if unconfirmed:
                await self.report_unconfirmed(invocation)
        if record:
            return await self.deliver(record)

    async def report_unconfirmed(self, invocation):
        text = invocation.text[:240].replace("\n", " ")
        retry = (f"Send !{text} here to run it." if len(text) == len(invocation.text)
                 else "Send the full command here with ! in place of / to run it.")
        await self.effects("slash-root", str(self.enable[0]), self.pairing.dm,
                           body=f"I could not confirm the post for /fm {text}, so nothing ran. " + retry)

    def expire_delivery(self, record):
        sent = Decimal(record["slack_ts"])
        stale = (self.inbox.delivery_expired(record) if "wake_due" in record
                 else now() - sent > MAX_AGE)
        if not stale and sent >= self.fence:
            return False
        self.defer(record["n"])
        return True

    async def deliver(self, record):
        if not self.enabled():
            return
        number = str(record["n"])
        if "skydive" in record and record["state"] in ("saved", "read"):
            return await self.type_into_skydive(number)
        if record["state"] != "saved":
            await self.effects("react", number, "warning")
            return
        record = self.inbox.get(number)
        if not record or record["state"] != "saved" or self.inbox.marked(number, "waked"):
            return
        if self.expire_delivery(record):
            return
        ready = await self.readiness()
        if not self.enabled():
            return
        if self.expire_delivery(record):
            return
        if bridge_command(record):
            if not self.inbox.change(number, "saved", "read"):
                return
            if "button" in record:
                self.post_ready.set()
            await self.effects("react", number, "eyes")
            await self.effects("post", "reply", number,
                               body=await self.local_reply(record["text"].strip(), ready))
            return
        if ready == "no-session":
            if self.inbox.change(number, "saved", "refused", ready):
                if "button" in record:
                    self.post_ready.set()
                await self.effects("post", "reply", number, "--notice",
                                   body="No Firstmate session is running. Start Firstmate and send this again.")
                await self.effects("react", number, "warning")
            return
        if not record.get("wake_backoff"):
            await self.effects("react", number, "eyes")
        if ready != "ready" or not self.oldest_undelivered(record):
            return self.inbox.retry(number, self.enable)
        try:
            wake = await self.call("fm-procevent-slack.sh", "wake", number)
        except (OSError, asyncio.TimeoutError):
            wake = None
        if wake is not None:
            # The separate read command must still recognise the turn as the
            # session's once it is older than the admission window.
            self.inbox.mark(number, "waked")
        elif not self.expire_delivery(record):
            return self.inbox.retry(number, self.enable)

    def typing_on(self):
        return skydive.typing_on(self.inbox.marker.parent)

    def attempt_typing(self, number, words, agreed=None):
        # Runs in a thread that outlives a cancelled delivery, so the outcome
        # is saved here. An error in between leaves the attempt unconfirmed.
        # Text found in the box is only returned. It goes to Slack or nowhere.
        outcome, reason, detail, found = skydive.send(self.inbox.root, words, number, agreed)
        self.inbox.advance_typing(number, "attempting", "done", outcome=outcome, reason=reason,
                                  finished_at=time.time(), **({"detail": detail} if detail else {}))
        return found

    async def ask_about_box(self, number, found, again):
        """Show the owner the text in Skydive's box with the two choices. Whether Slack has it."""
        request = self.inbox.get(number)["skydive"]
        box = {**skydive.fingerprint(found), "token": token_hex(16)}
        if not self.inbox.advance_typing(number, "done", "done", self.enable, box=box):
            return False
        try:
            posted = await self.call("fm-slack.sh", "skydive-box", str(number), body=json.dumps(
                {"line": skydive.question(request, again), "found": found}))
        except (OSError, asyncio.TimeoutError):
            posted = None
        if posted is None:
            # Slack may have it anyway, but the owner is now told otherwise.
            self.inbox.advance_typing(number, "done", "done", box={**box, "answer": "unasked"})
        return posted is not None

    async def answer_about_box(self, record):
        """Carry out the owner's choice. No session sees it, and only this path can replace text."""
        number, request = str(record["n"]), record["skydive"]
        if record["state"] != "saved" or self.expire_delivery(record):
            return
        # Marked first: a stop here loses the answer, which the owner can give again.
        if not self.inbox.advance_typing(number, None, "replied", self.enable):
            return
        body = None
        if request["choice"] == "replace":
            if not self.typing_on():
                body = f"Not sent to Skydive: {skydive.REASONS['off']}."
            elif Pairing.load(self.inbox.pair_path) != self.pairing:
                body = f"Not sent to Skydive: {skydive.REASONS['bridge']}."
        body = body or self.inbox.answer_box(request["for"], request["token"], request["choice"],
                                             self.enable)
        if not body and request["choice"] == "replace":
            target, found = str(request["for"]), None
            asked = self.inbox.get(target)["skydive"]
            with suppress(OSError):
                found = await asyncio.to_thread(self.attempt_typing, target, asked["text"], asked["box"])
            return await self.report_typing(target, found, again=True)
        await self.effects("post", "reply", number, "--notice", body=body or skydive.LEFT)

    async def too_late(self, token):
        """Why a click on Continue comes too late, or None. Once Skydive clearly works again, that stop is over."""
        state = b""
        with suppress(OSError, asyncio.TimeoutError):
            state = await self.call("fm-slack.sh", "skydive", "status") or b""
        if state.strip() != b"Working":
            return None
        with skydive.last_stop(self.inbox.root) as stop:
            if stop.get("token") == token:
                stop.clear()
        return skydive.CONTINUE_WORKING

    async def type_into_skydive(self, number):
        record = self.inbox.get(number)
        if not record:
            return
        request, found = record["skydive"], None
        if "choice" in request:
            return await self.answer_about_box(record)
        if record["state"] == "saved":
            if self.expire_delivery(record):
                return
            pressed = "stop" in request
            # First, because it takes a moment and the checks below must be fresh.
            late = await self.too_late(request["stop"]) if pressed and self.typing_on() else None
            reason = request.get("refused")
            if not self.typing_on():
                reason = skydive.REASONS["off"]
            elif not reason and Pairing.load(self.inbox.pair_path) != self.pairing:
                reason = skydive.REASONS["bridge"]
            if reason:
                self.inbox.advance_typing(number, None, "done", outcome=skydive.NOT_SENT, reason=reason)
            elif pressed and (late := late or self.inbox.press_continue(number, self.enable)):
                if self.inbox.advance_typing(number, None, "replied", self.enable):
                    await self.effects("post", "reply", number, "--notice", body=late)
                return
            elif pressed or self.inbox.advance_typing(number, None, "attempting", self.enable,
                                                      attempted_at=time.time()):
                # It can be typed or pressed from here on, and never a second time:
                # nothing below, and no restart, returns a record to "saved".
                words = None if "continue" in request else request["text"]
                with suppress(OSError):
                    found = await asyncio.to_thread(self.attempt_typing, number, words)
        await self.report_typing(number, found)

    async def report_typing(self, number, found, again=False):
        # A record still "attempting" lost its result, here or in an earlier process.
        self.inbox.advance_typing(number, "attempting", "done", outcome=skydive.UNCONFIRMED, reason=None)
        record = self.inbox.get(number)
        if not record or record["skydive"].get("state") != "done":
            return
        outcome = record["skydive"]["outcome"]
        if outcome == skydive.NOT_SENT and "stop" in record["skydive"]:
            with skydive.last_stop(self.inbox.root) as stop:
                if stop.get("used") == record["n"]:
                    del stop["used"]
        watched = record["skydive"].get("watched")
        if outcome != skydive.NOT_SENT and watched is None:
            # Before the reply, so a quick job cannot end before its watch starts.
            for _ in range(3):
                watched = await self.effects("skydive", "watch", number, "--sent")
                if watched or not self.enabled():
                    break
            self.inbox.advance_typing(number, "done", "done", watched=watched)
        body = skydive.reply(record["skydive"])
        if watched is False:
            body += " I couldn't start watching it, so I won't tell you when it stops."
        asked = found is not None and await self.ask_about_box(number, found, again)
        if found is not None and not asked:
            body += " I couldn't show you that text here, so look at Skydive."
        if not asked:
            # --notice keeps the success check off a message that was not sent.
            await self.effects("post", "reply", number, *(() if outcome == skydive.SENT else ("--notice",)), body=body)
        if self.enabled():
            self.inbox.advance_typing(number, "done", "replied")
            if outcome != skydive.SENT:
                await self.effects("react", number, "warning")

    async def local_reply(self, text, ready):
        if text == "!help":
            typing = ("Use !skydive <text> to type into Skydive on the Mac, or !skydive-continue to press its "
                      "Continue button when it has paused for usage. " if self.typing_on() else "")
            return (typing + "Use !status, !help, or !mirror on/off. For Firstmate skills, use ! in place of / "
                    "(for example, !bearings). Harness controls such as clearing the session or changing "
                    "the model are available at the terminal.")
        if text == "!status":
            pending = sum(record["state"] == "saved" and not self.inbox.uncollectable(record, self.enable)
                          for record in self.inbox.records())
            session = {"ready": "running", "no-session": "not running", "busy": "busy or starting"}[ready]
            mirror = "on" if (self.inbox.root / "mirror").exists() else "off"
            return f"Firstmate session: {session}. Pending Slack messages: {pending}. Mirror: {mirror}."
        mode = text.split()[-1]
        if await self.effects("mirror", mode):
            return f"Mirror is {mode}."
        return "Could not change the mirror setting."

    def oldest_undelivered(self, record):
        key = (Decimal(record["slack_ts"]), record["n"])
        return not any((Decimal(other["slack_ts"]), other["n"]) < key
                       and not self.inbox.marked(other["n"], "waked")
                       for other in self.uncollected())

    def uncollected(self):
        return sorted((record for record in self.inbox.records()
                       if record["generation"] == self.enable[0] and record["state"] == "saved"),
                      key=lambda record: (Decimal(record["slack_ts"]), record["n"]))

    def known_roots(self):
        # A thread is worth a reply query while the catch-up window can still
        # reach it: its newest local record, or its own root for a bare binding.
        active = {}
        for record in self.inbox.records():
            root, sent = record["thread_ts"], Decimal(record["slack_ts"])
            if record["generation"] == self.enable[0] and TIMESTAMP.fullmatch(root):
                active[root] = max(sent, active.get(root, sent))
        for key, thread in self.inbox.bindings().items():
            if key.startswith(("task:", "decision:", "routine:", "ask:")) and isinstance(thread, str) \
                    and TIMESTAMP.fullmatch(thread):
                active.setdefault(thread, Decimal(thread))
        floor = now() - RETENTION
        return {root for root, sent in active.items() if sent >= floor}

    async def recover(self, horizon, queue):
        start = max(self.enable[1], now() - RETENTION)
        if self.checkpoint:
            start = max(start, self.checkpoint)
        async for event in self.slack.missed(self.pairing, start, horizon, self.known_roots()):
            if not self.enabled():
                return
            if not in_window(event.get("ts"), start, horizon):
                continue
            message, reason = self.pairing.message(event)
            if message and not reason:
                record = self.save(message, self.refusal(message))
                if record and record["state"] == "saved":
                    queue.put_nowait(record)

    async def report_missed(self):
        missed = []
        for number in self.inbox.marks_named("unreported"):
            record = self.inbox.get(number)
            # The owner switched the bridge off deliberately; the switch owns
            # that outcome, so an earlier generation is dropped unreported.
            if not record or record["generation"] != self.enable[0]:
                self.inbox.unmark(number, "unreported")
            else:
                missed.append(record)
        if not missed:
            return
        missed.sort(key=lambda record: Decimal(record["slack_ts"]))
        first, last = (datetime.fromtimestamp(float(record["slack_ts"])).astimezone().isoformat(timespec="seconds")
                       for record in (missed[0], missed[-1]))
        lines = [f"I did not run these messages sent from {first} to {last}. Resend any you still need."]
        # Limit copied text per line. Render excerpts as Slack literal code
        # to avoid mentions/unfurls or treating old Slack markup as instructions.
        for record in missed:
            # Local attachment paths belong to collection, never a Slack reply.
            text = record["text"][:240].replace("`", "′").replace("\n", " ")
            if record.get("attachment_notices"):
                text = " ".join(filter(None, (text, attachment_notice("message missed"))))
            lines.append(f"• `{text}`")
        await self.effects("post", "reply", str(missed[-1]["n"]), "--notice", body="\n".join(lines))
        for record in missed:
            await self.effects("react", str(record["n"]), "warning")
            self.inbox.unmark(record["n"], "unreported")

    async def process(self, queue):
        waiting = {}
        while True:
            due = [record for record in waiting.values() if record.get("wake_due", 0) <= time.time()]
            if due:
                oldest = min(due, key=lambda record: (Decimal(record["slack_ts"]), record["n"]))
                retry = await self.deliver(waiting.pop(oldest["n"]))
                if retry:
                    waiting[retry["n"]] = retry
                continue
            timeout = (min(MAX_WAKE_BACKOFF,
                           min(record["wake_due"] for record in waiting.values()) - time.time())
                       if waiting else None)
            try:
                record = await asyncio.wait_for(queue.get(), timeout)
            except asyncio.TimeoutError:
                continue
            if isinstance(record, SlashCommand):
                retry = await self.deliver_slash(record)
                if retry:
                    waiting[retry["n"]] = retry
                continue
            waiting[record["n"]] = record

    async def maintenance(self, horizon, queue):
        while self.enabled() and not self.recovered:
            try:
                await self.recover(horizon, queue)
            except SlackError:
                # A Web API outage must not stop Socket Mode admissions or
                # advance the catch-up checkpoint past any unexamined time.
                self.publish(connected=True)
                await asyncio.sleep(30)
            else:
                self.recovered = True
        while self.enabled():
            await self.report_missed()
            await asyncio.sleep(5)

    async def drain_outbox(self):
        while self.enabled():
            self.post_ready.clear()
            try:
                await self.call("fm-slack-post.py", "drain")
            except (OSError, asyncio.TimeoutError):
                pass
            with suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self.post_ready.wait(), 5)

    def restore(self, queue):
        # A turn admitted but not yet handed to the session is taken up again
        # by this process, unless it was sent before the fence a sleep raised.
        # A listener that resumed from an interruption claims none of them.
        skydive.clean(self.inbox.root)
        for record in self.inbox.records():
            # The previous process stopped before it reported this attempt.
            if (record["generation"] == self.enable[0] and "skydive" in record
                    and record["skydive"].get("state") in ("attempting", "done")):
                queue.put_nowait(record)
        for record in self.uncollected():
            if self.inbox.marked(record["n"], "waked"):
                continue
            if self.started and Decimal(record["slack_ts"]) >= self.fence:
                queue.put_nowait(record)
            else:
                self.defer(record["n"])
        self.started = True

    async def run_socket(self, socket, queue=None):
        hello = json.loads(await asyncio.wait_for(socket.recv(), 10))
        info = hello.get("connection_info") if isinstance(hello, dict) else None
        if not isinstance(info, dict) or hello.get("type") != "hello" or info.get("app_id") != self.pairing.app:
            raise SlackError("Slack socket does not match the paired app.")
        horizon = self.observe()[0]
        self.publish(connected=True)
        self.recovered = False
        own_queue = queue is None
        if own_queue:
            queue = asyncio.Queue()
            self.restore(queue)
        work = [self.maintenance(horizon, queue)]
        if own_queue:
            work += [self.process(queue), self.drain_outbox()]
        tasks = [asyncio.create_task(coro) for coro in work]
        last_write = horizon
        try:
            while self.enabled():
                if self.pulse is not None and self.pulse.done():
                    raise Refused("The Slack listener can no longer publish its liveness.")
                for task in tasks:
                    if task.done():
                        task.result()
                try:
                    frame = await asyncio.wait_for(socket.recv(), POLL)
                except asyncio.TimeoutError:
                    frame = None
                observed, drifted = self.observe()
                if drifted:
                    raise Disconnected("Slack listener resumed after an interruption.")
                if frame is not None:
                    envelope = json.loads(frame)
                    if not isinstance(envelope, dict):
                        continue
                    if envelope.get("type") == "disconnect":
                        raise Disconnected("Slack requested a reconnect.")
                    await self.admit(socket, envelope, queue)
                if self.recovered and observed - last_write >= 10:
                    self.checkpoint = max(self.checkpoint or horizon, observed)
                    self.publish(connected=True)
                    last_write = observed
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)

    async def run(self, connect, socket_error):
        queue = asyncio.Queue()
        self.restore(queue)
        self.pulse = asyncio.create_task(self.heartbeat())
        # Transport interruptions stop new admissions, not work the inbox or
        # outbox already owns. A failed worker must end the listener process.
        workers = [asyncio.create_task(self.process(queue)), asyncio.create_task(self.drain_outbox())]
        try:
            while self.enabled():
                self.observe()
                try:
                    url = await self.slack.open(self.pairing)
                    if not self.enabled():
                        break
                    async with connect(url, ping_interval=10, ping_timeout=10,
                                       open_timeout=10, close_timeout=2) as socket:
                        socket_task = asyncio.create_task(self.run_socket(socket, queue))
                        try:
                            await asyncio.wait([socket_task, *workers], return_when=asyncio.FIRST_COMPLETED)
                            for worker in workers:
                                if worker.done() and self.enabled():
                                    raise Refused("Slack delivery worker stopped.") from worker.exception()
                            if socket_task.done():
                                socket_task.result()
                        finally:
                            socket_task.cancel()
                            await asyncio.gather(socket_task, return_exceptions=True)
                except (OSError, ValueError, Disconnected, SlackError, asyncio.TimeoutError, socket_error) as error:
                    self.publish(connected=False)
                    await asyncio.sleep(error.seconds if isinstance(error, RateLimited) else POLL)
        finally:
            for worker in workers:
                worker.cancel()
            await asyncio.gather(*workers, return_exceptions=True)
            self.pulse.cancel()
            with suppress(asyncio.CancelledError, OSError):
                await self.pulse
            self.pulse = None
            with suppress(OSError):
                self.publish(connected=False)


def keychain(account, prefix):
    try:
        result = subprocess.run(
            ["/usr/bin/security", "find-generic-password", "-s", "firstmate-slack", "-a", account, "-w"],
            capture_output=True, text=True, check=True, timeout=8, stdin=subprocess.DEVNULL,
        )
        token = result.stdout.removesuffix("\n")
        if token.startswith(prefix) and re.fullmatch(r"[A-Za-z0-9-]+", token):
            return token
    except (OSError, subprocess.SubprocessError):
        pass
    raise Refused(f"Slack {account} is unavailable in Keychain.")


def socket_client():
    try:
        from websockets.asyncio.client import connect
        from websockets.exceptions import WebSocketException
    except ImportError as error:
        raise Refused("The Slack listener needs its private venv. Run fm-slack.sh enable.") from error

    return connect, WebSocketException


async def listen(bridge, connect, socket_error):
    loop = asyncio.get_running_loop()
    task = asyncio.current_task()
    for stop in (signal.SIGHUP, signal.SIGTERM):
        loop.add_signal_handler(stop, task.cancel)
    with suppress(asyncio.CancelledError):
        await bridge.run(connect, socket_error)


def main(argv):
    if argv in (["--help"], ["-h"]):
        print(__doc__)
        return 0
    home = Path(os.environ.get("FM_HOME", BIN.parent))
    inbox = Inbox(home, Path(os.environ.get("FM_CONFIG_OVERRIDE", home / "config")),
                  Path(os.environ.get("FM_STATE_OVERRIDE", home / "state")))
    if len(argv) == 2 and argv[0] == "read" and NUMBER.fullmatch(argv[1]):
        print(json.dumps(inbox.collect(argv[1]), ensure_ascii=True))
        return 0
    if len(argv) == 2 and argv[0] == "show" and NUMBER.fullmatch(argv[1]):
        print(json.dumps(inbox.show(argv[1]), ensure_ascii=True))
        return 0
    if argv == ["unanswered"]:
        inbox.unanswered()
        return 0
    if len(argv) == 2 and argv[0] == "can-wake" and NUMBER.fullmatch(argv[1]):
        return 0 if inbox.can_wake(argv[1]) else 1
    if argv == ["sweep"]:
        # Nothing prepared to sweep, and a lock another holder owns, are both
        # retention working as intended rather than a sweep that failed.
        with suppress(FileNotFoundError, BlockingIOError):
            inbox.expire(time.time() - LOCAL_RETENTION)
        return subprocess.run([sys.executable, "-sE", str(BIN / "fm-slack-post.py"), "sweep-asks"],
                              stdin=subprocess.DEVNULL, timeout=5, check=False).returncode
    if argv in (["source-id"], ["source-id", "--enabled"]):
        if len(argv) == 2 and not inbox.enabled():
            raise Refused("Slack is switched off.")
        print("slack-" + Pairing.load(inbox.pair_path).app)
        return 0
    if len(argv) == 2 and argv[0] == "listen":
        if os.environ.get("FM_PROCEVENT_IN_RUNNER") != "1":
            raise Refused("Start Slack through its process-event adapter.")
        enable = inbox.enabled()
        if not enable:
            return 75
        pairing = Pairing.load(inbox.pair_path)
        if argv[1] != "slack-" + pairing.app:
            raise Refused("Slack source no longer matches the paired app.")
        connect, socket_error = socket_client()
        inbox.prepare()
        slack = Slack(keychain("app-token", "xapp-"), keychain("bot-token", "xoxb-"))
        asyncio.run(listen(Bridge(inbox, pairing, enable, slack), connect, socket_error))
        return 75
    raise Refused("Usage: fm-slack-listen.py read <n> | show <n> | unanswered | sweep | --help")


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Refused as error:
        print(f"fm-slack-listen: {error}", file=sys.stderr)
        sys.exit(1)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        # Resource paths and server payloads can contain private material.
        print("fm-slack-listen: unable to access valid Slack bridge state.", file=sys.stderr)
        sys.exit(1)
