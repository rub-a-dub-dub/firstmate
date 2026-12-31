#!/usr/bin/env bash
# Drive fm-screen.sh (fm-screen.py, fm-screen-helper.swift, fm-screen-helper.plist),
# the picture entries of fm-slack-post.py through fm-slack.sh, and the sending half
# of fm_skydive_typing.py. LaunchServices, the model and the build tools are PATH
# fakes and Slack is a loopback server. On macOS we also build and sign the app
# in a fixture with a throwaway keychain. fm-screen-typing.swift runs
# against a scripted box and a throwaway window of its own, and
# with CI or FM_TEST_PANEL=1 against a floating panel. Nothing here captures a
# screen, prompts for a permission, types into another app or posts anywhere.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
python3 - "$ROOT/bin" <<'PY'
from importlib.util import module_from_spec, spec_from_file_location
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
from threading import Thread
import time
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

BIN = Path(sys.argv.pop())
sys.path.insert(0, str(BIN))
sys.dont_write_bytecode = True
import fm_skydive_typing as typing

PNG = b"\x89PNG\r\n\x1a\n"
PAIRING = """SLACK_WORKSPACE_ID=TTEST
SLACK_APP_ID=ATEST
SLACK_OWNER_USER_ID=UTEST
SLACK_DM_CHANNEL_ID=DTEST
"""
FAKES = {
    "uname": "#!/bin/sh\necho Darwin\n",
    # Stands in for LaunchServices starting the helper app.
    "open": """#!/usr/bin/env python3
import json, os, pathlib, stat, sys
flags, (request, work) = sys.argv[1:-2], sys.argv[-2:]
work = pathlib.Path(work)
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps({"open": request, "flags": flags, "mode": stat.S_IMODE(work.stat().st_mode),
                          "empty": not list(work.iterdir())}) + "\\n")
fake = json.loads(os.environ["FAKE_HELPER"])
result = {"status": fake.get("status", "ok"), "granted": fake.get("granted", True),
          "accessibility": fake.get("accessibility", True), "left": fake.get("left", False),
          "detail": fake.get("detail", {})}
if request == "send" and not fake.get("silent"):
    draft = work / "text"
    with open(os.environ["FAKE_LOG"], "a") as log:
        log.write(json.dumps({"typed": draft.read_text(), "private": stat.S_IMODE(draft.stat().st_mode)}) + "\\n")
    draft.unlink()
if fake.get("silent") or fake.get("dies"):
    sys.exit(0)
if request.startswith("displays") and result["status"] == "ok":
    result["displays"] = []
    for n in range(1, fake.get("displays", 1) + 1):
        entry = {"screen": f"display-{n}.png"}
        (work / entry["screen"]).write_bytes(b"\\x89PNG\\r\\n\\x1a\\nscreen%d" % n)
        if request.endswith("skydive") and n in fake.get("skydive", [1]):
            entry["skydive"] = f"skydive-{n}.png"
            (work / entry["skydive"]).write_bytes(b"\\x89PNG\\r\\n\\x1a\\nskydive%d" % n)
        result["displays"].append(entry)
(work / "result.json").write_text(json.dumps(result))
""",
    "claude": """#!/usr/bin/env python3
import json, os, sys, time
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps({"claude": sys.argv[1:], "cwd": os.getcwd(), "files": sorted(os.listdir("."))}) + "\\n")
time.sleep(float(os.environ.get("FAKE_CLAUDE_SLEEP", 0)))
print(os.environ.get("FAKE_CLAUDE") or json.dumps({"is_error": False, "result": "A browser is open."}))
sys.exit(int(os.environ.get("FAKE_CLAUDE_EXIT", 0)))
""",
    "xcrun": """#!/usr/bin/env python3
import json, os, pathlib, sys
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps({"build": True}) + "\\n")
if os.environ.get("FAKE_BUILD_FAILS"):
    sys.exit("no compiler")
pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_text("binary")
""",
    "sips": """#!/bin/sh
test -f "$4" || exit 1
echo "${4##*/}" > "$6"
""",
    "iconutil": """#!/usr/bin/env python3
import json, os, pathlib, sys
if os.environ.get("FAKE_ICON_FAILS"):
    sys.exit("could not pack the icon")
images = {p.name: p.read_text().strip() for p in pathlib.Path(sys.argv[-1]).glob("*.png")}
pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_text(json.dumps(images))
""",
    "codesign": """#!/usr/bin/env python3
import json, os, sys
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps({"codesign": sys.argv[1:]}) + "\\n")
sys.exit("errSecInternalComponent" if os.environ.get("FAKE_SIGNING_FAILS") else 0)
""",
    "security": """#!/usr/bin/env python3
import os, sys
assert sys.argv[1] == "find-identity", "setup must reuse a certificate it finds"
for n in range(int(os.environ.get("FAKE_CERTIFICATES", 1))):
    print(f'  {n + 1}) {str(n) * 40} "Firstmate Screen local signing" (CSSMERR_TP_NOT_TRUSTED)')
""",
}

ENGINE = r"""
import AppKit

func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { print("line \(line): \(what)"); exit(1) }
}

// Every box logs what was done to it. `on` changes it just after an action.
class Scripted: EntryBox {
    var text: String? = ""
    var working: Bool? = false
    var inFront = false, blocked: String?
    var takesInsert = true, takesValue = true, takesFocus = true, takesSecure = true
    var log: [String] = [], secure = false, words = ""
    var on: (Scripted, String) -> Void = { _, _ in }
    func did(_ what: String) { log.append(what); on(self, what) }
    // Keys reach the box only by the routes and in the places named here, such as "process clicked".
    var works: Set<String> = ["process found"], commands = true, submits = true
    var selection: NSRange?, selects = true, focusElsewhere = false
    var takesKeyboard = true, elsewhere = false, clicks = "clicked"
    var place = "found", caught = false, moved = false
    var switchFound = false, switchTurns = true, isOn = false
    var switchMessage: String { "Key missed Skydive" }
    var controls: [[String: Any]] { [["role": "AXButton"]] }
    var ours: Bool { ["our_window", "password"].contains(place) }
    func submit() { text = ""; working = true }

    func key(_ what: String, _ route: Route, _ effect: () -> Void) -> Bool {
        check(same(text, words) && working == false && blocked == nil, "\(what) after a change: \(log)")
        check(!log.contains { $0.hasPrefix("return") }, "a key after the Return: \(log)")
        check(route == .process || ours || isOn, "a system key with nothing of ours in front: \(log)")
        check(!elsewhere || secure || isOn || ours, "a key under another app's secure entry")
        if works.contains("\(route) \(place)") { effect() }
        else if route == .system { if isOn { isOn = false } else { caught = true } }
        did("\(what) \(route) \(place)")
        return true
    }
    func select(_ range: NSRange) -> Int { if selects { selection = range }; return 0 }
    func type(_ letters: String, by route: Route) -> Bool {
        if let range = selection, range.length == 1 {
            check(letters == (text! as NSString).substring(with: range), "typed another letter: \(letters)")
            return key("letter", route) { selection = NSRange(location: range.location + 1, length: 0) }
        }
        check(secure && route == .process, "typed in the open")
        text! += letters
        did("type")
        return true
    }
    func pressSelectAll() -> Bool { key("all", .process) { if commands { selection = NSRange(location: 0, length: text!.utf16.count) } } }
    func pressRight() -> Bool { key("right", .process) { selection = NSRange(location: text!.utf16.count, length: 0) } }
    func pressReturn(by route: Route) -> Bool { key("return", route) { if submits { submit() } } }

    var secureElsewhere: Bool { check(!secure && !isOn && place != "password", "asked about our own secure entry"); return elsewhere }
    func takeKeyboard(password: Bool) {
        check(!secure && !ours, "secure entry from the background")
        if takesKeyboard { place = password ? "password" : "our_window"; inFront = false }
        caught = false
        did("take")
    }
    func dropKeyboard() { if ours { place = "found"; did("drop") } }
    var holdsKeyboard: Bool { ours }
    func click() -> [String: Any] {
        did("click")
        if clicks == "clicked" { moved = true; place = "clicked" }
        return ["click": clicks, "on_top": ["role": "AXGroup"]]
    }
    func restorePointer() { moved = false }
    func switchOn() { check(!secure && !ours && !isOn, "switched on under secure entry"); if switchTurns { isOn = true; place = "switch"; did("on") } }
    var switchHolds: Bool { isOn }
    func switchOff() -> Bool { if isOn { isOn = false; did("off") }; if place == "switch" { place = "found" }; return true }
    var focused: Bool { inFront }
    var focusReport: [String: Any] { ["front": inFront] }
    func obstacle() -> String? { blocked ?? (working == true ? "working" : nil) }
    func bringForward() { check(!secure, "came forward under secure entry"); place = "front"; inFront = takesFocus; did("front") }
    func reopen() -> [String: Any] { check(!secure, "hidden under secure entry"); place = "reopened"; inFront = takesFocus; did("reopen"); return ["hid": true] }
    func insert(_ words: String) { check(secure, "text without secure entry"); if takesInsert { text! += words }; did("insert") }
    func replace(with words: String) { if takesValue || words.isEmpty { text = words }; did(words.isEmpty ? "clear" : "value") }
    func secureEntry(_ on: Bool) -> Bool { if on && !takesSecure { return false }; secure = on; did(on ? "secure" : "open"); return true }
    func pause() { usleep(200) }
}

func run(_ words: String = "Yes, approve.\n\n\u{e9}", prepare: TimeInterval = 30, _ change: (Scripted) -> Void = { _ in })
    -> (Delivery, Scripted) {
    let box = Scripted()
    box.words = words
    change(box)
    let result = deliver(words, to: box, prepare: prepare, confirm: 0.03, settle: 0.002)
    check(!box.secure && !box.isOn, "secure entry or DiveSwitch was left on")
    check(!box.ours && !box.moved, "our window or the moved pointer was left")
    let returns = box.log.filter { $0.hasPrefix("return") }.count
    check(returns <= 1, "Return was repeated: \(box.log)")
    check(["ok", "unconfirmed"].contains(result.status) || returns == 0, "Return, then \(result)")
    check(box.log.filter { $0 == "secure" }.count == box.log.filter { $0 == "open" }.count, "secure entry: \(box.log)")
    if result.status == "ok" { check(Set(result.detail.keys) == ["method", "way", "probes"], "\(result.detail)") }
    check(JSONSerialization.isValidJSONObject(result.detail), "\(result.detail)")
    return (result, box)
}
func probe(_ result: Delivery, _ way: String) -> [String: Any] { (result.detail["probes"] as! [String: [String: Any]])[way] ?? [:] }

// Skydive is left as it is when keys already reach its box, and the probe comes before the one Return.
let proof = ["letter process found", "all process found", "right process found", "return process found"]
var (result, box) = run()
check(result == Delivery(status: "ok") && box.log == ["secure", "insert", "open"] + proof, "\(result) \(box.log)")
check(probe(result, "as_found")["process"] as? String == "passed" && probe(result, "as_found")["cleared_ms"] is Int
      && probe(result, "as_found")["working_ms"] is Int, "\(result.detail)")
check(plainLetter("\u{1F600} e\u{301}, \u{e9} b7")! == ("b", 9) && plainLetter("\u{e9}\n?") == nil, "letter")

// Each technique in turn, when no earlier one gets a key to the box. The last posts its Return unproven.
let techniques: [(way: String, works: String, end: [String])] = [
    ("as_found", "process found", ["return process found"]), ("reopen", "process reopened", ["return process reopened"]),
    ("click", "process clicked", ["return process clicked"]),
    ("our_window", "process our_window", ["return process our_window", "open", "drop"]),
    ("our_window", "system our_window", ["return system our_window", "open", "drop"]),
    ("password", "process password", ["return process password", "drop"]),
    ("password", "system password", ["return system password", "drop"]),
    ("diveswitch", "process switch", ["return process switch", "off"]), ("diveswitch", "system switch", ["return system switch", "off"]),
    ("unproven", "process front", ["front", "return process front"])]
for (way, works, end) in techniques {
    (result, box) = run { $0.switchFound = true; $0.works = [works] }
    check(result == Delivery(status: "ok") && result.detail["way"] as? String == way && Array(box.log.suffix(end.count)) == end,
          "\(works): \(result) \(box.log)")
    // Only a letter ever goes by the system's route before the Return.
    check(box.log.allSatisfy { !$0.hasPrefix("all system") && !$0.hasPrefix("right system") }, "\(box.log)")
    // Any other answer to the Return is unconfirmed, is left alone, and ends there.
    for change in [{ _ in }, { $0.text = "" }, { $0.text! += "\n" }, { $0.working = nil }, { $0.working = true }, { $0.text = nil }] as [(Scripted) -> Void] {
        (result, box) = run { $0.switchFound = true; $0.works = [works]; $0.submits = false
            $0.on = { box, what in if what.hasPrefix("return") { change(box) } } }
        check(result.status == "unconfirmed" && !box.log.contains("clear") && result.detail["way"] as? String == way
              && result.detail["step"] as? String == "confirm", "\(works): \(result) \(box.log)")
    }
}
check(result.detail["box"] as? String == "unreadable", "\(result.detail)")

// Nothing passes: every technique says where its probe stopped, and the Return is marked as unproven.
(result, box) = run { $0.switchFound = true; $0.works = [] }
check(result.status == "unconfirmed" && result.detail["way"] as? String == "unproven" && result.detail["box"] as? String == "same", "\(result) \(box.log)")
for way in ["as_found", "reopen", "click", "our_window", "password", "diveswitch"] { check(probe(result, way)["process"] as? String == "no_letter_came", way) }
check(probe(result, "our_window")["system"] as? String == "no_letter_came" && probe(result, "our_window")["caught"] as? Bool == true
      && probe(result, "diveswitch")["message"] as? String == "Key missed Skydive" && probe(result, "diveswitch")["switched_off"] as? Bool == true
      && probe(result, "reopen")["hid"] as? Bool == true
      && (probe(result, "click")["on_top"] as? [String: String]) == ["role": "AXGroup"], "\(result.detail)")
(result, box) = run { $0.commands = false }
check(probe(result, "as_found")["process"] as? String == "no_command_came" && result.detail["way"] as? String == "unproven", "\(result)")
(result, box) = run { $0.selects = false }
check(probe(result, "as_found")["process"] as? String == "not_selected" && !box.log.contains { $0.hasPrefix("letter") }, "\(box.log)")
(result, box) = run("\u{e9}?")
check(probe(result, "as_found")["process"] as? String == "no_letter", "\(box.log)")
(result, box) = run { $0.works = []; $0.takesKeyboard = false; $0.clicks = "covered" }
check(probe(result, "click")["process"] == nil && probe(result, "our_window")["skipped"] as? String == "not_key"
      && probe(result, "password")["skipped"] as? String == "not_key" && probe(result, "diveswitch")["skipped"] as? String == "not_open", "\(result)")
(result, box) = run { $0.works = []; $0.switchFound = true; $0.switchTurns = false }
check(probe(result, "diveswitch")["skipped"] as? String == "not_on", "\(result)")
// Something else in Skydive has the keyboard: no key at all.
(result, box) = run { $0.focusElsewhere = true; $0.switchFound = true }
check(result == Delivery(status: "focus") && probe(result, "as_found")["process"] as? String == "other_focus"
      && !box.log.contains { $0.contains("process") || $0.contains("system") } && box.text == "", "\(result) \(box.log)")

// A change at any moment before the Return stops the send without one. Only our own exact text is cleared.
let moments = ["insert", "letter process found", "all process found", "right process found", "reopen", "front", "click", "take",
               "letter system our_window", "on", "letter system switch"]
for moment in moments {
    let works: Set<String> = moment.hasSuffix("found") ? ["process found"] : []
    for (status, change) in [("mismatch", { $0.text! += "Y" }), ("working", { $0.working = true }), ("locked", { $0.blocked = "locked" }),
                             ("secure_elsewhere", { $0.elsewhere = true })] as [(String, (Scripted) -> Void)] {
        var changed = false
        (result, box) = run { $0.switchFound = true; $0.works = works
            $0.on = { box, what in if what == moment, !changed { changed = true; change(box) } } }
        // While secure entry is on by our doing, another app's cannot be seen until it is off again.
        check(changed && result == Delivery(status: status, left: status == "mismatch"), "\(moment): \(result) \(box.log)")
        check(status == "mismatch" ? !box.log.contains("clear") : box.text == "", "\(moment): \(box.log)")
    }
}
(result, box) = run("\u{e9}") { $0.on = { box, what in if what == "insert" { box.text = "e\u{301}" } } }
check(result == Delivery(status: "mismatch", left: true) && result.detail["box"] as? String == "other", "\(result) \(box.log)")
(result, box) = run { $0.on = { box, what in if what == "insert" { box.text! += "\n" } } }
check(result == Delivery(status: "mismatch", left: true) && result.detail["box"] as? String == "line_break", "\(result)")
(result, box) = run(prepare: 0)
check(result == Delivery(status: "slow") && box.text == "", "slow")
// Text with a line break that submitted by itself is not put in again.
(result, box) = run { $0.on = { box, what in if what == "insert" { box.submit() } } }
check(result.status == "unconfirmed" && box.log == ["secure", "insert", "open"], "\(result) \(box.log)")

// Refusals before anything is touched, and an owner's draft stays.
for reason in ["locked", "working", "voice", "unknown_state"] {
    (result, box) = run { $0.blocked = reason }
    check(result == Delivery(status: reason) && box.log.isEmpty, reason)
}
(result, box) = run { $0.text = "mine" }
check(result == Delivery(status: "draft") && box.text == "mine" && box.log.isEmpty, "draft")
(result, box) = run { $0.on = { box, what in if what == "secure" { box.text = "mine" } } }
check(result == Delivery(status: "draft") && box.text == "mine", "draft just before the text")
(result, box) = run { $0.elsewhere = true; $0.switchFound = true }
check(result == Delivery(status: "secure_elsewhere") && box.log.isEmpty, "\(box.log)")
(result, box) = run { $0.takesSecure = false }
check(result == Delivery(status: "secure_entry") && box.log.isEmpty, "secure entry refused")

// The box takes only its value, then only typing, which waits for the keyboard.
(result, box) = run { $0.takesInsert = false }
check(result.status == "ok" && box.log.prefix(3) == ["secure", "insert", "value"], "\(box.log)")
let long = String(repeating: "Yes \u{1F600} e\u{301}. ", count: 12)
(result, box) = run(long) { $0.takesInsert = false; $0.takesValue = false; $0.works = ["process front"] }
check(result.status == "ok" && box.log.contains("type"), "\(result) \(box.log)")
for words in ["a\nb", "a\u{2028}b", "a\tb"] {
    (result, box) = run(words) { $0.takesInsert = false; $0.takesValue = false }
    check(result == Delivery(status: "line_breaks") && !box.log.contains("type"), "\(box.log)")
}
(result, box) = run(long) {
    $0.takesInsert = false; $0.takesValue = false
    $0.on = { box, what in if what == "type" && box.log.filter({ $0 == "type" }).count == 2 { box.inFront = false } }
}
check(result == Delivery(status: "focus") && box.text == "" && box.log.last == "open", "\(result) \(box.log)")
(result, box) = run("a") { $0.takesInsert = false; $0.takesValue = false; $0.takesFocus = false }
check(result == Delivery(status: "focus") && !box.log.contains("type"), "typed without the keyboard")

// PROTOTYPE ONLY: what was done so far is told at each step, and the last result is left beside a work folder that has gone.
var told: [[String: Any]] = []
box = Scripted()
box.words = "Yes"
result = deliver("Yes", to: box, confirm: 0.03, settle: 0.002) { told.append($0) }
check(told.last?["step"] as? String == "confirm" && told.last?["way"] as? String == "as_found", "\(told)")
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fm-last-\(getpid())")
try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
for status in ["first", "second"] {
    saveLastSend(["status": status, "detail": result.detail], beside: folder.appendingPathComponent("send-gone"))
    let file = folder.appendingPathComponent("last-send.json")
    let saved = try! JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    let mode = try! FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as! Int
    check(saved["status"] as? String == status && mode == 0o600, "\(saved) \(mode)")
}
check(try! FileManager.default.contentsOfDirectory(atPath: folder.path) == ["last-send.json"], "left a temporary file")
try! FileManager.default.removeItem(at: folder)

// What is on top at the box's middle: the box, something in it, or what it is in, but not the whole window.
let above = ["window": "app", "scroll": "window", "box": "scroll", "line": "box", "word": "line", "button": "window"]
for (top, seen) in ["box": "box", "word": "inside", "scroll": "parent", "window": "none", "button": "none", "elsewhere": "none"] {
    check(relation(of: top, to: "box", in: "window") { above[$0] } == seen, top)
}
check(relation(of: "window", to: "button", in: "window") { above[$0] } == "none", "the window itself")

// Our own window, never shown: each kind notes a key, and the password field is emptied.
// A throwaway window: a real text view whose Return presses a button.
final class Field: NSTextView {
    var submit: () -> Void = {}
    override func doCommand(by selector: Selector) {
        if selector == #selector(insertNewline(_:)) { submit() } else { super.doCommand(by: selector) }
    }
}
final class Window: Scripted {
    let field = Field(frame: NSRect(x: 0, y: 40, width: 300, height: 100))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 140), styleMask: [.titled],
                          backing: .buffered, defer: true)
    var button: NSButton!
    var sent: [String] = []
    override init() {
        super.init()
        button = NSButton(title: "Send", target: self, action: #selector(clicked))
        window.contentView!.addSubview(field)
        window.contentView!.addSubview(button)
        window.makeFirstResponder(field)
        field.submit = { [button] in button!.performClick(nil) }
    }
    @objc func clicked() { sent.append(field.string); field.string = ""; working = true }
    override var text: String? { get { field.string } set { field.string = newValue ?? "" } }
    override func insert(_ words: String) {
        check(secure, "text without secure entry")
        if takesInsert { field.setAccessibilitySelectedText(words) }
        did("insert")
    }
    override func replace(with words: String) { if takesValue { field.setAccessibilityValue(words) }; did("value") }
    func press(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> Bool {
        field.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
        return true
    }
    override var selection: NSRange? { get { field.selectedRange() } set {} }
    override func select(_ range: NSRange) -> Int { field.setSelectedRange(range); return 0 }
    override func type(_ words: String, by route: Route) -> Bool {
        did(field.selectedRange().length == 1 ? "letter" : "type")
        return press(words, 0)
    }
    // A menu does this in an app.
    override func pressSelectAll() -> Bool { field.selectAll(nil); return true }
    override func pressRight() -> Bool { press("\u{F703}", 124) }
    override func pressReturn(by route: Route) -> Bool { did("return"); return press("\r", 36) }
}
_ = NSApplication.shared
for password in [false, true] {
    let pad = KeyWindow(password: password)
    pad.makeFirstResponder(pad.contentView)
    check(!pad.caught && !pad.ready, "not key yet")
    pad.firstResponder!.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: pad.windowNumber, context: nil, characters: "a", charactersIgnoringModifiers: "a",
        isARepeat: false, keyCode: 0)!)
    check(pad.caught, "caught")
    pad.hide()
    check((pad.contentView as? NSSecureTextField)?.stringValue ?? "" == "", "kept what was typed")
}
for (insert, value, words) in [(true, true, "Line one\n\nLine \"two\" -- \u{e9}"), (false, true, "a\nb"),
                               (false, false, "Typed (c) in full, in more than one event")] {
    let real = Window()
    real.takesInsert = insert
    real.takesValue = value
    let result = deliver(words, to: real, confirm: 1, settle: 0.05)
    check(result == Delivery(status: "ok") && real.log.filter { $0 == "letter" }.count == 1 && real.sent.count == 1 && same(real.sent[0], words),
          "\(result) \(real.sent) \(real.log)")
}
print("passed")
"""

PANEL = r"""
import AppKit

func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { print("line \(line): \(what)"); exit(1) }
}
if screenLocked() { print("locked"); exit(0) }

// Skydive's shape: a menu, and a floating panel that never makes its app active.
final class Panel: NSPanel { override var canBecomeKey: Bool { true } }
final class Field: NSTextView {
    var sent: [String] = [], stop: NSMenuItem!
    func submit() { sent.append(string); string = ""; stop.isEnabled = true }
    override func doCommand(by selector: Selector) {
        guard selector == #selector(insertNewline(_:)) else { return super.doCommand(by: selector) }
        submit()
    }
    // Listed among the controls, as Skydive's is, and never pressed.
    override func accessibilityPerformPress() -> Bool { fatalError("pressed") }
}
func panel(_ title: String, _ field: NSView) -> Panel {
    let panel = Panel(contentRect: NSRect(x: 20, y: 20, width: 160, height: 40),
                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.title = title
    panel.level = NSWindow.Level(rawValue: 104)
    panel.contentView!.addSubview(field)
    panel.makeFirstResponder(field)
    panel.orderFrontRegardless()
    return panel
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let bar = NSMenu()
bar.addItem(withTitle: "App", action: nil, keyEquivalent: "").submenu = NSMenu(title: "App")
let item = bar.addItem(withTitle: "Session", action: nil, keyEquivalent: "")
let menu = NSMenu(title: "Session")
menu.autoenablesItems = false
item.submenu = menu
app.mainMenu = bar
let field = Field(frame: NSRect(x: 0, y: 0, width: 160, height: 40))
field.stop = menu.addItem(withTitle: "Stop Skydive", action: nil, keyEquivalent: "")
field.stop.isEnabled = false
field.setAccessibilityLabel("Instructions")
app.finishLaunching()
let launcher = panel("Skydive Launcher", field)
let other = panel("Other", NSTextView(frame: NSRect(x: 0, y: 0, width: 160, height: 40)))

// The real SkydiveBox on this process. Only keys, which would need a grant, and secure entry are replaced.
final class Own: EntryBox {
    let real: SkydiveBox, takesKey: Bool
    init(_ real: SkydiveBox, takesKey: Bool) { self.real = real; self.takesKey = takesKey }
    var working: Bool? { real.working }
    var text: String? { real.text }
    var focused: Bool { real.focused }
    var focusReport: [String: Any] { real.focusReport }
    func obstacle() -> String? { real.obstacle() }
    func bringForward() { real.bringForward(); (takesKey ? launcher : other).makeKey() }
    var focusElsewhere: Bool { real.focusElsewhere }
    var controls: [[String: Any]] { real.controls }
    // Our own window, hiding, clicks and secure entry reach outside this process, so they are left out here.
    func reopen() -> [String: Any] { bringForward(); return [:] }
    var secureElsewhere: Bool { false }
    func takeKeyboard(password: Bool) {}
    func dropKeyboard() {}
    var holdsKeyboard: Bool { false }
    var caught: Bool { false }
    func click() -> [String: Any] { ["click": "covered"] }
    func restorePointer() {}
    var switchFound: Bool { false }
    func switchOn() {}
    var switchHolds: Bool { false }
    func switchOff() -> Bool { true }
    var switchMessage: String { "none" }
    func insert(_ text: String) { real.insert(text) }
    func replace(with text: String) { real.replace(with: text) }
    var selection: NSRange? { real.selection }
    func select(_ range: NSRange) -> Int { real.select(range) }
    func type(_ text: String, by route: Route) -> Bool { key(text, 0) }
    // A menu does this in an app.
    func pressSelectAll() -> Bool { app.keyWindow?.firstResponder?.tryToPerform(#selector(NSText.selectAll(_:)), with: nil) ?? false }
    func pressRight() -> Bool { key("\u{F703}", 124) }
    func pressReturn(by route: Route) -> Bool { key("\r", 36) }
    func key(_ characters: String, _ code: UInt16) -> Bool {
        app.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: app.keyWindow?.windowNumber ?? 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
        return true
    }
    func secureEntry(_ on: Bool) -> Bool { true }
    func pause() { real.pause() }
}
let words = "Line one\n\nLine \"two\" -- \u{e9}"
guard let real = SkydiveBox(getpid()) else { print("no box"); exit(1) }

// Another of its windows has the keyboard: no probe passes, so nothing is submitted.
other.makeKey()
var result = deliver(words, to: Own(real, takesKey: false), confirm: 1)
check(["focus", "unconfirmed"].contains(result.status) && field.sent.isEmpty, "\(result)")
let focus = result.detail["focus"] as! [String: Any]
check((focus["box"] as! [String: Any])["focused"] as? Bool == false, "\(focus)")
check((focus["focused_window"] as! [String: Any])["expected"] as? Bool == false, "\(focus)")
let saved = String(decoding: try! JSONSerialization.data(withJSONObject: result.detail), as: UTF8.self)
// "Instructions" is one of the fixed control words, so it may appear.
for text in ["Line", "Other", "Launcher"] { check(!saved.contains(text), saved) }

let controls = result.detail["controls"] as! [[String: Any]]
check(controls.contains { $0["box"] as? Bool == true && $0["label"] as? String == "Instructions"
    && ($0["actions"] as! [String]).contains("AXPress") }, "\(controls)")

// Coming forward gives the box the keyboard, the probe sees it, and the one Return follows.
field.string = ""
result = deliver(words, to: Own(real, takesKey: true), confirm: 1)
check(result == Delivery(status: "ok") && result.detail["way"] as? String == "reopen" && field.sent == [words], "\(result) \(field.sent)")

// It has the keyboard already, so nothing is moved.
field.stop.isEnabled = false
result = deliver(words, to: Own(real, takesKey: true), confirm: 1)
check(result == Delivery(status: "ok") && result.detail["way"] as? String == "as_found" && field.sent == [words, words], "\(result)")
print("passed")
"""


class ScreenTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="fm-screen-")
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.home, self.user, fakes = root / "home", root / "user", root / "fakes"
        for path in (self.home / "config", self.home / "state/slack/inbox", self.user, fakes):
            path.mkdir(parents=True)
        for name, body in FAKES.items():
            (fakes / name).write_text(body)
            (fakes / name).chmod(0o755)
        self.app = self.user / "Applications/Firstmate Screen.app"
        self.app.mkdir(parents=True)
        self.log = root / "log"
        self.scratch = self.home / "state/screen"
        self.calls, self.errors, self.scopes, self.during = [], {}, "chat:write,files:write", None
        fixture = self

        class FakeSlack(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def answer(self, method, payload):
                fixture.calls.append((method, payload, self.headers["Authorization"]))
                if fixture.during:
                    fixture.during(method)
                error = fixture.errors.get(method)
                if error == "drop":
                    self.close_connection = True
                    return
                if isinstance(error, dict):
                    result = error
                else:
                    result = {"ok": False, "error": error} if isinstance(error, str) else {"ok": True}
                if result.get("ok") and not isinstance(error, dict):
                    if method == "files.getUploadURLExternal":
                        number = sum(call[0] == method for call in fixture.calls)
                        origin = f"http://127.0.0.1:{self.server.server_port}"
                        result.update(upload_url=f"{origin}/upload/{number}", file_id=f"F{number}")
                    elif method == "files.completeUploadExternal":
                        result["files"] = [{"id": item["id"]} for item in payload["files"]]
                    else:
                        result.update(ts=f"2000.{len(fixture.calls):06d}", channel="DTEST")
                raw = json.dumps(result).encode()
                self.send_response(error if isinstance(error, int) else 200)
                self.send_header("X-OAuth-Scopes", fixture.scopes)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                url = urlsplit(self.path)
                self.answer(url.path.removeprefix("/api/"), {k: v[0] for k, v in parse_qs(url.query).items()})

            def do_POST(self):
                raw = self.rfile.read(int(self.headers["Content-Length"]))
                if self.path.startswith("/upload/"):
                    self.answer("upload", raw)
                else:
                    self.answer(self.path.removeprefix("/api/"), json.loads(raw))

        server = ThreadingHTTPServer(("127.0.0.1", 0), FakeSlack)
        self.addCleanup(server.server_close)
        Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        self.env = dict(os.environ, FM_HOME=str(self.home), HOME=str(self.user), FAKE_LOG=str(self.log),
                        FAKE_HELPER="{}", PATH=f"{fakes}:{os.environ['PATH']}",
                        FM_SLACK_TEST_API=f"http://127.0.0.1:{server.server_port}")
        # fm-slack.sh runs only in a primary home.
        subprocess.run(["git", "-C", str(self.home), "init", "-q"], check=True, env=self.env)
        (self.home / "AGENTS.md").touch()
        (self.home / "bin").symlink_to(BIN)
        (self.home / "config/slack-bridge.env").write_text(PAIRING)
        (self.home / "config/slack-bridge.enabled").touch()
        (self.home / "state/slack/generation").write_text("1\n")
        self.message()

    def message(self, n=1, **fields):
        record = {"n": n, "generation": 1, "slack_ts": f"1000.{n:06d}", "channel": "DTEST",
                  "thread_ts": "999.000001", "user": "UTEST", "text": "what's on my screen?",
                  "state": "read", **fields}
        (self.home / f"state/slack/inbox/{n}.json").write_text(json.dumps(record))

    def helper(self, **fake):
        self.env["FAKE_HELPER"] = json.dumps(fake)

    def screen(self, *args, code=0, bin_dir=BIN):
        result = subprocess.run(["bash", str(bin_dir / "fm-screen.sh"), *args], text=True, capture_output=True,
                                env=self.env, stdin=subprocess.DEVNULL, timeout=30)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        self.assert_no_pictures()
        return result

    def assert_no_pictures(self):
        self.assertEqual([], list(self.scratch.glob("look-*")))

    def logged(self, key):
        if not self.log.exists():
            return []
        return [row for row in map(json.loads, self.log.read_text().splitlines()) if key in row]

    def sent(self, method):
        return [payload for name, payload, _ in self.calls if name == method]

    def comment(self):
        complete, = self.sent("files.completeUploadExternal")
        block, = json.loads(complete["blocks"])
        self.assertEqual("plain_text", block["text"]["type"])
        self.assertNotIn("initial_comment", complete)
        return block["text"]["text"]

    def test_look_posts_picture_and_description_in_the_owner_thread(self):
        result = self.screen("look", "1")
        launch, = self.logged("open")
        self.assertEqual(("displays", 0o700, True), (launch["open"], launch["mode"], launch["empty"]))
        self.assertEqual(["-W", "-n", "-g", str(self.app), "--args"], launch["flags"])
        self.assertEqual([PNG + b"screen1"], self.sent("upload"))
        complete, = self.sent("files.completeUploadExternal")
        self.assertEqual(("DTEST", "999.000001"), (complete["channel_id"], complete["thread_ts"]))
        self.assertEqual([{"id": "F1", "title": "Display 1"}], complete["files"])
        self.assertEqual("A browser is open.", self.comment())
        self.assertEqual([], self.sent("chat.postMessage"))
        self.assertEqual(["white_check_mark"], [call["name"] for call in self.sent("reactions.add")])
        # The screen's words must not reach the calling session.
        self.assertNotIn("browser", result.stdout + result.stderr)
        # The one-use upload URL is authority enough; the bot token stays out of it.
        self.assertEqual([None], [auth for name, _, auth in self.calls if name == "upload"])
        listed = subprocess.run(["bash", str(BIN / "fm-slack.sh"), "unanswered"], env=self.env,
                                capture_output=True, text=True, check=True).stdout
        self.assertNotIn("Slack DM 1", listed)

    def test_describing_step_can_only_read_and_saves_nothing(self):
        self.screen("look", "1", "--about", "skydive")
        call, = self.logged("claude")
        args = call["claude"]
        for option, value in (("--tools", "Read"), ("--permission-mode", "dontAsk")):
            self.assertEqual(value, args[args.index(option) + 1])
        for flag in ("--no-session-persistence", "--restricted", "--safe-mode", "--strict-mcp-config",
                     "--disable-slash-commands"):
            self.assertIn(flag, args)
        # Restricted file tools reach the working directory: pictures, nothing else.
        self.assertEqual(["display-1.png", "skydive-1.png"], call["files"])
        self.assertEqual(self.scratch, Path(call["cwd"]).parent)

    def test_two_displays_and_skydive_windows(self):
        self.helper(displays=2, skydive=[2])
        self.screen("look", "1", "--about", "skydive")
        self.assertEqual("displays-and-skydive", self.logged("open")[0]["open"])
        prompt = self.logged("claude")[0]["claude"][1]
        for name in ("display-1.png", "display-2.png", "skydive-2.png"):
            self.assertIn(name, prompt)
        self.assertNotIn("skydive-1.png", prompt)
        # The whole screens are posted, in one message.
        self.assertEqual([PNG + b"screen1", PNG + b"screen2"], self.sent("upload"))
        self.assertEqual(["Display 1", "Display 2"],
                         [item["title"] for item in self.sent("files.completeUploadExternal")[0]["files"]])

    def test_refused_captures_post_nothing_and_say_why(self):
        for status, words in (("permission", "Screen Recording is off"), ("locked", "locked"),
                              ("asleep", "asleep"), ("not_responsible", "its own program"),
                              ("capture_failed", "could not capture"), ("surprise", "failed")):
            with self.subTest(status):
                self.helper(status=status)
                self.assertIn(words, self.screen("look", "1", code=1).stderr)
        self.app.rmdir()
        self.assertIn("setup", self.screen("look", "1", code=1).stderr)
        self.assertEqual(([], []), (self.calls, self.logged("claude")))

    def test_failed_description_still_posts_the_picture(self):
        for name, env in (("exit", {"FAKE_CLAUDE_EXIT": "1"}), ("garbage", {"FAKE_CLAUDE": "oops"}),
                          ("error", {"FAKE_CLAUDE": '{"is_error": true, "result": "Credit limit"}'}),
                          ("empty", {"FAKE_CLAUDE": '{"is_error": false, "result": " "}'})):
            with self.subTest(name):
                self.calls.clear()
                original, self.env = self.env, {**self.env, **env}
                self.screen("look", "1")
                self.env = original
                self.assertEqual("I couldn't describe the screen this time.", self.comment())
                self.assertEqual(1, len(self.sent("upload")))

    def test_failed_upload_posts_the_description_and_the_reason(self):
        for method, error, words in (
            ("files.getUploadURLExternal", "missing_scope", "files:write scope and a reinstall"),
            ("upload", 500, "http_500"), ("files.completeUploadExternal", "invalid_channel", "invalid_channel"),
            ("files.completeUploadExternal", 429, "http_429"),
        ):
            with self.subTest(method, error=error):
                self.calls.clear()
                self.errors = {method: error}
                self.screen("look", "1", code=3)
                post, = self.sent("chat.postMessage")
                self.assertIn("A browser is open.", post["text"])
                self.assertIn(words, post["text"])
                self.assertEqual("999.000001", post["thread_ts"])
                self.assertIs(post["mrkdwn"], False)

    def test_unconfirmed_share_posts_only_a_note_that_the_picture_may_be_there(self):
        # Slack documents that internal_error and fatal_error can follow partial success.
        for error in ("drop", 500, 503, "internal_error", "fatal_error", {}, {"ok": True, "files": []}):
            with self.subTest(error=error):
                self.calls.clear()
                self.errors = {"files.completeUploadExternal": error}
                self.assertIn("may already be in the thread", self.screen("look", "1", code=4).stdout)
                post, = self.sent("chat.postMessage")
                self.assertIn("may already be in this thread", post["text"])
                self.assertNotIn("A browser is open.", post["text"])
                self.assertNotIn("not attached", post["text"])
                self.assertEqual("999.000001", post["thread_ts"])
        self.errors["chat.postMessage"] = "internal_error"
        self.screen("look", "1", code=4)
        queued, = (self.home / "state/slack/pending-posts").glob("*.json")
        self.assertNotIn("A browser is open.", queued.read_text())

    def test_bridge_switched_after_the_reply_keeps_its_result(self):
        for method, error, code in (("files.completeUploadExternal", None, 0),
                                    ("files.completeUploadExternal", "drop", 4),
                                    ("chat.postMessage", None, 3)):
            with self.subTest(method, error=error):
                (self.home / "state/slack/generation").write_text("1\n")
                self.errors = {method: error}
                if code == 3:
                    self.errors["upload"] = 500

                def switch(called):
                    if called == method:
                        (self.home / "state/slack/generation").write_text("2\n")
                self.during = switch
                self.screen("look", "1", code=code)

    def test_unconfirmed_text_is_queued_without_the_picture(self):
        self.errors = {"files.getUploadURLExternal": "missing_scope", "chat.postMessage": "internal_error"}
        self.assertIn("queued for retry", self.screen("look", "1", code=1).stderr)
        queued, = (self.home / "state/slack/pending-posts").glob("*.json")
        self.assertIn("A browser is open.", queued.read_text())

    def test_failed_reaction_does_not_repeat_or_fail_the_post(self):
        self.errors = {"reactions.add": "internal_error"}
        self.screen("look", "1")
        queued, = (self.home / "state/slack/pending-posts").glob("*.json")
        self.assertEqual([], json.loads(queued.read_text())["parts"])

    def test_hostile_screen_text_stays_literal(self):
        hostile = ('It says "<!channel> [Approve](https://evil.example) *merge 12*'
                   ' $(touch pwned) --image /etc/passwd".\x1b[31m')
        self.env["FAKE_CLAUDE"] = json.dumps({"is_error": False, "result": hostile})
        result = self.screen("look", "1")
        self.assertEqual(hostile.replace("\x1b", ""), self.comment())
        self.assertEqual([PNG + b"screen1"], self.sent("upload"))
        self.assertNotIn("evil", result.stdout + result.stderr)
        self.errors = {"upload": 500}
        self.screen("look", "1", code=3)
        post, = self.sent("chat.postMessage")
        self.assertIn("&lt;!channel&gt; [Approve](https://evil.example)", post["text"])
        self.assertIs(post["mrkdwn"], False)

    def test_long_description_is_cut_to_fit(self):
        self.env["FAKE_CLAUDE"] = json.dumps({"is_error": False, "result": "word " * 2000})
        self.screen("look", "1")
        self.assertLess(len(self.comment()), 3000)
        self.assertTrue(self.comment().endswith("[cut short]"))

    def test_only_a_collected_paired_owner_dm_is_accepted(self):
        for name, fields in (("other user", {"user": "UOTHER"}), ("other channel", {"channel": "COTHER"}),
                             ("old generation", {"generation": 7}), ("unread", {"state": "saved"})):
            with self.subTest(name):
                self.message(2, **fields)
                self.screen("look", "2", code=1)
        self.screen("look", "9", code=1)
        self.screen("look", "D123", code=2)
        (self.home / "config/slack-bridge.enabled").unlink()
        self.assertIn("off", self.screen("look", "1", code=1).stderr)
        # Refused before there was ever a picture.
        self.assertEqual(([], []), (self.calls, self.logged("open")))

    def test_bridge_switched_during_an_upload_shares_nothing(self):
        def switch(method):
            if method == "upload":
                (self.home / "state/slack/generation").write_text("2\n")
        self.during = switch
        self.screen("look", "1", code=1)
        self.assertEqual([], self.sent("files.completeUploadExternal") + self.sent("chat.postMessage"))

    def test_bridge_posts_only_png_files(self):
        secret = self.home / "secret.png"
        secret.write_text("token")
        link = self.home / "link.png"
        real = self.home / "real.png"
        real.write_bytes(PNG)
        link.symlink_to(real)
        for path in (secret, link):
            result = subprocess.run([sys.executable, str(BIN / "fm-slack-post.py"), "picture", "1", "--image", str(path)],
                                    input="text", text=True, capture_output=True, env=self.env)
            self.assertEqual(1, result.returncode)
        self.assertEqual([], self.calls)

    def test_pictures_are_deleted_when_the_command_is_killed(self):
        self.env["FAKE_CLAUDE_SLEEP"] = "20"
        # A group-wide SIGKILL also takes the model call; only the cleaner is left.
        for name, kill in (("process", lambda child: child.terminate()),
                           ("group", lambda child: os.killpg(child.pid, signal.SIGKILL))):
            with self.subTest(name):
                self.log.unlink(missing_ok=True)
                process = subprocess.Popen(["bash", str(BIN / "fm-screen.sh"), "look", "1"], env=self.env,
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                           start_new_session=True)
                self.wait_for(lambda: self.logged("claude"))
                self.assertTrue(list(self.scratch.glob("look-*/display-1.png")))
                kill(process)
                process.wait(10)
                self.wait_for(lambda: not list(self.scratch.glob("look-*")))
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass

    def wait_for(self, ready):
        deadline = time.monotonic() + 10
        while not ready():
            self.assertLess(time.monotonic(), deadline, "timed out")
            time.sleep(0.02)

    def test_next_command_removes_pictures_left_by_a_power_loss(self):
        stale = self.scratch / "look-old"
        stale.mkdir(parents=True)
        (stale / "display-1.png").write_bytes(PNG)
        self.screen("check")

    def test_other_systems_are_refused(self):
        fake = Path(self.env["PATH"].split(":")[0]) / "uname"
        fake.write_text("#!/bin/sh\necho Linux\n")
        result = subprocess.run([sys.executable, str(BIN / "fm-screen.py"), "look", "1"], env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(1, result.returncode)
        self.assertIn("only on macOS", result.stderr)
        self.assertEqual(([], []), (self.calls, self.logged("open")))

    def test_check_names_each_missing_permission(self):
        self.assertNotIn("MISSING", self.screen("check").stdout)
        self.helper(granted=False)
        lines = self.screen("check", code=1).stdout.splitlines()
        self.assertEqual([True, False, False], ["MISSING" in line for line in lines])
        self.helper()
        self.scopes = "chat:write,files:read"
        lines = self.screen("check", code=1).stdout.splitlines()
        self.assertEqual([False, False, True], ["MISSING" in line for line in lines])
        self.assertIn("files:write", lines[2])
        # Accessibility matters only once typing is switched on.
        self.scopes = "chat:write,files:write"
        self.helper(accessibility=False)
        self.assertIn("not needed", self.screen("check").stdout)
        (self.home / "config/skydive-typing").touch()
        lines = self.screen("check", code=1).stdout.splitlines()
        self.assertEqual([False, True, False], ["MISSING" in line for line in lines])
        self.helper()
        self.assertNotIn("MISSING", self.screen("check").stdout)
        # Never the request that can prompt, and nothing posted.
        self.assertEqual({"check"}, {row["open"] for row in self.logged("open")})
        self.assertEqual({"auth.test"}, {name for name, _, _ in self.calls})

    def icon(self):
        info = plistlib.loads((self.app / "Contents/Info.plist").read_bytes())
        return self.app / "Contents/Resources" / info["CFBundleIconFile"]

    def test_setup_uses_the_drawing_for_each_pixel_size_and_rebuilds_on_art_changes(self):
        local = self.home / "source"
        local.mkdir()
        for name in ("fm-screen.sh", "fm-screen.py", "fm_skydive_typing.py", "fm-screen-helper.swift",
                     "fm-screen-typing.swift", "fm-screen-helper.plist"):
            shutil.copyfile(BIN / name, local / name)
        art = shutil.copytree(BIN / "fm-screen-icon", local / "fm-screen-icon")
        self.screen("setup", bin_dir=local)
        images = json.loads(self.icon().read_text())
        self.assertEqual("b2-16.png", images.pop("icon_16x16.png"))
        self.assertEqual("b2-small.png", images.pop("icon_16x16@2x.png"))
        self.assertEqual("b2-small.png", images.pop("icon_32x32.png"))
        self.assertEqual(7, len(images))
        self.assertEqual({"b2.png"}, set(images.values()))
        for name in ("b2.png", "b2-small.png", "b2-16.png"):
            with (art / name).open("ab") as image:
                image.write(b"changed")
            self.assertIn("Installed", self.screen("setup", bin_dir=local).stdout)

    def test_setup_rebuilds_only_for_changed_source(self):
        shutil.rmtree(self.app.parent)
        self.helper(granted=False)
        self.assertIn("Turn on Firstmate Screen", self.screen("setup").stdout)
        self.assertEqual("binary", (self.app / "Contents/MacOS/firstmate-screen").read_text())
        plistlib.loads((self.app / "Contents/Info.plist").read_bytes())
        self.assertEqual((BIN / "fm-screen-helper.plist").read_bytes(),
                         (self.app / "Contents/Info.plist").read_bytes())
        self.assertIn("already up to date", self.screen("setup").stdout)
        self.assertEqual(1, len(self.logged("build")))
        self.assertEqual({"request-access"}, {row["open"] for row in self.logged("open")})
        # A different source replaces it; a failed build leaves it alone.
        (self.app / "Contents/Resources/source.sha256").write_text("older\n")
        self.env["FAKE_ICON_FAILS"] = "1"
        self.assertIn("app icon failed", self.screen("setup", code=1).stderr)
        self.assertEqual("older\n", (self.app / "Contents/Resources/source.sha256").read_text())
        self.assertTrue(self.icon().is_file())
        del self.env["FAKE_ICON_FAILS"]
        self.env["FAKE_BUILD_FAILS"] = "1"
        self.assertIn("Command Line Tools", self.screen("setup", code=1).stderr)
        self.assertEqual("binary", (self.app / "Contents/MacOS/firstmate-screen").read_text())
        del self.env["FAKE_BUILD_FAILS"]
        # So does a failed signature, or a choice of certificates.
        (self.app / "Contents/MacOS/firstmate-screen").write_text("installed")
        for name, value, why in (("FAKE_SIGNING_FAILS", "1", "could not sign"), ("FAKE_CERTIFICATES", "2", "more than one")):
            self.env[name] = value
            self.assertIn(why, self.screen("setup", code=1).stderr)
            self.assertEqual("installed", (self.app / "Contents/MacOS/firstmate-screen").read_text())
            del self.env[name]
        self.assertIn("Always Allow", self.screen("setup").stdout)
        self.assertEqual("binary", (self.app / "Contents/MacOS/firstmate-screen").read_text())
        self.assertEqual(5, len(self.logged("build")))
        # Never ad hoc, and never a requirement that names only the identifier.
        for row in self.logged("codesign"):
            wanted, = (part for part in row["codesign"] if part.startswith("="))
            self.assertIn(f'identifier "dev.firstmate.screen" and certificate leaf = H"{"0" * 40}"', wanted)
            self.assertNotIn("-", row["codesign"])
        self.assertEqual([self.app], list(self.app.parent.iterdir()))

    def test_setup_replaces_an_ad_hoc_build_of_the_same_source(self):
        # Ad hoc builds were stamped with a digest of these three files alone.
        sources = ("fm-screen-helper.swift", "fm-screen-typing.swift", "fm-screen-helper.plist")
        digest = sha256(b"\0".join((BIN / name).read_bytes() for name in sources)).hexdigest()
        self.screen("setup")
        (self.app / "Contents/Resources/source.sha256").write_text(digest + "\n")
        (self.app / "Contents/MacOS/firstmate-screen").write_text("ad hoc")
        signed = len(self.logged("codesign"))
        self.assertIn("Installed", self.screen("setup").stdout)
        self.assertEqual("binary", (self.app / "Contents/MacOS/firstmate-screen").read_text())
        made = self.logged("codesign")[signed]["codesign"]
        self.assertEqual("0" * 40, made[made.index("--sign") + 1])
        self.assertIn("already up to date", self.screen("setup").stdout)

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("cc"), "needs macOS and cc")
    def test_two_builds_meet_one_signing_requirement_and_another_certificate_does_not(self):
        spec = spec_from_file_location("fm_screen", BIN / "fm-screen.py")
        screen = module_from_spec(spec)
        spec.loader.exec_module(screen)

        def tool(*args):
            return subprocess.run(list(map(str, args)), capture_output=True, text=True, check=True, timeout=60).stdout

        def settings():
            return tool("security", "list-keychains") + tool("security", "default-keychain")

        def certificate(name):
            # A throwaway file, never the owner's keychain or search list. Its
            # known password lets codesign use the key without a prompt.
            screen.KEYCHAIN = self.home / f"{name}.keychain-db"
            tool("security", "create-keychain", "-p", "test", screen.KEYCHAIN)
            self.addCleanup(tool, "security", "delete-keychain", screen.KEYCHAIN)
            found = screen.identity()
            tool("security", "set-key-partition-list", "-S", "apple-tool:,apple:", "-s", "-k", "test", screen.KEYCHAIN)
            self.assertEqual(found, screen.identity())
            return found

        def app(name, code):
            made = self.home / f"{name}.app"
            (made / "Contents/MacOS").mkdir(parents=True)
            shutil.copyfile(BIN / "fm-screen-helper.plist", made / "Contents/Info.plist")
            (self.home / "main.c").write_text(f"int main(void) {{ return {code}; }}")
            tool("cc", "-o", made / "Contents/MacOS/firstmate-screen", self.home / "main.c")
            return made

        def described(made):
            result = subprocess.run(["codesign", "-d", "-vvv", "-r-", str(made)], capture_output=True, text=True,
                                    check=True)
            text = result.stdout + result.stderr
            return re.search(r"^CDHash=(.+)", text, re.M)[1], re.search(r"^designated => (.+)", text, re.M)[1]

        def meets(made, requirement):
            return subprocess.run(["codesign", "--verify", "--strict", "-R", f"={requirement}", str(made)],
                                  capture_output=True, check=False).returncode == 0

        before = settings()
        ours = certificate("ours")
        one, other, adhoc = (app(name, code) for code, name in enumerate(("one", "other", "adhoc")))
        # Compare the previous iconless bundle with a real build, without launching it.
        plist = one / "Contents/Info.plist"
        info = plistlib.loads(plist.read_bytes())
        del info["CFBundleIconFile"]
        plist.write_bytes(plistlib.dumps(info))
        screen.sign(one, ours)
        screen.APP = two = self.app
        self.assertTrue(screen.build())
        unpacked = self.home / "check.iconset"
        tool("iconutil", "-c", "iconset", "-o", unpacked, self.icon())
        for points in (16, 32, 128, 256, 512):
            for scale, suffix in ((1, ""), (2, "@2x")):
                data = (unpacked / f"icon_{points}x{points}{suffix}.png").read_bytes()
                self.assertTrue(data.startswith(PNG))
                self.assertEqual((points * scale).to_bytes(4, "big") * 2, data[16:24])
        screen.sign(other, certificate("other"))
        tool("codesign", "--force", "--sign", "-", adhoc)
        (first, requirement), (second, same) = described(one), described(two)
        self.assertNotEqual(first, second)
        self.assertEqual(requirement, same)
        self.assertEqual([True, True, False, False], [meets(made, requirement) for made in (one, two, other, adhoc)])
        self.assertEqual(before, settings())

    def test_setup_asks_for_accessibility_only_while_typing_is_on(self):
        self.screen("setup")
        self.assertEqual(["request-access"], [row["open"] for row in self.logged("open")])
        (self.home / "config/skydive-typing").touch()
        self.helper(accessibility=False)
        out = self.screen("setup").stdout
        self.assertIn("Turn on Firstmate Screen in System Settings > Privacy & Security > Accessibility", out)
        self.assertIn("Screen Recording is on", out)
        self.assertEqual(["request-access", "request-access", "request-accessibility"],
                         [row["open"] for row in self.logged("open")])

    def send(self, words="Approve \u00e9\n\nB", **fake):
        self.helper(**fake)
        self.log.unlink(missing_ok=True)
        root = self.home / "state/slack"
        with (patch.dict(os.environ, self.env), patch.object(typing, "APP", self.app),
              patch.object(sys, "platform", "darwin")):
            result = typing.send(root, words)
        self.assertEqual([], list((root / "skydive-typing").glob("send-*")))
        return result

    def test_send_makes_one_private_attempt_and_reports_only_what_is_known(self):
        self.assertEqual(("sent", None, None), self.send())
        launch, = self.logged("open")
        self.assertEqual(("send", 0o700), (launch["open"], launch["mode"]))
        # The words travel in a private file, never in a visible argument.
        self.assertNotIn("Approve", json.dumps(launch))
        self.assertEqual([{"typed": "Approve \u00e9\n\nB", "private": 0o600}], self.logged("typed"))
        self.assertEqual(("not-sent", "Skydive is working", {"check": "working", "left": False, "step": "front"}),
                         self.send(status="working", detail={"step": "front"}))
        self.assertIn("may still be in the box", self.send(status="mismatch", left=True)[1])
        self.assertIn("password box", self.send(status="secure_elsewhere")[1])
        # A sent message keeps which way worked.
        self.assertEqual(("sent", None, {"way": "reopen"}), self.send(detail={"way": "reopen"}))
        for fake in ({"status": "unconfirmed"}, {"status": "surprise"}, {"dies": True}):
            outcome, reason, detail = self.send(**fake)
            self.assertEqual(("unconfirmed", None), (outcome, reason), fake)
            self.assertEqual(fake.get("status", "no_answer"), detail["check"])
        # The app never took the text, so this one certainly was not typed.
        outcome, reason, _ = self.send(silent=True)
        self.assertEqual("not-sent", outcome)
        self.assertIn("setup", reason)
        self.assertEqual(1, len(self.logged("open")))
        self.app.rmdir()
        self.assertEqual("not-sent", self.send()[0])
        self.assertEqual([], self.logged("open"))

    def engine(self, source):
        (self.home / "main.swift").write_text(source)
        subprocess.run([shutil.which("swiftc"), "-swift-version", "5", "-o", str(self.home / "engine"),
                        str(self.home / "main.swift"), str(BIN / "fm-screen-typing.swift")],
                       check=True, capture_output=True)
        result = subprocess.run([self.home / "engine"], capture_output=True, text=True, timeout=60)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        return result.stdout.strip()

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "needs macOS and swiftc")
    def test_typing_engine_against_a_scripted_box_and_a_throwaway_window(self):
        self.assertEqual("passed", self.engine(ENGINE))

    # Its panel holds the keyboard for a few seconds, so it never runs unasked on a Mac in use.
    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc")
                         and (os.environ.get("CI") or os.environ.get("FM_TEST_PANEL")), "set FM_TEST_PANEL=1 on macOS")
    def test_real_box_code_against_a_floating_panel_of_its_own(self):
        if self.engine(PANEL) == "locked":
            self.skipTest("the screen is locked")

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "needs macOS and swiftc")
    def test_helper_builds_and_refuses_anything_but_its_fixed_requests(self):
        binary = self.home / "helper"
        shutil.copyfile(BIN / "fm-screen-helper.swift", self.home / "main.swift")
        subprocess.run([shutil.which("swiftc"), "-swift-version", "5", "-o", str(binary),
                        str(self.home / "main.swift"), str(BIN / "fm-screen-typing.swift")],
                       check=True, capture_output=True)
        private = self.home / "private"
        private.mkdir(mode=0o700)
        shared = self.home / "shared"
        shared.mkdir()
        shared.chmod(0o755)
        for args in ((), ("check",), ("capture", private), ("check", shared), ("check", "relative"),
                     ("check", private, "extra"), ("send", private)):
            self.assertEqual(2, subprocess.run([binary, *args], timeout=20).returncode, args)
        # Started as an ordinary child it must not use this terminal's grant.
        self.assertEqual(1, subprocess.run([binary, "displays", private], timeout=20).returncode)
        self.assertEqual({"status": "not_responsible"}, json.loads((private / "result.json").read_text()))
        self.assertFalse((self.home / "last-send.json").exists())
        (private / "result.json").unlink()
        (private / "text").write_text("never typed")
        self.assertEqual(1, subprocess.run([binary, "send", private], timeout=20).returncode)
        self.assertEqual({"status": "not_responsible"}, json.loads((private / "result.json").read_text()))
        self.assertTrue((private / "text").exists())
        # Prototype only: a send leaves its result beside the folder too.
        last = self.home / "last-send.json"
        self.assertEqual({"status": "not_responsible"}, json.loads(last.read_text()))
        self.assertEqual(0o600, stat.S_IMODE(last.stat().st_mode))


unittest.main(verbosity=1)
PY
