#!/usr/bin/env bash
# Drive fm-screen.sh (fm-screen.py, fm-screen-helper.swift, fm-screen-helper.plist),
# the picture entries of fm-slack-post.py through fm-slack.sh, the looks that
# fm-skydive.py takes at a running job, and the sending half of fm_skydive_typing.py. LaunchServices, the model and the build tools are PATH
# fakes and Slack is a loopback server. On macOS we also build and sign the app
# in a fixture with a throwaway keychain. fm-screen-typing.swift runs
# against a scripted box and a throwaway window of its own, and
# with CI or FM_TEST_PANEL=1 against a floating panel. fm-screen-buttons.swift
# shows its window only then too. The Continue press runs
# against a stand-in panel outside every display. Nothing here captures a screen,
# prompts for a permission, types into or presses another app, or posts anywhere.
# Name tests, such as ScreenTest.test_x, to run only those.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
python3 - "$@" "$ROOT/bin" <<'PY'
from importlib.util import module_from_spec, spec_from_file_location
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import shutil
import signal
import subprocess
import sys
import tempfile
from threading import Thread
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

BIN = Path(sys.argv.pop())
sys.path.insert(0, str(BIN))
sys.dont_write_bytecode = True
import fm_skydive_typing as typing

OPENING = "Skydive stopped without saying it was done. You may need to tell it to continue."
HOW_TO_ANSWER = ("To answer from Slack, start your message with !skydive."
                 " If you answered at the Mac, press the button so I keep checking.")
PNG = b"\x89PNG\r\n\x1a\n"
SCREEN = PNG + b"\0\0\0\rIHDR" + (3000).to_bytes(4, "big") + (2000).to_bytes(4, "big") + b"screen"
PAIRING = """SLACK_WORKSPACE_ID=TTEST
SLACK_APP_ID=ATEST
SLACK_OWNER_USER_ID=UTEST
SLACK_DM_CHANNEL_ID=DTEST
"""
WINDOW = r"""
import AppKit

func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { print("line \(line): \(what)"); exit(1) }
}
final class Key: NSWindow { override var canBecomeKey: Bool { true } }
@MainActor func test() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let files = FileManager.default
    func read(_ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
    guard let buttons = JobButtons(folder) else { print("no display"); return }
    let panel = buttons.panel, front = NSWorkspace.shared.frontmostApplication
    let typing = Key(contentRect: CGRect(x: 0, y: 0, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
    typing.isReleasedWhenClosed = false
    typing.makeKeyAndOrderFront(nil)
    let had = app.keyWindow
    check(buttons.step() && !panel.isVisible, "shown before the job was sent")
    files.createFile(atPath: folder.appendingPathComponent("show").path, contents: nil)
    check(buttons.step() && panel.isVisible && panel.title == "Firstmate", "not shown")
    check(NSScreen.screens.contains { $0.visibleFrame.contains(panel.frame) }, "off screen: \(panel.frame)")
    check(panel.level > .floating && panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary])
          && !panel.hidesOnDeactivate, "can be covered")
    // Asking for the keyboard, and a real click, leave it where it was.
    panel.makeKey()
    let all = panel.contentView!.subviews.compactMap { $0 as? NSButton }
    check(all.map(\.title) == ["Done", "Question"], "\(all)")
    for button in all {
        // What another app sees, which may be the button's cell.
        let seen = NSAccessibility.unignoredDescendant(of: button) as? NSAccessibilityProtocol
        check(seen?.accessibilityRole() == .button && seen?.accessibilityTitle() == button.title, "accessibility")
        check(button.acceptsFirstMouse(for: nil) && button.isEnabled, "first click is lost")
        // AppKit can answer false for a press that it made, so only the click tells.
        _ = seen?.accessibilityPerformPress()
        check(read("click") == button.title.lowercased(), "\(String(describing: read("click")))")
        try? files.removeItem(at: folder.appendingPathComponent("click"))
    }
    check(!panel.isKeyWindow && !panel.isMainWindow && app.keyWindow === had, "took the keyboard")
    check(NSWorkspace.shared.frontmostApplication == front, "came to the front")
    check(buttons.step(), "ended early")
    try? files.removeItem(at: folder)
    check(!buttons.step(), "stays after its job")
    print("passed")
}
MainActor.assumeIsolated { test() }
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
if request == "buttons":
    if not fake.get("old_app"):
        (work / "result.json").write_text(json.dumps({"status": fake.get("window", "ok")}))
    sys.exit(0)
if "found" in fake:
    result["found"] = fake["found"]
if request == "replace" and not fake.get("silent"):
    with open(os.environ["FAKE_LOG"], "a") as log:
        log.write(json.dumps({"agreed": json.loads((work / "agreed").read_text())}) + "\\n")
if request in ("send", "replace") and not fake.get("silent"):
    draft, line = work / "text", work / "line"
    with open(os.environ["FAKE_LOG"], "a") as log:
        log.write(json.dumps({"typed": draft.read_text(), "private": stat.S_IMODE(draft.stat().st_mode),
                              "line": line.read_text() if line.exists() else None}) + "\\n")
    draft.unlink()
if request == "continue" and not fake.get("silent"):
    (work / "once").unlink()
if fake.get("silent") or fake.get("dies"):
    sys.exit(0)
if request.startswith("displays") and result["status"] == "ok":
    result["displays"] = []
    for n in range(1, fake.get("displays", 1) + 1):
        entry = {"screen": f"display-{n}.png"}
        size = b"".join(edge.to_bytes(4, "big") for edge in fake.get("size", [3000, 2000]))
        (work / entry["screen"]).write_bytes(b"\\x89PNG\\r\\n\\x1a\\n\\0\\0\\0\\rIHDR" + size + b"screen%d" % n)
        if request.endswith("skydive") and n in fake.get("skydive", [1]):
            entry["skydive"] = f"skydive-{n}.png"
            (work / entry["skydive"]).write_bytes(b"\\x89PNG\\r\\n\\x1a\\nskydive%d" % n)
        result["displays"].append(entry)
(work / "result.json").write_text(json.dumps(result))
""",
    "claude": """#!/usr/bin/env python3
import json, os, sys, time
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps({"claude": sys.argv[1:], "cwd": os.getcwd(), "files": sorted(os.listdir(".")), "prompt": sys.stdin.read(),
                          "pictures": {n: open(n, "rb").read()[24:].decode() for n in os.listdir(".")}}) + "\\n")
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
if [ "$1" = -c ]; then
  echo "{\\"crop\\": [$2, $3, $5, $6]}" >> "$FAKE_LOG"
  [ -z "$FAKE_CROP_FAILS" ] || exit 1
  printf '\\211PNG\\r\\n\\032\\ncrop of %s' "${7##*/}" > "$9"
  exit
fi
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

// Named checks are what docs/skydive-promises.md points at. A name is printed
// only once everything since its checking() has run.
var current: String?
func checking(_ next: String?) {
    if let current { print("ok - engine: \(current)") }
    current = next
}
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { return }
    print("line \(line): \(what)")
    if let current { print("not ok - engine: \(current)") }
    exit(1)
}

// Every box logs what was done to it. `on` changes it just after an action.
class Scripted: EntryBox {
    var text: String? = ""
    var working: Bool? = false
    var blocked: String?, words = ""
    var takesInsert = true, takesValue = true, submits = true
    // Keys do nothing until the box has the keyboard, which hiding and showing Skydive gives it.
    var hasKeyboard = false, takesKeyboard = true, commands = true, arrows = true, saysFocused = true
    var selection: NSRange?, selects = true, focusedElsewhere = false, secureElsewhere = false
    var letters = true, clears = true
    // The keyboard can come some pauses after reopening. The box may then select all of its
    // text, and keys sent before that are lost or come late.
    var delay = 0, arriving = 0, selectsAll = false, keepsEarly = false, keepsLate = false
    var late: [() -> Void] = []
    var log: [String] = []
    var on: (Scripted, String) -> Void = { _, _ in }
    func arrive() {
        hasKeyboard = takesKeyboard
        if selectsAll { selection = NSRange(location: 0, length: text!.utf16.count) }
        late.forEach { $0() }
        late = []
    }
    func did(_ what: String) { log.append(what); on(self, what) }
    var focused: Bool { hasKeyboard && saysFocused }
    var focusReport: [String: Any] { ["front": hasKeyboard] }
    func obstacle() -> String? { blocked ?? (working == nil ? "unknown_state" : nil) }
    func reopen() -> [String: Bool] { arriving = delay; if delay == 0 { arrive() }; did("reopen"); return ["hid": true] }
    func insert(_ words: String) { if takesInsert { text! += words }; did("insert") }
    func replace(with words: String) { if words.isEmpty ? clears : takesValue { text = words }; did(words.isEmpty ? "clear" : "value") }
    func select(_ range: NSRange) { if selects { selection = range } }
    func key(_ what: String, _ effect: @escaping () -> Void) -> Bool {
        check(same(text, words) && working != nil && blocked == nil && !focusedElsewhere, "\(what) after a change: \(log)")
        check(!log.contains("return"), "a key after Return: \(log)")
        if hasKeyboard { effect() } else if log.contains("reopen") ? keepsLate : keepsEarly { late.append(effect) }
        did(what)
        return true
    }
    func type(_ typed: String) -> Bool {
        check(typed == (text! as NSString).substring(with: selection!), "typed something else: \(typed)")
        return key("character") { [self] in
            guard letters else { return }
            text = (text! as NSString).replacingCharacters(in: selection!, with: typed)
            selection = NSRange(location: selection!.location + typed.utf16.count, length: 0)
        }
    }
    func pressSelectAll() -> Bool { key("all") { [self] in if commands { selection = NSRange(location: 0, length: text!.utf16.count) } } }
    func pressRight() -> Bool { key("right") { [self] in if arrows { selection = NSRange(location: NSMaxRange(selection!), length: 0) } } }
    func pressReturn() -> Bool { key("return") { [self] in check(focused, "Return without focus"); if submits { text = ""; working = true } } }
    func pause() { usleep(1000); if arriving > 0 { arriving -= 1; if arriving == 0 { arrive() } } }
}

func run(_ words: String = "Yes, approve.\n\n\u{e9}", adding ending: String = "", prepare: TimeInterval = 12,
         replacing agreed: Agreed? = nil,
         _ change: (Scripted) -> Void = { _ in })
    -> (Delivery, Scripted) {
    let box = Scripted()
    box.words = words
    change(box)
    let result = deliver(words, adding: ending, to: box, replacing: agreed, prepare: prepare, confirm: 0.05, pace: 0.02)
    check(box.log.filter { $0 == "return" }.count <= 1, "Return was repeated")
    if result.status == "ok" { check(Set(result.detail.keys).isSubset(of: ["method", "probes", "reopened", "joined", "wiped", "replaced", "line"]), "\(result.detail)") }
    check(JSONSerialization.isValidJSONObject(result.detail), "\(result.detail)")
    if !["ok", "unconfirmed"].contains(result.status) { check(!box.log.contains("return"), "Return after \(result)") }
    return (result, box)
}
func probes(_ result: Delivery) -> [String: String] { result.detail["probes"] as! [String: String] }

checking("one Return, after every key arrives")
// Skydive is not moved when keys already reach its box.
let proof = ["right", "character", "all", "right"], unheard = ["right", "right"]
var (result, box) = run { $0.hasKeyboard = true }
check(result == Delivery(status: "ok") && box.log == ["insert"] + proof + ["return"], "\(result) \(box.log)")
check(probes(result) == ["as_found": "passed"] && result.detail["method"] as? String == "insert", "\(result.detail)")
// Otherwise it is hidden and shown again, and asked once more before the one Return.
(result, box) = run()
check(result == Delivery(status: "ok") && box.log == ["insert"] + unheard + ["reopen"] + proof + ["return"], "\(result) \(box.log)")
check(probes(result) == ["as_found": "no_key", "reopened": "passed"]
      && result.detail["reopened"] as? [String: Bool] == ["hid": true], "\(result.detail)")

checking("nothing is touched while locked")
for working in [false, true] {
    for reason in ["locked", "voice", "unknown_state"] {
        (result, box) = run { $0.blocked = reason; $0.working = working }
        check(result == Delivery(status: reason) && box.log.isEmpty, reason)
    }
}
checking("other text in the box stays")
for working in [false, true] {
    (result, box) = run { $0.text = "mine"; $0.working = working }
    check(result == Delivery(status: "draft") && box.text == "mine" && box.log.isEmpty, "draft")
    check(result.found == "mine" && result.detail["working"] as? Bool == working, "\(result)")
}
checking(nil)
(result, box) = run { $0.working = nil }
check(result == Delivery(status: "unknown_state") && box.log.isEmpty, "\(result)")

// The box takes only its value, or nothing.
(result, box) = run { $0.takesInsert = false }
check(result.status == "ok" && box.log.prefix(2) == ["insert", "value"] && result.detail["method"] as? String == "value", "\(box.log)")
(result, box) = run { $0.takesInsert = false; $0.takesValue = false }
check(result == Delivery(status: "mismatch") && box.log == ["insert", "value"], "\(result) \(box.log)")
// Text that a line break of its own may have sent is not put in again.
(result, box) = run { $0.on = { box, what in if what == "insert" { box.text = ""; box.working = true } } }
check(result == Delivery(status: "unconfirmed") && box.log == ["insert"], "\(result) \(box.log)")

checking("no Return unless keys reach the box")
// No Return unless every key of the probe arrives. The text is cleared, and where it stopped is saved.
for (stopped, change) in [("not_selected", { $0.selects = false }), ("no_key", { $0.takesKeyboard = false }), ("no_key", { $0.arrows = false }),
                          ("no_character", { $0.letters = false }), ("no_select_all", { $0.commands = false }),
                          ("no_arrow", { $0.on = { box, what in if what != "right" { box.arrows = what != "all" } } }),
                          ("other_focus", { $0.focusedElsewhere = true })] as [(String, (Scripted) -> Void)] {
    (result, box) = run { change($0) }
    check(result == Delivery(status: "focus") && box.text == "" && probes(result)["reopened"] == stopped, "\(stopped): \(result) \(box.log)")
    check(result.detail["step"] as? String == "keyboard" && result.detail["focus"] is [String: Bool], "\(result.detail)")
}
(result, box) = run { $0.saysFocused = false }
check(result == Delivery(status: "focus") && box.text == "" && result.detail["step"] as? String == "return", "Skydive names no focus: \(result)")
checking("a password box elsewhere")
// A password box elsewhere: keys that already arrive are enough, but Skydive is not brought forward over it.
(result, box) = run { $0.secureElsewhere = true; $0.hasKeyboard = true }
check(result.status == "ok", "\(result)")
(result, box) = run { $0.secureElsewhere = true }
check(result == Delivery(status: "secure_elsewhere") && box.text == "" && box.log == ["insert"] + unheard + ["clear"], "\(result) \(box.log)")

checking("a change before Return stops the send")
// A change at any moment before Return stops the send, and only our own exact text is cleared.
for moment in ["insert", "reopen"] + proof {
    for (reason, change) in [("mismatch", { $0.text! += "Y" }), ("unknown_state", { $0.working = nil }),
                             ("locked", { $0.blocked = "locked" })] as [(String, (Scripted) -> Void)] {
        (result, box) = run { $0.on = { box, what in if what == moment { change(box) } } }
        let changed = reason == "mismatch"
        check(result == Delivery(status: reason, left: changed) && box.log.contains("clear") != changed
              && (changed || box.text == ""), "\(moment) \(reason): \(result) \(box.log)")
        check(result.found == (changed ? box.text : nil), "\(moment) \(reason): \(result)")
    }
}
(result, box) = run("\u{e9}") { $0.on = { box, what in if what == "insert" { box.text = "e\u{301}" } } }
check(result == Delivery(status: "mismatch", left: true) && !box.log.contains("clear"), "\(result) \(box.log)")
checking(nil)
(result, box) = run(prepare: 0)
check(result == Delivery(status: "slow") && box.text == "", "slow")

// A box that gets the keyboard late, and selects everything then, never has its text replaced or changed.
for (early, later) in [(false, false), (false, true), (true, false), (true, true)] {
    for delay in [0, 1, 3, 6, 10, 14, 18] {
        (result, box) = run { $0.selectsAll = true; $0.keepsEarly = early; $0.keepsLate = later; $0.delay = delay }
        check(["ok", "focus"].contains(result.status) && box.text == "" && result.detail["wiped"] == nil,
              "early \(early) later \(later) after \(delay): \(result) \(box.log)")
        check(delay > 0 || result.status == "ok", "\(result) \(box.log)")
    }
}

// A Select All that comes only after the check gave up on it does not stop the send or change the text.
for delay in [12, 14, 17, 20, 23, 26, 30, 35, 40] {
    (result, box) = run { box in
        box.hasKeyboard = true
        box.commands = false
        box.on = { box, what in
            guard what == "all", !box.commands else { return }
            box.commands = true
            box.late = [{ box.selection = NSRange(location: 0, length: box.text!.utf16.count) }]
            box.arriving = delay
        }
    }
    check(result == Delivery(status: "ok") && result.found == nil, "after \(delay): \(result) \(box.log)")
}

// If the test letter still replaces the whole text, it is cleared and everything is tried once more.
func wiping(_ times: Int, _ box: Scripted) {
    var left = times
    box.hasKeyboard = true
    box.on = { box, what in if what == "character", left > 0 { left -= 1; box.text = "Y" } }
}
(result, box) = run { wiping(1, $0) }
check(result == Delivery(status: "ok") && result.detail["wiped"] as? [String: String] == ["as_found": "no_character"]
      && box.log == ["insert", "right", "character", "clear", "insert"] + proof + ["return"], "\(result) \(box.log)")
(result, box) = run { wiping(9, $0) }
check(result == Delivery(status: "wiped") && result.found == nil && box.text == ""
      && box.log == ["insert", "right", "character", "clear", "insert", "right", "character", "clear"], "\(result) \(box.log)")
(result, box) = run { wiping(1, $0); $0.clears = false }
check(result == Delivery(status: "not_cleared", left: true) && box.log == ["insert", "right", "character", "clear"], "\(result) \(box.log)")
// The second try has every check of the first.
(result, box) = run { box in
    wiping(1, box)
    let wipe = box.on
    box.on = { box, what in wipe(box, what); if what == "clear" { box.blocked = "locked" } }
}
check(result == Delivery(status: "locked") && box.log.last == "clear", "\(result) \(box.log)")
// The text of the first try alone can make an idle Skydive look busy.
(result, box) = run { box in
    wiping(1, box)
    let wipe = box.on
    box.on = { box, what in wipe(box, what); if what == "insert" { box.working = true } }
}
check(result == Delivery(status: "ok") && result.detail["joined"] == nil, "\(result) \(box.log)")
checking("text that is not ours is never cleared")
// The letter with anything else, or before the whole text was seen in the box, is not ours to clear.
for (moment, text) in [("character", "YY"), ("character", "N"), ("insert", "Y")] {
    (result, box) = run { $0.hasKeyboard = true; $0.on = { box, what in if what == moment { box.text = text } } }
    check(result == Delivery(status: "mismatch", left: true) && result.found == text && box.text == text
          && !box.log.contains("clear"), "\(text): \(result) \(box.log)")
}
// With other text in the box, the reading taken then is handed back.
for (before, after) in [(false, true), (true, true), (true, false)] {
    (result, box) = run { $0.working = before; $0.on = { box, what in if what == "insert" { box.text = "N"; box.working = after } } }
    check(result.detail["working"] as? Bool == after, "\(result)")
}

checking("only the agreed text is cleared")
// Other text is cleared only if it is exactly what the owner was shown. fm_skydive_typing.py made this fingerprint.
let agreed = try! JSONDecoder().decode(Agreed.self, from: Data(#"AGREED"#.utf8)), theirs = "mine \u{e9}\u{1F600}"
(result, box) = run(replacing: agreed) { $0.hasKeyboard = true; $0.text = theirs }
check(result == Delivery(status: "ok") && result.detail["replaced"] as? Bool == true
      && box.log == ["clear", "insert"] + proof + ["return"], "\(result) \(box.log)")
(result, box) = run(replacing: agreed) { $0.hasKeyboard = true }
check(result == Delivery(status: "ok") && result.detail["replaced"] == nil && box.log == ["insert"] + proof + ["return"], "\(result) \(box.log)")
for other in [theirs + " ", "mine e\u{301}\u{1F600}", "Y"] {
    (result, box) = run(replacing: agreed) { $0.text = other }
    check(result == Delivery(status: "draft") && result.found == other && same(box.text, other) && box.log.isEmpty, "\(result) \(box.log)")
}
for reason in ["locked", "voice"] {
    (result, box) = run(replacing: agreed) { $0.text = theirs; $0.blocked = reason }
    check(result == Delivery(status: reason) && box.log.isEmpty, "\(result) \(box.log)")
}
(result, box) = run(replacing: agreed) { $0.text = theirs; $0.clears = false }
check(result == Delivery(status: "not_cleared", left: true) && box.log == ["clear"], "\(result) \(box.log)")
// Later text is not covered by that yes.
(result, box) = run(replacing: agreed) { $0.text = theirs; $0.on = { box, what in if what == "insert" { box.text = theirs } } }
check(result == Delivery(status: "mismatch", left: true) && result.found == theirs && result.detail["replaced"] as? Bool == true, "\(result)")

checking(nil)
// The probe types one whole character, a plain letter or digit if there is one.
for (words, text, at) in [("\"Yes\"", "Y", 1), ("\u{1F600} e\u{301} 7", "7", 6), (" \u{1F600}!", "\u{1F600}", 1), ("\n\u{306f}\u{3044}", "\u{306f}", 1)] {
    let found = testCharacter(words)!
    check(found.text == text && found.range == NSRange(location: at, length: text.utf16.count), "\(found)")
    check(run(words).0.status == "ok", words)
}
check(testCharacter(" \n") == nil, "nothing to type")

checking("an unclear result is left alone")
// After Return, anything short of cleared and working is unconfirmed and left alone.
(result, box) = run { $0.submits = false }
check(result == Delivery(status: "unconfirmed") && box.log.last == "return" && box.text != "", "\(box.log)")
for change in [{ $0.working = false }, { $0.text = nil }, { $0.text = "more" }] as [(Scripted) -> Void] {
    (result, box) = run { $0.on = { box, what in if what == "return" { change(box) } } }
    check(result.status == "unconfirmed" && box.log.last == "return" && result.detail["step"] as? String == "confirm", "\(result)")
}

checking(nil)
// Skydive takes text while it works, with the same checks and keys. Then only the emptied box confirms it.
func joined(_ result: Delivery) -> Bool { result.detail["joined"] as? Bool == true }
(result, box) = run { $0.working = true }
check(result == Delivery(status: "ok") && joined(result) && box.log == ["insert"] + unheard + ["reopen"] + proof + ["return"], "\(result) \(box.log)")
(result, box) = run { $0.working = true; $0.submits = false }
check(result == Delivery(status: "unconfirmed") && joined(result) && same(box.text, box.words) && box.log.last == "return", "\(result) \(box.log)")
for change in [{ $0.text = nil }, { $0.text = "more" }] as [(Scripted) -> Void] {
    (result, box) = run { $0.working = true; $0.on = { box, what in if what == "return" { change(box) } } }
    check(result.status == "unconfirmed" && box.log.last == "return", "\(result)")
}
for (change, status) in [({ $0.takesKeyboard = false }, "focus"), ({ $0.on = { box, what in if what == "all" { box.text! += "Y" } } }, "mismatch")]
    as [((Scripted) -> Void, String)] {
    (result, box) = run { $0.working = true; change($0) }
    check(result == Delivery(status: status, left: status == "mismatch") && joined(result), "\(result) \(box.log)")
}
// The job may end, another may start, or entering text alone may turn the menu item on.
// What counts is whether one ran before typing.
for moment in ["insert", "reopen"] + proof + ["return"] {
    for before in [true, false] where before || moment != "return" {
        (result, box) = run { $0.working = before; $0.on = { box, what in if what == moment { box.working = !before } } }
        check(result == Delivery(status: "ok") && result.detail["joined"] as? Bool == (before ? true : nil)
              && box.log.last == "return", "\(moment) \(before): \(result) \(box.log)")
    }
}
// In a running job nothing shows whether a line break of the text sent it, so only text without one is put in again.
(result, box) = run("Yes") { $0.working = true; $0.takesInsert = false }
check(result.status == "ok" && box.log.prefix(2) == ["insert", "value"], "\(result) \(box.log)")
(result, box) = run("Yes\nno") { $0.working = true; $0.takesInsert = false }
check(result == Delivery(status: "unconfirmed") && joined(result) && box.log == ["insert"], "\(result) \(box.log)")

checking("the line is part of the checked text, and only of a new job")
// A new job's text ends with the added line, and that whole text is what every check compares.
let ending = "\n\nClick Done."
(result, box) = run("Go", adding: ending) { $0.words = "Go" + ending; $0.on = { box, what in if what == "return" { check(box.log.first == "insert", "order") } } }
check(result == Delivery(status: "ok") && result.detail["line"] as? Bool == true, "\(result)")
(result, box) = run("Go", adding: ending) { $0.on = { box, what in if what == "insert" { check(same(box.text, "Go" + ending), "typed \(box.text!)"); box.text = "Go" } } }
check(result == Delivery(status: "mismatch", left: true) && box.text == "Go", "a lost line is a change: \(result)")
// The second try after a wipe, and a replacement, each put in the words and the line once.
for (wipes, box_text) in [(1, ""), (0, theirs), (1, theirs)] {
    var put: [String] = []
    (result, box) = run("Yes", adding: ending, replacing: agreed) { box in
        box.words = "Yes" + ending
        if wipes > 0 { wiping(wipes, box) } else { box.hasKeyboard = true }
        box.text = box_text
        let before = box.on
        box.on = { box, what in if what == "insert" { put.append(box.text!) }; before(box, what) }
    }
    check(result == Delivery(status: "ok") && result.detail["line"] as? Bool == true
          && put == Array(repeating: "Yes" + ending, count: wipes + 1), "\(wipes) \(box_text): \(result) \(put)")
}
// An answer into a running job gets nothing added.
(result, box) = run("Go", adding: ending) { $0.working = true }
check(result == Delivery(status: "ok") && joined(result) && result.detail["line"] == nil, "\(result)")

checking(nil)
// The window goes in the corner farthest from Skydive, on a display of any origin.
let area = CGRect(x: -1000, y: 100, width: 1000, height: 800), size = CGSize(width: 300, height: 100)
check(corner(size, in: area, avoiding: []) == CGPoint(x: -316, y: 784), "top right")
check(corner(size, in: area, avoiding: [CGRect(x: -520, y: 700, width: 509, height: 200)]) == CGPoint(x: -984, y: 116), "bottom left")
check(corner(size, in: area, avoiding: [CGRect(x: -1000, y: 100, width: 509, height: 200)]) == CGPoint(x: -316, y: 784), "top right again")
// It waits a while to be shown, and then only for as long as the watch keeps touching it.
var lease = Lease(now: 0)
check(!lease.expired(beat: nil, now: 170) && lease.expired(beat: nil, now: 181), "never shown")
lease = Lease(now: 0)
for now in stride(from: 50.0, through: 500, by: 50) { check(!lease.expired(beat: Date(timeIntervalSince1970: now), now: now), "\(now)") }
check(!lease.expired(beat: Date(timeIntervalSince1970: 500), now: 559) && lease.expired(beat: Date(timeIntervalSince1970: 500), now: 561), "crashed")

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
        button = NSButton(title: "Send", target: self, action: #selector(press))
        window.contentView!.addSubview(field)
        window.contentView!.addSubview(button)
        window.makeFirstResponder(field)
        field.submit = { [button] in button!.performClick(nil) }
    }
    @objc func press() { sent.append(field.string); field.string = ""; working = true }
    override var text: String? { get { field.string } set { field.string = newValue ?? "" } }
    override func insert(_ words: String) {
        if takesInsert { field.setAccessibilitySelectedText(words) }
        did("insert")
    }
    override func replace(with words: String) { if takesValue { field.setAccessibilityValue(words) }; did("value") }
    func key(_ words: String, _ code: UInt16) -> Bool {
        field.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: words,
            charactersIgnoringModifiers: words, isARepeat: false, keyCode: code)!)
        return true
    }
    override var focused: Bool { true }
    override var selection: NSRange? { get { field.selectedRange() } set {} }
    override func select(_ range: NSRange) { field.setSelectedRange(range) }
    override func type(_ words: String) -> Bool { key(words, 0) }
    // A menu does this in an app.
    override func pressSelectAll() -> Bool { field.selectAll(nil); return true }
    override func pressRight() -> Bool { key("\u{F703}", 124) }
    override func pressReturn() -> Bool { did("return"); return key("\r", 36) }
}
_ = NSApplication.shared
for (insert, words, working) in [(true, "Line one\n\nLine \"two\" -- \u{e9}", false), (false, "a\nb", false),
                                 (true, "1. One\n    \u{25e6} Two\n        \u{25aa} Three\n\u{2022} Four", false),
                                 (true, "Line one\nLine two", true), (false, "ab", true)] {
    let real = Window()
    real.takesInsert = insert
    real.working = working
    let result = deliver(words, to: real, confirm: 1)
    check(result == Delivery(status: "ok") && real.sent.count == 1 && same(real.sent[0], words),
          "\(result) \(real.sent) \(real.log)")
}

checking("Continue is pressed once, only on a usage pause")
// Continue: one press of the one right button, only while Skydive says it paused for usage.
final class Paused: PausedPanel {
    var locked = false, working: Bool? = false, seen = PanelLook(), presses = 0, claims = 0
    var after: (Paused) -> Void = { $0.seen.paused = false; $0.seen.buttons = []; $0.working = true }
    init() { seen.hasBox = true; seen.paused = true; seen.buttons = [(true, true)] }
    func look() -> PanelLook { seen }
    func pressContinue() -> Int { check(claims == 1, "pressed before it was claimed"); presses += 1; after(self); return -25204 }
    func pause() { usleep(1000) }
}
func press(claimed: Bool = true, _ change: (Paused) -> Void = { _ in }) -> (Delivery, Paused) {
    let panel = Paused()
    change(panel)
    let result = resume(panel, claim: { panel.claims += 1; return claimed }, confirm: 0.05)
    check(JSONSerialization.isValidJSONObject(result.detail), "\(result.detail)")
    return (result, panel)
}
var (pressed, panel) = press()
check(pressed.status == "ok" && panel.presses == 1 && pressed.detail["press"] as? Int == -25204, "\(pressed)")
for (reason, change) in [
    ("locked", { $0.locked = true }), ("unknown_state", { $0.working = nil }), ("unreadable", { $0.seen.complete = false }),
    ("no_box", { $0.seen.hasBox = false }), ("not_paused", { $0.seen.paused = false }), ("no_button", { $0.seen.buttons = [] }),
    ("no_button", { $0.seen.buttons = [(false, true)] }), ("several_buttons", { $0.seen.buttons.append((true, true)) }),
    ("no_press", { $0.seen.buttons = [(true, false)] })] as [(String, (Paused) -> Void)] {
    (pressed, panel) = press(change)
    check(pressed.status == reason && panel.presses == 0 && panel.claims == 0, "\(reason): \(pressed)")
}
(pressed, panel) = press(claimed: false)
check(pressed.status == "withdrawn" && panel.presses == 0, "\(pressed)")
// A paused job may already count as working, and either sign may be the one that goes.
for change in [{ $0.working = true }, { $0.after = { $0.seen.buttons = []; $0.working = true } },
               { $0.after = { $0.seen.paused = false; $0.working = true } }] as [(Paused) -> Void] {
    (pressed, panel) = press(change)
    check(pressed.status == "ok" && panel.presses == 1, "\(pressed)")
}
// Anything less is unconfirmed, and never pressed again.
for after in [{ _ in }, { $0.working = true }, { $0.seen.paused = false; $0.seen.buttons = [] },
              { $0.seen.paused = false; $0.working = nil }, { $0.seen.buttons = [(false, true)]; $0.working = true },
              { $0.seen = PanelLook(); $0.seen.complete = false; $0.working = true }] as [(Paused) -> Void] {
    (pressed, panel) = press { $0.after = after }
    check(pressed.status == "unconfirmed" && panel.presses == 1 && pressed.detail["after"] != nil, "\(pressed)")
}
checking(nil)
print("passed")
"""

# Shaped like a paused Skydive, built with AppKit and with SwiftUI. It is outside
# every display and never takes the keyboard, so it can run on a Mac in use.
STANDIN = r"""
import AppKit
import SwiftUI

func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { print("line \(line): \(what)"); exit(1) }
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
let stop = menu.addItem(withTitle: "Stop Skydive", action: nil, keyEquivalent: "")
app.finishLaunching()
let panel = NSPanel(contentRect: NSRect(x: -30000, y: -30000, width: 400, height: 300),
                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
panel.title = "Skydive Launcher"
let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 160, height: 40))
field.setAccessibilityLabel("Instructions")

var pressed: [String] = []
final class Target: NSObject {
    @objc func press(_ sender: NSButton) { hit(sender.title) }
}
let target = Target()
func hit(_ name: String) {
    pressed.append(name)
    if name == "Continue" { stop.isEnabled = true; show([], []) }
}
func button(_ title: String, enabled: Bool = true) -> NSButton {
    let button = NSButton(title: title, target: target, action: #selector(Target.press(_:)))
    button.isEnabled = enabled
    return button
}
func show(_ texts: [String], _ buttons: [NSView]) {
    let row = NSView(frame: NSRect(x: 0, y: 50, width: 400, height: 200))
    for view in texts.map({ NSTextField(labelWithString: $0) }) + buttons { row.addSubview(view) }
    let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    content.addSubview(field)
    content.addSubview(row)
    panel.contentView = content
}
/// The real SkydiveBox on this process, whether or not this Mac's screen is locked.
final class Own: PausedPanel {
    let real: SkydiveBox
    init(_ real: SkydiveBox) { self.real = real }
    var locked: Bool { false }
    var working: Bool? { real.working }
    func look() -> PanelLook { real.look() }
    func pressContinue() -> Int { real.pressContinue() }
    func pause() { real.pause() }
}
func attempt() -> Delivery {
    pressed = []
    stop.isEnabled = false
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    guard let real = SkydiveBox(getpid()) else { print("no box"); exit(1) }
    let result = resume(Own(real), claim: { true }, confirm: 1)
    let saved = String(decoding: try! JSONSerialization.data(withJSONObject: result.detail), as: UTF8.self)
    for text in ["weekly", "49", "Approve", "purchase", "Launcher", "Instructions", "secret"] {
        check(!saved.contains(text), saved)
    }
    return result
}
let line = "Paused \u{b7} 49% of weekly limit left"
panel.orderFrontRegardless()
check(NSScreen.screens.allSatisfy { !$0.frame.intersects(panel.frame) }, "the stand-in is on a display")

for texts in [[line], ["Paused", "49% of weekly limit left"], ["Paused", "\u{b7}", "49% of weekly limit left"], ["secret", line]] {
    show(texts, [button("Stop"), button("Continue")])
    let result = attempt()
    check(result.status == "ok" && pressed == ["Continue"], "\(texts): \(result) \(pressed)")
}
let approval = "Approve this purchase to continue?"
let described = button("Continue")
described.setAccessibilityLabel("Approve purchase")
for (reason, texts, buttons) in [
    ("not_paused", [approval], [button("Continue")]),
    ("not_paused", ["Paused"], [button("Continue")]),
    ("not_paused", ["49% of weekly limit left"], [button("Continue")]),
    ("not_paused", ["secret " + line], [button("Continue")]),
    ("not_paused", ["Paused", approval, "49% of weekly limit left"], [button("Continue")]),
    ("not_paused", ["49% of weekly limit left", "Paused"], [button("Continue")]),
    ("no_button", [line], [button("Approve")]), ("no_button", [line], [button("Continue", enabled: false)]),
    ("no_button", [line], [button("Continue purchase")]), ("no_button", [line], [described]),
    ("several_buttons", [line, approval], [button("Continue"), button("Continue")]),
] as [(String, [String], [NSButton])] {
    show(texts, buttons)
    let result = attempt()
    check(result.status == reason && pressed.isEmpty, "\(reason): \(result) \(pressed)")
}
// "Paused" about one thing and the usage shown somewhere else are not the pause.
show(["Paused", approval], [button("Continue")])
panel.contentView!.addSubview(NSTextField(labelWithString: "49% of weekly limit left"))
check(attempt().status == "not_paused" && pressed.isEmpty, "two separate texts counted as the pause")
// The owner's own draft is not Skydive saying that it paused.
field.string = line
show([approval], [button("Continue")])
check(attempt().status == "not_paused" && pressed.isEmpty, "a draft counted as the pause")
field.string = ""

struct Pause: View {
    let text: String
    var body: some View {
        VStack { HStack { Text(text); Button("Continue") { hit("Continue") } } }
    }
}
for (text, status) in [(line, "ok"), (approval, "not_paused")] {
    show([], [])
    let host = NSHostingView(rootView: Pause(text: text))
    host.frame = NSRect(x: 0, y: 50, width: 400, height: 200)
    panel.contentView!.addSubview(host)
    let result = attempt()
    check(result.status == status && pressed.count == (status == "ok" ? 1 : 0), "SwiftUI: \(result) \(pressed)")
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
    var takesReturn = true
    override func doCommand(by selector: Selector) {
        guard selector == #selector(insertNewline(_:)) else { return super.doCommand(by: selector) }
        guard takesReturn else { return }
        sent.append(string); string = ""; stop.isEnabled = true
    }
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

// The real SkydiveBox on this process. Only keys, which would need a grant, and hiding are replaced.
final class Own: EntryBox {
    let real: SkydiveBox, takesKey: Bool
    init(_ real: SkydiveBox, takesKey: Bool) { self.real = real; self.takesKey = takesKey }
    var working: Bool? { real.working }
    var text: String? { real.text }
    var focused: Bool { real.focused }
    var focusReport: [String: Any] { real.focusReport }
    func obstacle() -> String? { real.obstacle() }
    // Hiding, and secure entry elsewhere, reach outside this process.
    func reopen() -> [String: Bool] { (takesKey ? launcher : other).makeKey(); return [:] }
    var secureElsewhere: Bool { false }
    var focusedElsewhere: Bool { real.focusedElsewhere }
    var selection: NSRange? { real.selection }
    func select(_ range: NSRange) { real.select(range) }
    func insert(_ text: String) { real.insert(text) }
    func replace(with text: String) { real.replace(with: text) }
    func type(_ text: String) -> Bool { key(text, 0) }
    // A menu does this in an app.
    func pressSelectAll() -> Bool { app.sendAction(#selector(NSText.selectAll(_:)), to: app.keyWindow?.firstResponder, from: nil) }
    func pressRight() -> Bool { key("\u{F703}", 124) }
    func pressReturn() -> Bool { key("\r", 36) }
    func key(_ characters: String, _ code: UInt16) -> Bool {
        app.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: app.keyWindow?.windowNumber ?? 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
        return true
    }
    func pause() { real.pause() }
}
let words = "Line one\n\nLine \"two\" -- \u{e9}"
guard let real = SkydiveBox(getpid()) else { print("no box"); exit(1) }

// Another of its windows has the keyboard: the text goes in, no probe passes, and it is cleared.
other.makeKey()
var result = deliver(words, to: Own(real, takesKey: false), confirm: 1)
check(result == Delivery(status: "focus") && field.sent.isEmpty && field.string == "", "\(result)")
let focus = result.detail["focus"] as! [String: Any]
check((focus["box"] as! [String: Any])["focused"] as? Bool == false, "\(focus)")
check((focus["focused_window"] as! [String: Any])["expected"] as? Bool == false, "\(focus)")
let saved = String(decoding: try! JSONSerialization.data(withJSONObject: result.detail), as: UTF8.self)
for text in ["Line", "Other", "Launcher", "Instructions"] { check(!saved.contains(text), saved) }

result = deliver(words, to: Own(real, takesKey: true), confirm: 1)
check(result == Delivery(status: "ok") && field.sent == [words]
      && (result.detail["probes"] as! [String: String])["reopened"] == "passed", "\(result) \(field.sent)")
// Now it has the keyboard already.
field.stop.isEnabled = false
result = deliver(words, to: Own(real, takesKey: true), confirm: 1)
check(result == Delivery(status: "ok") && field.sent == [words, words]
      && result.detail["probes"] as! [String: String] == ["as_found": "passed"]
      && result.detail["joined"] == nil, "\(result) \(field.sent)")
// It is working since that Return. Text that its box keeps then was not taken.
check(real.working == true && real.obstacle() == nil, "\(String(describing: real.working))")
result = deliver(words, to: Own(real, takesKey: true), confirm: 1)
check(result == Delivery(status: "ok") && field.sent == [words, words, words]
      && result.detail["joined"] as? Bool == true, "\(result) \(field.sent)")
field.takesReturn = false
result = deliver(words, to: Own(real, takesKey: true), confirm: 0.3)
check(result == Delivery(status: "unconfirmed") && field.sent.count == 3 && field.string == words, "\(result) \(field.sent)")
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
        self.stored = None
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
                    elif method == "files.info":
                        origin = f"http://127.0.0.1:{self.server.server_port}"
                        result["file"] = {"url_private_download": f"{origin}/private/{payload['file']}"}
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
                if url.path.startswith("/private/"):
                    number = int(url.path.rsplit("F", 1)[1])
                    fixture.calls.append(("download", number, self.headers["Authorization"]))
                    raw = fixture.stored or fixture.sent("upload")[number - 1]
                    self.send_response(fixture.errors.get("download", 200))
                    self.send_header("Content-Type", "image/png")
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    self.wfile.write(raw)
                    return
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

    def screen(self, *args, code=0, bin_dir=BIN, question=None):
        result = subprocess.run(["bash", str(bin_dir / "fm-screen.sh"), *args], text=True, capture_output=True,
                                env=self.env, input=question or "", timeout=30)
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
        self.assertEqual([SCREEN + b"1"], self.sent("upload"))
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

    def reply(self, answer, region=None, wrap="%s", **more):
        self.env["FAKE_CLAUDE"] = json.dumps(
            {"is_error": False, "result": wrap % json.dumps({"answer": answer, "region": region, **more})})

    def test_question_is_answered_with_a_close_up(self):
        place = {"picture": "display-1.png", "left": 0.79, "top": 0.25, "right": 0.81, "bottom": 0.27}
        self.reply("Yes, a lone 4 near the upper right.", place)
        question = 'do you see a "4"?\nand where? $(touch pwned)'
        result = self.screen("look", "1", "--question", "-", question=question)
        call, = self.logged("claude")
        self.assertIn(json.dumps(question), call["prompt"])
        self.assertNotIn("do you see", json.dumps(call["claude"]) + result.stdout + result.stderr)
        self.assertEqual("Yes, a lone 4 near the upper right.", self.comment())
        self.assertEqual([PNG + b"crop of display-1.png", SCREEN + b"1"], self.sent("upload"))
        self.assertEqual(["Close up", "Display 1"],
                         [item["title"] for item in self.sent("files.completeUploadExternal")[0]["files"]])
        # Height, width, top, left: the place in the middle, with its surroundings.
        self.assertEqual([{"crop": [333, 500, 354, 2150]}], self.logged("crop"))

    def test_close_up_stays_inside_the_picture(self):
        for name, edges, size, crop in (
            ("corner", (0, 0, 0.01, 0.01), [3000, 2000], [333, 500, 0, 1]),  # sips centres an offset of 0 0
            ("far corner", (0.99, 0.99, 1, 1), [3000, 2000], [333, 500, 1667, 2500]),
            ("tall", (0.4, 0, 0.6, 0.9), [3000, 2000], [2000, 900, 0, 1050]),
            ("full width", (0, 0, 1, 0.1), [3000, 2000], [333, 3000, 1, 0]),
            ("low", (0.5, 0.5, 0.6, 0.6), [1000, 200], [200, 480, 0, 310]),
        ):
            with self.subTest(name):
                self.log.unlink(missing_ok=True)
                self.helper(size=size)
                self.reply("Yes.", dict(zip(("left", "top", "right", "bottom"), edges), picture="display-1.png"))
                self.screen("look", "1", "--question", "-", question="where?")
                self.assertEqual([{"crop": crop}], self.logged("crop"))

    def test_bad_region_means_no_close_up(self):
        good = {"picture": "display-1.png", "left": 0.1, "top": 0.1, "right": 0.2, "bottom": 0.2}
        for region in (None, "here", [], {}, {**good, "picture": "../../secret.png"}, {**good, "picture": ["x"]},
                       {**good, "picture": "display-2.png"}, {**good, "left": -0.1}, {**good, "right": 1.2},
                       {**good, "left": 0.3}, {**good, "top": "0.1"}, {**good, "top": True},
                       {**good, "top": float("nan")}, {**good, "right": float("inf")},
                       {**good, "left": 0, "top": 0, "right": 1, "bottom": 1}):
            with self.subTest(region=region):
                self.calls.clear()
                self.reply("Yes.", region)
                self.screen("look", "1", "--question", "-", question="where?")
                self.assertEqual(("Yes.", 1), (self.comment(), len(self.sent("upload"))))
        self.assertEqual([], self.logged("crop"))
        self.calls.clear()
        self.env["FAKE_CROP_FAILS"] = "1"
        self.reply("Yes.", good)
        self.screen("look", "1", "--question", "-", question="where?")
        self.assertEqual(("Yes.", 1), (self.comment(), len(self.sent("upload"))))
        self.assertEqual(1, len(self.logged("crop")))

    def test_answers_outside_the_structure(self):
        for name, raw, said in (("fenced", '```json\n{"answer": "No.", "region": null}\n```', "No."),
                                ("plain", "No, I don't see one.", "No, I don't see one."),
                                ("broken", '{"answer": "No', "I couldn't answer that from the picture this time."),
                                ("no answer", '{"region": null}', "I couldn't answer that from the picture this time."),
                                ("wrong type", '{"answer": 4}', "I couldn't answer that from the picture this time.")):
            with self.subTest(name):
                self.calls.clear()
                self.env["FAKE_CLAUDE"] = json.dumps({"is_error": False, "result": raw})
                self.screen("look", "1", "--question", "-", question="a 4?")
                self.assertEqual(said, self.comment())

    def test_unusable_question_takes_no_picture(self):
        for text in (" \n", "x" * 8001):
            self.assertIn("question", self.screen("look", "1", "--question", "-", code=1, question=text).stderr)
        path = self.home / "question"
        path.write_text("from a file")
        self.screen("look", "1", "--question", str(path), code=2)
        self.assertEqual(([], []), (self.calls, self.logged("open")))

    def test_recent_question_uses_the_picture_just_posted(self):
        self.helper(displays=2)
        self.reply("Yes.", {"picture": "display-1.png", "left": 0.1, "top": 0.1, "right": 0.2, "bottom": 0.2})
        self.screen("look", "1", "--question", "-", question="a 4?")
        saved = json.loads((self.home / "state/slack/pictures.json").read_text())
        taken = saved["999.000001"]["taken"]
        # The close-up is F1. Only what finds the screens again is kept.
        self.assertEqual({"999.000001": {"generation": 1, "channel": "DTEST", "taken": taken, "files": ["F2", "F3"]}},
                         saved)
        self.message(2)
        for turn in (1, 2):
            # The second follow-up reads the copy the first one posted.
            uploads = self.sent("upload")
            self.screen("look", "2", "--recent", "--question", "-", question="and a 5?")
            self.assertEqual(1, len(self.logged("open")))
            self.assertEqual({"display-1.png": "screen1", "display-2.png": "screen2"}, self.logged("claude")[-1]["pictures"])
            self.assertEqual([SCREEN + b"1", SCREEN + b"2"], self.sent("upload")[len(uploads) + 1:])
            self.assertIn("Bearer xoxb-fixture", [auth for name, _, auth in self.calls if name == "download"])
            said = json.loads(self.sent("files.completeUploadExternal")[-1]["blocks"])[0]["text"]["text"]
            self.assertEqual("Yes.\n\nFrom the picture taken at "
                             + time.strftime("%-I:%M %p", time.localtime(taken)) + ".", said)
        saved = json.loads((self.home / "state/slack/pictures.json").read_text())
        self.assertEqual(taken, saved["999.000001"]["taken"])
        # Looking again takes a new one.
        self.screen("look", "2", "--question", "-", question="now?")
        self.assertEqual(2, len(self.logged("open")))

    def test_unavailable_recent_picture_is_replaced_by_a_new_one(self):
        path = self.home / "state/slack/pictures.json"
        self.screen("look", "1")
        saved = json.loads(path.read_text())
        last = saved["999.000001"]
        none = "there is no picture from the last hour in this DM"
        for name, record, errors, stored, why in (
            ("other DM", {"999.000001": {**last, "channel": "DOTHER"}}, {}, None, none),
            ("old", {"999.000001": {**last, "taken": int(time.time()) - 3601}}, {}, None, none),
            ("switched", {"999.000001": {**last, "generation": 7}}, {}, None, none),
            ("deleted", saved, {"files.info": "file_not_found"}, None, "file_not_found"),
            ("denied", saved, {"download": 403}, SCREEN + b"1", "files:read"),
            ("not a picture", saved, {}, b"<html>", "something else"),
        ):
            with self.subTest(name):
                path.write_text(json.dumps(record))
                self.calls.clear()
                self.errors, self.stored = errors, stored
                before = len(self.logged("open"))
                self.screen("look", "1", "--recent")
                self.assertEqual(before + 1, len(self.logged("open")))
                self.assertIn("A browser is open.\n\nThis is a new picture: ", self.comment())
                self.assertIn(why, self.comment())
                self.assertEqual({"display-1.png": "screen1"}, self.logged("claude")[-1]["pictures"])
        path.write_text("oops")
        self.errors, self.stored = {}, None
        self.calls.clear()
        self.screen("look", "1", "--recent")
        self.assertIn("This is a new picture: ", self.comment())
        self.assertIn("999.000001", json.loads(path.read_text()))

    def recent(self, n):
        self.screen("look", str(n), "--recent")
        return json.loads(self.sent("files.completeUploadExternal")[-1]["blocks"])[0]["text"]["text"]

    def test_recent_uses_the_newest_picture_in_the_dm_without_one_in_the_thread(self):
        path = self.home / "state/slack/pictures.json"
        for n in (1, 2, 3):
            self.message(n, thread_ts=f"1000.{n:06d}")
        self.screen("look", "1")
        self.screen("look", "2")
        saved = json.loads(path.read_text())
        saved["1000.000001"]["taken"] -= 120
        path.write_text(json.dumps(saved))
        for n, file in ((3, 2), (1, 1)):
            path.write_text(json.dumps(saved))
            said = self.recent(n)
            taken = saved[f"1000.{file:06d}"]["taken"]
            self.assertIn("From the picture taken at " + time.strftime("%-I:%M %p", time.localtime(taken)), said)
            self.assertEqual(file, self.sent("download")[-1])
        self.assertEqual(2, len(self.logged("open")))

    def test_recent_skips_pictures_older_than_one_slack_did_not_confirm(self):
        path = self.home / "state/slack/pictures.json"
        for n in (1, 2, 3):
            self.message(n, thread_ts=f"1000.{n:06d}")
        for error, code in (("drop", 4), ("not_allowed", 3)):
            for failed, follow_up in ((1, 1), (2, 2), (2, 3)):
                with self.subTest(code=code, failed=failed, follow_up=follow_up):
                    path.unlink(missing_ok=True)
                    self.errors = {}
                    self.screen("look", "1")
                    self.errors = {"files.completeUploadExternal": error}
                    self.screen("look", str(failed), code=code)
                    self.errors = {}
                    before = len(self.logged("open"))
                    said = self.recent(follow_up)
                    self.assertIn("This is a new picture: the last picture may not have reached Slack.", said)
                    self.assertEqual(before + 1, len(self.logged("open")))
                    # The new picture is one that a follow-up can use.
                    self.assertIn("From the picture taken at ", self.recent(follow_up))

    def test_stopped_skydive_is_checked_against_the_message_that_was_sent(self):
        words = "What is 2+2? secret-words"
        for outcome, unsure in (("sent", False), ("unconfirmed", True)):
            with self.subTest(outcome):
                self.calls.clear()
                self.message(3, text="!skydive " + words, skydive={"text": words, "outcome": outcome, "state": "replied"})
                self.reply("Skydive answered 4.")
                result = self.screen("look", "3", "--about", "skydive")
                call = self.logged("claude")[-1]
                self.assertIn(json.dumps(words), call["prompt"])
                self.assertEqual(unsure, "not certain" in call["prompt"])
                self.assertEqual("Skydive answered 4.", self.comment())
                self.assertNotIn("secret-words", json.dumps(call["claude"]) + result.stdout + result.stderr)
        self.message(3, skydive={"text": words, "outcome": "not-sent", "state": "replied"})
        self.env.pop("FAKE_CLAUDE")
        self.screen("look", "3", "--about", "skydive")
        self.assertNotIn("secret-words", self.logged("claude")[-1]["prompt"])
        # The owner's own question comes before the message's words.
        self.message(3, skydive={"text": words, "outcome": "sent", "state": "replied"})
        self.screen("look", "3", "--about", "skydive", "--question", "-", question="is it blue?")
        self.assertIn("is it blue?", self.logged("claude")[-1]["prompt"])
        self.assertNotIn("secret-words", self.logged("claude")[-1]["prompt"])

    def test_stopped_skydive_is_not_judged_once_a_newer_message_was_sent(self):
        def sent(n, outcome="sent"):
            self.message(n, skydive={"text": f"words {n}", "outcome": outcome, "state": "replied"})
        sent(9)
        for outcome in ("sent", "unconfirmed"):
            with self.subTest(outcome):
                self.calls.clear()
                sent(10, outcome)
                self.screen("look", "9", "--about", "skydive", code=3)
                post, = self.sent("chat.postMessage")
                self.assertEqual("999.000001", post["thread_ts"])
                self.assertIn("Another message was sent to Skydive since", post["text"])
                self.assertEqual([], self.sent("upload"))
        self.assertEqual(([], []), (self.logged("open"), self.logged("claude")))
        # The newest message is judged, and one that never reached Skydive does not count.
        self.screen("look", "10", "--about", "skydive")
        sent(10, "not-sent")
        self.screen("look", "9", "--about", "skydive")
        self.assertEqual(["words 10", "words 9"],
                         [re.search(r"words \d+", call["prompt"])[0] for call in self.logged("claude")])
        # One that went into the running job belongs to the same job.
        for outcome in ("sent", "unconfirmed"):
            self.message(10, skydive={"text": "words 10", "outcome": outcome, "state": "replied", "detail": {"joined": True}})
            self.screen("look", "9", "--about", "skydive")
            self.assertIn("words 9", self.logged("claude")[-1]["prompt"])
        # A press of Continue goes on with the same job, and has no words to compare.
        self.message(11, skydive={"continue": True, "outcome": "sent", "state": "replied"})
        for number, words in ((9, True), (11, False)):
            self.screen("look", str(number), "--about", "skydive")
            self.assertEqual(words, "words 9" in self.logged("claude")[-1]["prompt"])
        # A request to watch has no words of its own, so it still gets a description.
        sent(10)
        self.screen("look", "1", "--about", "skydive")

    def watching(self, n=1, **fields):
        """A watched job that started at 1000, with the real watch, picture command and posting."""
        sky = SimpleNamespace(path=self.home / "state/slack/skydive.json", turns=[])
        display = [0, 0, 1920, 1080]
        panel = [104, 1526, 2, 509, 150]
        sky.idle = [[display], [[104, 1526, 2, 509, 116]]]
        sky.work = [[display], [panel, [106, *display]]]
        # One sample lacks the panel.
        sky.blip = [[display], [[106, *display]]]
        sky.moved = [[display], [[104, 40, 600, 509, 150], [106, *display]]]
        sky.another = [[display], [panel, [106, *display], [0, 300, 300, 600, 400]]]
        sky.typed = [[display], [[104, 1526, 2, 509, 184], [106, *display]]]

        def call(name, *args, now=None):
            # A new module each time, so that nothing is kept outside the saved watch.
            with patch.dict(os.environ, self.env, clear=True):
                module = runpy.run_path(str(BIN / "fm-skydive.py"))
                bridge = module["posting"].Slack(self.home)
                with patch.dict(module["tick"].__globals__, start_turn=sky.turns.append, start_runner=lambda _: None,
                                sample=lambda _: sky.work), \
                        patch("time.time", (lambda: now) if now else time.time):
                    return module[name](*(bridge if arg is call else arg for arg in args))

        def command(action, dm, now, sent=False):
            call("command", call, SimpleNamespace(action=action, dm=dm, sent=sent), None, now=now)

        def tick(now, reading=sky.work):
            """Returns the turn this check started, if any."""
            before = len(sky.turns)
            sky.going = call("tick", call, sky.path, json.loads(sky.path.read_text()), reading, now)
            return sky.turns[-1] if len(sky.turns) > before else None

        def turn(now, reading=sky.work):
            number = tick(now, reading)
            self.assertIsNotNone(number, f"no turn at {now}")
            call("take_turn", call, sky.path, number)
            self.assertEqual([], list(self.scratch.glob("watch-*")))

        def answer(now, outcome="sent"):
            """The owner sends a !skydive message into the job."""
            self.message(4, skydive={"text": "yes", "outcome": outcome, "state": "replied", "attempted_at": now - 1,
                                     "detail": {"joined": True}})
            command("watch", 4, now, sent=True)

        sky.command, sky.tick, sky.turn, sky.answer = command, tick, turn, answer
        sky.take = lambda number: call("take_turn", call, sky.path, number)
        sky.looks = lambda: json.loads(sky.path.read_text())["looks"]
        sky.refusal = lambda *args: self.assertRaisesRegex(Exception, *args)
        self.message(3, text="!skydive pay it", thread_ts=None, slack_ts="1000.000003", **(fields or {
            "skydive": {"text": "pay it", "outcome": "sent", "state": "replied", "attempted_at": 1000}}))
        command("watch", 3, 1000, sent=not fields)
        tick(1002)
        self.calls.clear()
        return sky

    def asking(self, answer='Skydive says "Approve $12?"', asking=True):
        self.env["FAKE_CLAUDE"] = json.dumps(
            {"is_error": False, "result": json.dumps({"asking": asking, "answer": answer})})

    def told(self):
        """Everything posted to Slack, leaving out edits of the status message."""
        return [call[1]["text"] for call in self.calls if call[0] == "chat.postMessage"] + self.questions()

    def questions(self):
        return [json.loads(complete["blocks"])[0]["text"]["text"] for complete in self.sent("files.completeUploadExternal")]

    def pictures_taken(self):
        return len(self.logged("open"))

    def wakes(self):
        queue = self.home / "state/.wake-queue"
        return queue.read_text() if queue.exists() else ""

    def test_working_skydive_is_looked_at_every_five_minutes_and_nothing_is_posted(self):
        # A job sent with !skydive, and one that was running when the owner asked for a watch.
        for fields in ({}, {"source": "dm"}):
            with self.subTest(fields):
                self.log.unlink(missing_ok=True)
                sky = self.watching(**fields)
                self.asking(asking=False)
                start = json.loads(sky.path.read_text())["start"]
                for now in (start + 100, start + 299):
                    self.assertIsNone(sky.tick(now))
                for count, now in enumerate((start + 300, start + 601, start + 901), 1):
                    sky.turn(now)
                    self.assertIsNone(sky.tick(now + 2))
                    self.assertIsNone(sky.tick(now + 290))
                    self.assertEqual(count, self.pictures_taken())
                self.assertEqual(([], []), (self.told(), self.sent("upload")))
                self.assertEqual("", self.wakes())
                sky.path.unlink()

    def test_look_during_a_job_does_not_get_the_words_that_were_sent(self):
        for clicked in (False, True):
            with self.subTest(clicked=clicked):
                self.log.unlink(missing_ok=True)
                sky = self.with_buttons() if clicked else self.watching()
                self.asking()
                if clicked:
                    sky.click("question")
                    sky.tick(1010)
                sky.turn(1014 if clicked else 1300)
                look, = self.logged("claude")
                self.assertNotIn("pay it", json.dumps(look))
                sky.command("stop", None, 1410)

    def test_question_is_posted_once_with_its_picture(self):
        sky = self.watching()
        self.asking()
        sky.turn(1300)
        self.assertEqual([HOW_TO_ANSWER, 'Skydive is asking you something.\n\nSkydive says "Approve $12?"'], self.told())
        # The picture comes first, then the line with its one button.
        self.assertEqual("chat.postMessage", [call[0] for call in self.calls][-1])
        line, = self.sent("chat.postMessage")
        self.assertEqual("1000.000003", line["thread_ts"])
        button, = line["blocks"][-1]["elements"]
        self.assertEqual("I answered it, keep checking", button["text"]["text"])
        complete, = self.sent("files.completeUploadExternal")
        self.assertEqual("1000.000003", complete["thread_ts"])
        self.assertEqual([SCREEN + b"1"], self.sent("upload"))
        # Nothing that Skydive's windows do is an answer.
        for now, reading in ((1302, sky.typed), (1304, sky.idle), (1306, sky.work), (1400, sky.moved), (1402, sky.another),
                             (1600, sky.blip), (1602, sky.work), (1604, False), (1702, sky.work), (9000, sky.work)):
            self.assertIsNone(sky.tick(now, reading))
        self.assertEqual((1, 2), (self.pictures_taken(), len(self.told())))
        # Its words went to the owner's thread and nowhere else.
        kept = self.wakes() + "".join(path.read_text(errors="replace") for path in (self.home / "state").rglob("*")
                                      if path.is_file())
        self.assertNotIn("Approve", kept)
        self.assertNotIn("Approve", json.dumps([call["claude"] for call in self.logged("claude")]))
        # The message when the job ends still comes.
        sky.tick(9010, sky.idle)
        sky.tick(9020, sky.idle)
        self.assertIn("skydive-stopped dm=3 thread=1000.000003 start=1000 stop=9010", self.wakes())

    def test_answer_from_slack_starts_the_looks_again(self):
        for outcome in ("sent", "unconfirmed"):
            with self.subTest(outcome):
                self.log.unlink(missing_ok=True)
                sky = self.watching()
                self.asking()
                sky.turn(1300)
                sky.answer(1400, outcome)
                self.assertIsNone(sky.tick(1600))
                self.assertIsNone(sky.tick(1699))
                sky.turn(1700)
                # It still counts as the same job, and a second question is posted too.
                self.assertEqual((2, 2), (sky.looks()["taken"], len(self.questions())))
                sky.path.unlink()
                (self.home / "state/slack/inbox/4.json").unlink()

    def test_saying_it_was_answered_allows_four_more_pictures(self):
        sky = self.watching()
        self.asking()
        sky.turn(1300)
        self.message(5, thread_ts="1000.000003", source="button", button=["offer", 0])
        self.message(6, thread_ts="1000.000009")
        with sky.refusal("no longer running"):
            sky.command("more", 6, 1400)
        sky.command("more", 5, 1400)
        with sky.refusal("not waiting"):
            sky.command("more", 5, 1401)
        self.calls.clear()
        self.asking(asking=False)
        self.assertIsNone(sky.tick(1699))
        for now in (1700, 2000, 2300):
            sky.turn(now)
        self.assertEqual([], self.told())
        sky.turn(2600)
        self.assertEqual((["Still working. Keep checking?"], 5), (self.told(), self.pictures_taken()))

    def test_line_after_a_question_comes_only_with_the_question(self):
        for name, errors, lines in (
                ("words only", {"files.getUploadURLExternal": "missing_scope"}, 1),
                ("unconfirmed", {"files.completeUploadExternal": "internal_error"}, 0),
                ("line refused", {"chat.postMessage": "channel_not_found"}, 1)):
            with self.subTest(name):
                self.log.unlink(missing_ok=True)
                sky = self.watching()
                self.asking()
                self.errors = errors
                sky.turn(1300)
                self.errors = {}
                self.assertEqual(lines, self.told().count(HOW_TO_ANSWER))
                # The question stays open and is not posted again.
                for now in (1600, 1900, 9000):
                    self.assertIsNone(sky.tick(now))
                self.assertEqual(1, self.pictures_taken())
                sky.path.unlink()

    def test_picture_from_before_an_answer_is_not_posted(self):
        sky = self.watching()
        self.asking()
        number = sky.tick(1300)
        sky.answer(1311)
        sky.take(number)
        self.assertEqual([], self.told())
        self.assertIsNone(sky.tick(1610))
        sky.turn(1611)
        self.assertEqual(1, len(self.questions()))

    def test_answer_while_slack_has_the_picture(self):
        sky = self.watching()
        self.asking()
        number = sky.tick(1300)
        self.during = lambda method: method == "files.completeUploadExternal" and sky.answer(1310)
        sky.take(number)
        self.during = None
        # There is nothing left to answer, so no line follows.
        self.assertEqual(self.questions(), self.told())
        self.assertIsNone(sky.tick(1609))
        sky.turn(1610)
        self.assertEqual(2, len(self.questions()))

    def four_looks(self):
        sky = self.watching()
        self.asking(asking=False)
        for now in (1300, 1600, 1900):
            sky.turn(now)
        self.assertEqual([], self.told())
        sky.turn(2200)
        return sky

    def test_owner_is_asked_after_four_pictures_and_silence_stops_them(self):
        sky = self.four_looks()
        ask, = self.sent("chat.postMessage")
        self.assertEqual(("Still working. Keep checking?", "1000.000003"), (ask["text"], ask["thread_ts"]))
        button, = ask["blocks"][-1]["elements"]
        self.assertEqual("Yes, keep checking", button["text"]["text"])
        for now in (2500, 2800, 9000):
            self.assertIsNone(sky.tick(now))
        self.assertEqual((4, 1), (self.pictures_taken(), len(self.told())))
        sky.tick(9010, sky.idle)
        sky.tick(9020, sky.idle)
        self.assertIn("skydive-stopped dm=3", self.wakes())
        self.message(5, thread_ts="1000.000003")
        with sky.refusal("no longer running"):
            sky.command("more", 5, 9030)

    def test_yes_allows_four_more_and_then_asks_again(self):
        sky = self.four_looks()
        self.message(5, thread_ts="1000.000003", source="button", button=["offer", 0])
        self.message(6, thread_ts="1000.000009")
        self.message(7, thread_ts="1000.000003", state="saved")
        self.message(8, thread_ts="1000.000003", user="UOTHER")
        for n, why in ((6, "no longer running"), (7, "collect"), (8, "pairing")):
            with sky.refusal(why):
                sky.command("more", n, 2300)
        sky.command("more", 5, 2300)
        # One yes counts once.
        with sky.refusal("not waiting"):
            sky.command("more", 5, 2301)
        self.assertIsNone(sky.tick(2499))
        for now in (2500, 2800, 3100):
            sky.turn(now)
        self.assertEqual(1, len(self.told()))
        sky.turn(3400)
        self.assertEqual(["Still working. Keep checking?"] * 2, self.told())
        self.assertEqual(8, self.pictures_taken())
        # A later job in the same thread has not asked, so an old button does nothing for it.
        self.message(9, thread_ts="1000.000003", skydive={"text": "next", "outcome": "sent", "state": "replied",
                                                         "attempted_at": 3500})
        sky.command("watch", 9, 3500, sent=True)
        sky.tick(3502)
        with sky.refusal("not waiting"):
            sky.command("more", 5, 3503)
        self.assertEqual((0, 3800), (sky.looks()["taken"], sky.looks()["next"]))

    def test_question_in_the_fourth_picture_comes_before_asking_to_go_on(self):
        sky = self.watching()
        self.asking(asking=False)
        for now in (1300, 1600, 1900):
            sky.turn(now)
        self.asking()
        sky.turn(2200)
        self.assertEqual([HOW_TO_ANSWER, *self.questions()], self.told())
        sky.answer(2300)
        sky.turn(2600)
        self.assertEqual([HOW_TO_ANSWER, "Still working. Keep checking?", *self.questions()], self.told())
        self.assertEqual(4, self.pictures_taken())

    def test_a_restart_neither_repeats_nor_forgets_a_look(self):
        sky = self.watching()
        self.asking()
        # Cut off before, and then after, the watch agreed to post the question.
        sky.tick(1300)
        self.assertIsNone(sky.tick(1302))
        self.assertEqual(1, sky.looks()["taken"])
        number = sky.tick(1600)
        saved = json.loads(sky.path.read_text())
        saved["looks"]["question"] = True
        sky.path.write_text(json.dumps(saved))
        self.assertIsNone(sky.tick(1899))
        self.assertEqual([], self.told())
        sky.turn(1900)
        self.assertEqual((3, 1), (sky.looks()["taken"], len(self.questions())))
        # The same after an answer, when Skydive is no longer asking.
        sky.answer(1902)
        sky.tick(2202)
        saved = json.loads(sky.path.read_text())
        saved["looks"].update(question=True, allowed=8)
        sky.path.write_text(json.dumps(saved))
        self.asking(asking=False)
        sky.turn(2502)
        sky.turn(2802)
        self.assertEqual((6, 1), (sky.looks()["taken"], len(self.questions())))
        # One that comes back after its turn was given up changes nothing.
        sky.take(number)
        self.assertEqual((6, 1), (sky.looks()["taken"], len(self.questions())))

    def test_job_that_ends_during_a_look_gets_only_its_usual_message(self):
        sky = self.watching()
        self.asking()
        self.env["FAKE_CLAUDE_SLEEP"] = "3"
        number = sky.tick(1300)
        # The command that the watch itself starts.
        look = subprocess.Popen([sys.executable, "-B", str(BIN / "fm-skydive.py"), "look", str(number)], env=dict(self.env))
        self.addCleanup(look.wait)
        self.wait_for(lambda: self.logged("claude"))
        self.assertTrue(list(self.scratch.glob("watch-*/display-1.png")))
        sky.tick(1302, sky.idle)
        sky.tick(1312, sky.idle)
        self.assertIn("skydive-stopped dm=3", self.wakes())
        # The look still running does not hold up the picture of the stop.
        self.env["FAKE_CLAUDE_SLEEP"] = "0"
        self.reply("Skydive finished.")
        self.screen("look", "3", "--about", "skydive")
        self.assertIsNone(look.poll())
        self.assertEqual(0, look.wait(10))
        self.assertEqual(["Skydive finished."], self.told())
        self.assertEqual([], list(self.scratch.glob("watch-*")))

    def test_question_seen_just_before_skydive_went_quiet_is_not_posted(self):
        sky = self.watching()
        self.asking()
        number = sky.tick(1300)
        # Quiet, but not yet for long enough to be reported as a stop.
        sky.tick(1302, sky.idle)
        sky.take(number)
        self.assertEqual(([], ""), (self.told(), self.wakes()))

    def says(self, answer):
        self.env["FAKE_CLAUDE"] = json.dumps({"is_error": False, "result": answer})

    def with_buttons(self, n=3, **fields):
        """A watched job whose message named the window. Its directory stands for the window on screen."""
        folder = typing.window(self.home / "state/slack", n)
        folder.mkdir(mode=0o700, parents=True)
        sky = self.watching(**fields)
        sky.folder = folder
        self.assertEqual(["show"], [path.name for path in folder.iterdir()])

        def click(name):
            (folder / "click").write_text(name)

        sky.click = click
        sky.saved = lambda: json.loads(sky.path.read_text())
        return sky

    def test_done_takes_the_path_of_a_stop_once_with_what_was_clicked(self):
        # Quiet soon after the click, and a panel that still looks busy for a while.
        for quiet, stop, end in ((True, 1012, 1016), (False, 1010, 1030)):
            with self.subTest(quiet):
                sky = self.with_buttons()
                sky.click("done")
                self.assertIsNone(sky.tick(1010))
                self.assertEqual("", self.wakes())
                for now in range(1012, end, 2):
                    sky.tick(now, sky.idle if quiet else sky.work)
                    self.assertEqual("", self.wakes())
                sky.tick(end, sky.idle if quiet else sky.work)
                wake, = self.wakes().splitlines()
                self.assertTrue(wake.endswith(f"skydive-stopped dm=3 thread=1000.000003 start=1000 stop={stop}"
                                              f" detected={end} clicked=done"), wake)
                self.assertEqual((False, False), (sky.going, sky.folder.exists()))
                self.assertFalse(sky.path.exists())
                (self.home / "state/.wake-queue").unlink()

    def test_a_click_is_not_an_answer_and_does_nothing_in_skydive(self):
        for name in ("question", "done"):
            with self.subTest(name):
                self.log.unlink(missing_ok=True)
                sky = self.with_buttons()
                sky.click(name)
                if name == "question":
                    sky.tick(1010)
                    sky.turn(1014)
                    # Still open, until the owner answers.
                    self.assertIn("question", sky.looks())
                    self.assertIsNone(sky.tick(1400))
                    self.assertIn("question", sky.looks())
                    sky.command("stop", None, 1410)
                else:
                    for now in range(1010, 1032, 2):
                        sky.tick(now)
                    self.assertFalse(sky.going)
                self.assertEqual([], [row["open"] for row in self.logged("open") if not row["open"].startswith("displays")])

    def test_done_on_a_watch_that_goes_on_is_not_followed_by_a_second_ping(self):
        sky = self.with_buttons()
        # The owner asks in the same thread to keep watching after this job.
        self.message(5, thread_ts="1000.000003")
        sky.command("watch", 5, 1004)
        self.assertTrue(sky.folder.exists())
        sky.click("done")
        for now in range(1010, 1034, 2):
            sky.tick(now)
        self.assertEqual(1, len(self.wakes().splitlines()))
        self.assertFalse(sky.folder.exists())
        for now in range(1034, 1060, 2):
            sky.tick(now, sky.work if now < 1040 else sky.idle)
        self.assertEqual(1, len(self.wakes().splitlines()))
        # A later job is a job again.
        for now, reading in ((1100, sky.work), (1102, sky.idle), (1112, sky.idle)):
            sky.tick(now, reading)
        self.assertEqual(2, len(self.wakes().splitlines()))
        self.assertNotIn("clicked", self.wakes().splitlines()[1])

    def test_stop_noticed_first_leaves_nothing_to_click(self):
        sky = self.with_buttons()
        sky.tick(1010, sky.idle)
        sky.tick(1020, sky.idle)
        self.assertFalse(sky.folder.exists())
        self.assertEqual(1, len(self.wakes().splitlines()))

    def test_late_click_for_an_older_job_does_nothing(self):
        sky = self.with_buttons()
        newer = typing.window(self.home / "state/slack", 4)
        newer.mkdir(mode=0o700)
        self.message(4, skydive={"text": "next", "outcome": "sent", "state": "replied", "attempted_at": 1010})
        sky.command("watch", 4, 1011, sent=True)
        self.assertEqual((False, True), (sky.folder.exists(), (newer / "show").exists()))
        self.assertEqual(1, len(self.wakes().splitlines()))
        # The old window wrote its click just as its directory went.
        sky.folder.mkdir()
        (sky.folder / "show").touch()
        sky.click("done")
        for now in range(1012, 1040, 2):
            sky.tick(now)
        self.assertEqual(1, len(self.wakes().splitlines()))
        self.assertEqual((False, str(newer)), (sky.folder.exists(), sky.saved()["buttons"]))

    def test_question_is_posted_at_once_and_only_once(self):
        self.says('It asks "Approve $12?"')
        sky = self.with_buttons()
        sky.click("question")
        self.assertIsNone(sky.tick(1010))
        self.assertIsNone(sky.tick(1012))
        sky.turn(1014)
        self.assertEqual([HOW_TO_ANSWER, 'Skydive clicked Question.\n\nIt asks "Approve $12?"'], self.told())
        self.assertEqual(1, self.pictures_taken())
        # More clicks, the five-minute looks and going quiet because of it add nothing.
        sky.click("question")
        for now in (1016, 1020):
            self.assertIsNone(sky.tick(now))
        for now in (1022, 1032, 1040, 1400, 9000):
            self.assertIsNone(sky.tick(now, sky.idle))
        self.assertEqual((1, 2, "", True), (self.pictures_taken(), len(self.told()), self.wakes(), sky.folder.exists()))

    def test_question_can_be_clicked_again_once_it_is_answered(self):
        sky = self.with_buttons()
        sky.click("question")
        sky.tick(1010)
        sky.turn(1014)
        # It does not use up one of the four pictures, and the next one comes five minutes after the answer.
        self.assertEqual(0, sky.looks()["taken"])
        sky.answer(1100)
        self.assertTrue(sky.folder.exists())
        self.assertIsNone(sky.tick(1399))
        sky.click("question")
        sky.tick(1399)
        sky.turn(1404)
        self.assertEqual(2, len(self.questions()))
        # Answered at the Mac after going quiet: it goes on by itself, and its end is an ordinary stop.
        for now, reading in ((1406, sky.idle), (1416, sky.idle), (1500, sky.work)):
            sky.tick(now, reading)
        self.assertEqual(("", False), (self.wakes(), "question" in sky.looks()))
        sky.click("done")
        for now in (1600, 1602, 1606):
            sky.tick(now, sky.idle)
        self.assertEqual(1, len(self.wakes().splitlines()))
        self.assertIn("clicked=done", self.wakes())

    def test_stop_long_after_a_question_still_pings(self):
        sky = self.with_buttons()
        sky.click("question")
        sky.tick(1010)
        sky.turn(1014)
        sky.tick(1100, sky.idle)
        sky.tick(1110, sky.idle)
        self.assertEqual(1, len(self.wakes().splitlines()))
        self.assertFalse(sky.folder.exists())

    def test_answer_that_starts_skydive_again_gets_no_second_ping_for_the_question(self):
        sky = self.with_buttons()
        sky.click("question")
        sky.tick(1010, sky.idle)
        sky.turn(1014, sky.idle)
        sky.tick(1020, sky.idle)
        self.assertTrue(sky.saved()["waiting"])
        # Skydive had stopped, so the answer is a new job with a window of its own.
        newer = typing.window(self.home / "state/slack", 4)
        newer.mkdir(mode=0o700)
        self.message(4, skydive={"text": "yes", "outcome": "sent", "state": "replied", "attempted_at": 1100},
                     thread_ts="1000.000003")
        sky.command("watch", 4, 1101, sent=True)
        self.assertEqual("", self.wakes())
        self.assertEqual((str(newer), 1100, False), (sky.saved()["buttons"], sky.saved()["start"], "looks" in sky.saved()))
        self.assertFalse(sky.folder.exists())

    def test_question_nobody_answers_ends_with_the_watch(self):
        sky = self.with_buttons()
        sky.click("question")
        sky.tick(1010, sky.idle)
        sky.turn(1014, sky.idle)
        sky.tick(1020, sky.idle)
        sky.tick(1000 + 4 * 3600, sky.idle)
        self.assertEqual((False, False, ""), (sky.path.exists(), sky.folder.exists(), self.wakes()))

    def test_question_without_a_picture_is_still_told_once(self):
        for status in ("locked", "capture_failed"):
            with self.subTest(status):
                sky = self.with_buttons()
                self.helper(status=status)
                sky.click("question")
                sky.tick(1010)
                sky.turn(1014)
                self.assertEqual(["Skydive clicked Question, but I couldn't show you the screen. " + HOW_TO_ANSWER], self.told())
                for now in (1016, 1400, 1800):
                    self.assertIsNone(sky.tick(now))
                sky.command("stop", None, 1900)
                self.assertFalse(sky.folder.exists())

    def test_question_during_a_look_is_one_post(self):
        # The look that is running may see the question, or may have been too early for it.
        for seen in (True, False):
            with self.subTest(seen):
                self.log.unlink(missing_ok=True)
                sky = self.with_buttons()
                number = sky.tick(1300)
                sky.click("question")
                for now in (1302, 1310):
                    self.assertIsNone(sky.tick(now))
                self.asking(asking=seen)
                sky.take(number)
                if seen:
                    self.assertIsNone(sky.tick(1312))
                else:
                    self.says("It asks something.")
                    sky.turn(1312)
                self.assertEqual(1, len(self.questions()))
                sky.command("stop", None, 1400)
                self.calls.clear()

    def test_question_during_the_last_allowed_look_is_the_only_post(self):
        sky = self.with_buttons()
        self.asking(asking=False)
        for now in (1300, 1600, 1900):
            sky.turn(now)
        number = sky.tick(2200)
        sky.click("question")
        self.assertIsNone(sky.tick(2202))
        sky.take(number)
        self.assertEqual([], self.told())
        self.says("It asks something.")
        sky.turn(2206)
        self.assertEqual([HOW_TO_ANSWER, "Skydive clicked Question.\n\nIt asks something."], self.told())
        # Once it is answered, the looks go on as they do after any question.
        sky.answer(2300)
        self.asking(asking=False)
        sky.turn(2600)
        self.assertEqual(1, len(self.questions()))

    def moved(self, *clicks, reading=None):
        """A job with a window, and a watch asked for in another thread at 1012."""
        sky = self.with_buttons()
        for name in clicks:
            sky.click(name)
            sky.tick(1010)
        self.message(5, thread_ts="1000.000009")
        working, sky.work = sky.work, reading or sky.work
        sky.command("watch", 5, 1012)
        sky.work = working
        # The new thread's status message.
        sky.tick(1012, reading or sky.work)
        self.calls.clear()
        return sky

    def test_window_and_its_clicks_follow_a_running_job_to_another_thread(self):
        for when in ("before", "after"):
            with self.subTest(when):
                sky = self.moved(*(["question"] if when == "before" else []))
                self.assertTrue(sky.folder.exists())
                if when == "after":
                    sky.click("question")
                    sky.tick(1012)
                self.says("It asks something.")
                sky.turn(1016)
                self.assertEqual([HOW_TO_ANSWER, "Skydive clicked Question.\n\nIt asks something."], self.told())
                self.assertEqual(["1000.000009"] * 2, [self.sent(name)[0]["thread_ts"] for name in
                                                      ("chat.postMessage", "files.completeUploadExternal")])
                sky.command("stop", None, 1100)
                self.assertFalse(sky.folder.exists())
                self.calls.clear()
        sky = self.moved("done")
        self.assertTrue(sky.folder.exists())
        for now in (1014, 1016, 1018):
            sky.tick(now, sky.idle)
        wake, = self.wakes().splitlines()
        self.assertTrue(wake.endswith("skydive-stopped dm=5 thread=1000.000009 start=1000 stop=1014"
                                      " detected=1018 clicked=done"), wake)
        self.assertFalse(sky.folder.exists())

    def test_question_already_posted_is_not_posted_again_in_another_thread(self):
        sky = self.with_buttons()
        sky.click("question")
        sky.tick(1010)
        sky.turn(1014)
        self.message(5, thread_ts="1000.000009")
        sky.command("watch", 5, 1020)
        self.assertTrue(sky.folder.exists())
        for now in (1022, 1030):
            self.assertIsNone(sky.tick(now))
        self.assertEqual(1, len(self.questions()))

    def test_window_goes_when_the_job_is_not_kept_by_a_watch_in_another_thread(self):
        idle = [[[0, 0, 1920, 1080]], [[104, 1526, 2, 509, 116]]]
        sky = self.moved(reading=idle)
        self.assertEqual((False, False), (sky.folder.exists(), "buttons" in sky.saved()))
        wake, = self.wakes().splitlines()
        self.assertIn("skydive-stopped dm=3 thread=1000.000003", wake)

    def test_window_goes_with_its_watch_and_a_prepared_one_is_left_for_its_message(self):
        sky = self.with_buttons()
        prepared = typing.window(self.home / "state/slack", 9)
        prepared.mkdir()
        sky.tick(1010)
        self.assertEqual((True, True), (sky.folder.exists(), prepared.exists()))
        (self.home / "config/slack-bridge.enabled").unlink()
        sky.command("stop", None, 1020)
        self.assertEqual((False, True), (sky.folder.exists(), prepared.exists()))
        # One that no watch ever took is cleared later.
        os.utime(prepared, (1, 1))
        sky.command("stop", None, 9000)
        self.assertFalse(prepared.exists())

    def test_clicked_done_is_said_with_the_picture(self):
        self.message(3, skydive={"text": "pay it", "outcome": "sent", "state": "replied"})
        self.reply("It is paid.")
        self.screen("look", "3", "--about", "skydive", "--clicked", "done")
        self.assertEqual(["Skydive clicked Done.\n\nIt is paid."], self.questions())
        for args in (("--clicked", "done"), ("--about", "skydive", "--clicked", "question"),
                     ("--about", "skydive", "--asking", "5", "--clicked", "done")):
            self.screen("look", "3", *args, code=2)

    def stops_early(self, sky=None):
        """A job that the watch saw working and then stopped, with nothing clicked."""
        (self.home / "config/skydive-typing").touch()
        sky = sky or self.with_buttons()
        sky.tick(1010, sky.idle)
        sky.tick(1020, sky.idle)
        self.assertRegex(self.wakes(), r"skydive-stopped dm=3 .* stop=1010 detected=1020\n$")
        self.calls.clear()
        return sky

    def continue_buttons(self):
        return [(payload["text"], payload["thread_ts"], payload["blocks"]) for payload in self.sent("chat.postMessage")
                if "blocks" in payload]

    def prompts(self):
        path = self.home / "state/slack/skydive-prompts.log"
        return path.read_text().splitlines() if path.exists() else []

    def test_stop_without_a_click_is_said_first_with_a_continue_button(self):
        self.stops_early()
        self.reply("The tag is not added yet.", paused=False, prompt="")
        self.screen("look", "3", "--about", "skydive")
        (text, thread, blocks), = self.continue_buttons()
        self.assertEqual((OPENING, "1000.000003"), (text, thread))
        self.assertEqual({"type": "plain_text", "text": OPENING, "emoji": False}, blocks[0]["text"])
        button, = blocks[1]["elements"]
        stop = json.loads((self.home / "state/slack/skydive-stop.json").read_text())
        self.assertEqual(("Continue", "fm_skydive_continue", stop["token"]),
                         (button["text"]["text"], button["action_id"], button["value"]))
        # The line comes before the picture, whose own words are those of the picture model alone.
        methods = [call[0] for call in self.calls]
        self.assertLess(methods.index("chat.postMessage"), methods.index("files.completeUploadExternal"))
        self.assertEqual(["The tag is not added yet."], self.questions())
        prompt = self.logged("claude")[-1]["prompt"]
        self.assertIn('"pay it"', prompt)
        self.assertIn("Never say that it may still be working", prompt)
        when = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(1010))
        self.assertEqual([f"{when} 3 no"], self.prompts())
        # A second look at the same job is an ordinary one.
        self.screen("look", "3", "--about", "skydive")
        self.assertEqual((1, 1), (len(self.continue_buttons()), len(self.prompts())))
        self.assertNotIn("Never say", self.logged("claude")[-1]["prompt"])

    def test_opening_line_is_left_out_unless_the_watch_saw_such_a_stop(self):
        def no_window():
            return self.watching()

        def never_seen_working():
            sky = self.with_buttons()
            sky.path.write_text(json.dumps({key: value for key, value in sky.saved().items() if key != "seen"}))
            return sky

        def question_open():
            sky = self.with_buttons()
            self.says("It asks something.")
            sky.click("question")
            sky.tick(900)
            sky.turn(904)
            self.env.pop("FAKE_CLAUDE")
            return sky

        def question_clicked_but_not_posted_yet():
            sky = self.with_buttons()
            sky.click("question")
            sky.tick(900)
            self.assertIsNotNone(sky.tick(904))
            return sky

        for before in (no_window, never_seen_working, question_open, question_clicked_but_not_posted_yet):
            with self.subTest(before.__name__):
                self.stops_early(before())
                self.screen("look", "3", "--about", "skydive")
                self.assertEqual(([], ["A browser is open."], []),
                                 (self.continue_buttons(), self.questions(), self.prompts()))
                shutil.rmtree(typing.window(self.home / "state/slack", 3), ignore_errors=True)
                (self.home / "state/.wake-queue").unlink()
        # A clicked Done, and a watch that ends or moves on without a clear stop.
        for end in ("done", "unclear", "quit"):
            with self.subTest(end):
                sky = self.with_buttons()
                if end == "done":
                    sky.click("done")
                    for now in (1010, 1012, 1016):
                        sky.tick(now, sky.idle)
                elif end == "quit":
                    sky.tick(1010, None)
                else:
                    self.message(4, skydive={"text": "next", "outcome": "unconfirmed", "state": "replied",
                                             "attempted_at": 1010})
                    sky.command("watch", 4, 1011, sent=True)
                self.assertIn({"done": "clicked=done"}.get(end, f"skydive-{end}"), self.wakes())
                self.assertFalse((self.home / "state/slack/skydive-stop.json").exists())
                sky.command("stop", None, 1040)
                (self.home / "state/.wake-queue").unlink()

    def test_question_only_seen_in_a_picture_does_not_hide_a_stop(self):
        (self.home / "config/skydive-typing").touch()
        for number, thread in ((3, "1000.000003"), (5, "1000.000009")):
            with self.subTest(number):
                sky = self.with_buttons()
                self.asking("It wants an approval.")
                sky.turn(1300)
                self.assertTrue(sky.looks()["question"])
                if number == 5:
                    self.message(5, thread_ts=thread)
                    sky.command("watch", 5, 1312)
                    sky.tick(1314)
                for now in (1320, 1330):
                    sky.tick(now, sky.idle)
                self.assertIn(f"skydive-stopped dm={number}", self.wakes())
                self.calls.clear()
                self.reply("It stopped.", paused=False, prompt="Approval timed out")
                self.screen("look", str(number), "--about", "skydive")
                self.assertEqual([(OPENING, thread)], [row[:2] for row in self.continue_buttons()])
                self.assertIn("“Approval timed out”", self.questions()[0])
                self.assertTrue(self.prompts()[-1].endswith(f" {number} yes"), self.prompts())
                sky.command("stop", None, 1340)
                (self.home / "state/.wake-queue").unlink()

    def test_opening_line_follows_the_job_to_another_thread_unless_a_question_is_open(self):
        (self.home / "config/skydive-typing").touch()
        for posted in (False, True):
            with self.subTest(posted=posted):
                sky = self.with_buttons()
                if posted:
                    sky.click("question")
                    sky.tick(900)
                    sky.turn(904)
                self.message(5, thread_ts="1000.000009")
                sky.command("watch", 5, 1012)
                sky.tick(1014)
                for now in (1020, 1030):
                    sky.tick(now, sky.idle)
                self.assertIn("skydive-stopped dm=5", self.wakes())
                self.calls.clear()
                self.screen("look", "5", "--about", "skydive")
                self.assertEqual([] if posted else ["1000.000009"], [row[1] for row in self.continue_buttons()])
                self.assertEqual(1, len(self.questions()))
                sky.command("stop", None, 1040)
                (self.home / "state/.wake-queue").unlink()
                (self.home / "state/slack/inbox/5.json").unlink()

    def test_stop_is_said_when_the_watch_moves_before_it_was_reported(self):
        (self.home / "config/skydive-typing").touch()
        for why in ("moved", "done just clicked", "newer message"):
            with self.subTest(why):
                sky = self.with_buttons()
                sky.tick(1010, sky.idle)
                self.assertEqual("", self.wakes())
                sky.work = sky.idle
                if why == "done just clicked":
                    sky.click("done")
                sent = why == "newer message"
                self.message(5, thread_ts="1000.000009", **({"skydive": {
                    "text": "next", "outcome": "sent", "state": "replied", "attempted_at": 1013}} if sent else {}))
                sky.command("watch", 5, 1014, sent=sent)
                self.assertRegex(self.wakes(), r"skydive-stopped dm=3 .* stop=1010 detected=1014")
                self.assertEqual(why == "done just clicked", "clicked=done" in self.wakes())
                self.calls.clear()
                self.screen("look", "3", "--about", "skydive", code=3 if sent else 0)
                self.assertEqual([(OPENING, "1000.000003")] if why == "moved" else [],
                                 [row[:2] for row in self.continue_buttons()])
                sky.command("stop", None, 1040)
                (self.home / "state/.wake-queue").unlink()
                (self.home / "state/slack/inbox/5.json").unlink()

    def test_opening_line_is_left_out_once_a_newer_message_was_sent(self):
        for fields, heard in (({"detail": {"joined": True}, "attempted_at": 1005}, True),
                              ({"detail": {"joined": True}, "attempted_at": 1015}, False),
                              ({"text": None, "continue": True, "attempted_at": 1015}, False),
                              ({"outcome": "not-sent", "attempted_at": 1015}, True)):
            with self.subTest(fields):
                self.stops_early()
                request = {"text": "go on", "outcome": "sent", "state": "replied", **fields}
                self.message(4, skydive={key: value for key, value in request.items() if value is not None})
                self.screen("look", "3", "--about", "skydive")
                self.assertEqual(heard, bool(self.continue_buttons()))
                self.assertEqual(1, len(self.questions()))
                (self.home / "state/slack/inbox/4.json").unlink()
                (self.home / "state/.wake-queue").unlink()

    def test_stop_without_a_click_is_said_even_without_a_picture(self):
        self.stops_early()
        self.helper(status="locked")
        result = self.screen("look", "3", "--about", "skydive", code=3)
        (text, _, blocks), = self.continue_buttons()
        self.assertTrue(text.startswith(OPENING + "\n\n") and "the screen is locked" in text, text)
        self.assertEqual("fm_skydive_continue", blocks[1]["elements"][0]["action_id"])
        self.assertEqual(([], [], 1), (self.questions(), self.prompts(), len(self.told())))
        self.assertIn("why there is no picture", result.stdout)
        # Told once. After that the command says why, as for any other message.
        self.screen("look", "3", "--about", "skydive", code=1)
        self.assertEqual(1, len(self.told()))

    def test_usage_pause_is_said_after_the_opening_line_without_a_button(self):
        self.stops_early()
        self.reply("It says Paused.", paused=True, prompt="")
        self.screen("look", "3", "--about", "skydive")
        text, = self.told()
        self.assertTrue(text.startswith(OPENING + "\n\nIt says Paused."), text)
        self.assertIn("looks paused for usage", text)
        self.assertIn("!skydive-continue", text)
        self.assertIn("!skydive continue", text)
        self.assertEqual([], self.continue_buttons())

    def test_opening_line_goes_with_the_picture_when_there_can_be_no_button(self):
        for why in ("off", "refused"):
            for picture in (True, False):
                with self.subTest(why, picture=picture):
                    self.stops_early()
                    self.helper(**({} if picture else {"status": "locked"}))
                    if why == "off":
                        (self.home / "config/skydive-typing").unlink()
                    else:
                        # Only the message with the button.
                        self.errors["chat.postMessage"] = "invalid_blocks"
                        self.during = lambda method: method == "chat.postMessage" and len(
                            self.sent(method)) == 2 and self.errors.clear()
                    self.screen("look", "3", "--about", "skydive", code=0 if picture else 3)
                    text = self.told()[-1]
                    self.assertTrue(text.startswith(OPENING), text)
                    self.assertEqual(why == "refused", bool(self.continue_buttons()))
                    self.errors.clear()
                    self.during = None
                    (self.home / "state/.wake-queue").unlink()

    def test_approval_prompt_is_quoted_and_only_counted_on_disk(self):
        path = self.home / "state/slack/skydive-prompts.log"
        path.write_text("".join(f"old {n} no\n" for n in range(200)))
        for answer, kept, said in (({"prompt": "Allow zebra? Timed out"}, "yes", True), ({"prompt": ""}, "no", False),
                                   ({"prompt": None}, None, False), ({}, None, False)):
            with self.subTest(answer):
                self.stops_early()
                before = self.prompts()
                self.reply("It stopped.", paused=False, **answer)
                self.screen("look", "3", "--about", "skydive")
                text, = self.questions()
                self.assertEqual((said, said), ("“Allow zebra? Timed out”" in text, "approval prompt" in text))
                if kept:
                    self.assertTrue(self.prompts()[-1].endswith(f" 3 {kept}"), self.prompts()[-1])
                    self.assertEqual(before[1:], self.prompts()[:-1])
                else:
                    self.assertEqual(before, self.prompts())
                (self.home / "state/.wake-queue").unlink()
        self.assertEqual(200, len(self.prompts()))
        self.assertNotIn("zebra", path.read_text())
        self.assertEqual(0o600, path.stat().st_mode & 0o777)

    def test_next_job_of_a_requested_watch_gets_its_own_looks(self):
        sky = self.watching(source="dm")
        self.asking(asking=False)
        for now in (1300, 1600, 1900, 2200):
            sky.turn(now)
        sky.tick(2300, sky.idle)
        sky.tick(2310, sky.idle)
        self.assertIsNone(sky.tick(2400))
        self.assertIsNone(sky.tick(2699))
        sky.turn(2700)
        self.assertEqual(1, sky.looks()["taken"])

    def test_look_that_cannot_happen_is_not_counted(self):
        sky = self.watching()
        self.asking()
        away = self.app.with_name("away")
        for count, status in enumerate(("locked", "asleep", "permission", "missing")):
            with self.subTest(status):
                if status == "missing":
                    self.app.rename(away)
                self.helper(status=status)
                sky.turn(1300 + 300 * count)
                self.assertEqual((0, []), (sky.looks()["taken"], self.told()))
                self.assertIsNone(sky.tick(1302 + 300 * count))
        away.rename(self.app)
        self.helper()
        sky.turn(2500)
        self.assertEqual((1, 1), (sky.looks()["taken"], len(self.questions())))

    def test_pictures_that_were_or_may_have_been_taken_count_when_the_look_fails(self):
        refused = {"files.getUploadURLExternal": "channel_not_found", "chat.postMessage": "channel_not_found"}
        for name, fake, env, errors in (
                ("describe failed", {}, {"FAKE_CLAUDE_EXIT": "1"}, {}),
                ("post failed", {}, {}, refused),
                ("no answer from the app", {"silent": True}, {}, {}),
                ("capture failed", {"status": "capture_failed"}, {}, {})):
            with self.subTest(name):
                sky = self.watching()
                self.asking()
                self.helper(**fake)
                self.errors = errors
                original, self.env = self.env, {**self.env, **env}
                for count, now in enumerate((1300, 1600, 1900), 1):
                    sky.turn(now)
                    self.assertEqual(count, sky.looks()["taken"])
                self.errors = {}
                self.calls.clear()
                sky.turn(2200)
                self.env = original
                self.helper()
                if name == "post failed":
                    self.assertEqual(4, sky.looks()["taken"])
                    self.assertIn("Approve", self.questions()[0])
                else:
                    self.assertEqual(["Still working. Keep checking?"], self.told())
                    self.assertIsNone(sky.tick(2500))
                sky.path.unlink()

    def test_late_look_gets_its_full_time(self):
        sky = self.watching()
        self.asking()
        for now in (1300, 1588):
            self.assertIsNone(sky.tick(now, False))
        number = sky.tick(1590)
        for now in (1600, 1889):
            self.assertIsNone(sky.tick(now))
        sky.take(number)
        self.assertEqual((1, 1), (sky.looks()["taken"], len(self.questions())))
        self.assertIsNone(sky.tick(1900))
        self.assertEqual(1, self.pictures_taken())

    def test_asking_to_go_on_is_tried_again_if_the_owner_wrote_while_slack_refused_it(self):
        sky = self.watching()
        self.asking(asking=False)
        for now in (1300, 1600, 1900):
            sky.turn(now)
        number = sky.tick(2200)
        self.errors = {"chat.postMessage": "channel_not_found"}
        self.during = lambda method: method == "chat.postMessage" and sky.answer(2210)
        sky.take(number)
        self.errors, self.during = {}, None
        self.calls.clear()
        sky.turn(2500)
        self.assertEqual(["Still working. Keep checking?"], self.told())
        self.assertEqual(4, self.pictures_taken())

    def test_no_look_unless_skydive_is_working_with_the_bridge_on(self):
        sky = self.watching()
        self.asking()
        for now, reading in ((1300, sky.blip), (1302, sky.idle)):
            self.assertIsNone(sky.tick(now, reading))
        number = sky.tick(1306)
        (self.home / "config/slack-bridge.enabled").unlink()
        sky.take(number)
        self.assertEqual(([], 0), (self.told(), self.pictures_taken()))
        self.assertFalse(sky.path.exists())

    def test_only_a_clear_question_is_posted(self):
        sky = self.watching()
        for result in ('{"asking": "true", "answer": "x"}', '{"asking": null, "answer": "x"}', '{"answer": "x"}',
                       "Yes, it is asking.", "[true]", "true"):
            with self.subTest(result):
                self.env["FAKE_CLAUDE"] = json.dumps({"is_error": False, "result": result})
                number = sky.tick(1300)
                self.screen("look", "3", "--about", "skydive", "--asking", str(number), code=5)
                saved = json.loads(sky.path.read_text())
                del saved["looks"]
                sky.path.write_text(json.dumps(saved))
        self.assertEqual([], self.told())
        # The request's words play no part, and no one else can use this entry to post.
        self.assertNotIn("pay it", self.logged("claude")[-1]["prompt"])
        self.asking()
        result = self.screen("look", "3", "--about", "skydive", "--asking", "77", code=5)
        self.assertEqual(("", ""), (result.stdout, result.stderr))
        self.assertEqual([], self.told())

    def test_two_displays_and_skydive_windows(self):
        self.helper(displays=2, skydive=[2])
        self.screen("look", "1", "--about", "skydive")
        self.assertEqual("displays-and-skydive", self.logged("open")[0]["open"])
        prompt = self.logged("claude")[0]["prompt"]
        for name in ("display-1.png", "display-2.png", "skydive-2.png"):
            self.assertIn(name, prompt)
        self.assertNotIn("skydive-1.png", prompt)
        # The whole screens are posted, in one message.
        self.assertEqual([SCREEN + b"1", SCREEN + b"2"], self.sent("upload"))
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
        self.assertEqual([SCREEN + b"1"], self.sent("upload"))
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
        for name, kill, prefix, extra in (
                ("process", lambda child: child.terminate(), "look", ()),
                ("group", lambda child: os.killpg(child.pid, signal.SIGKILL), "look", ()),
                ("watch", lambda child: os.killpg(child.pid, signal.SIGKILL), "watch",
                 ("--about", "skydive", "--asking", "7"))):
            with self.subTest(name):
                self.log.unlink(missing_ok=True)
                process = subprocess.Popen(["bash", str(BIN / "fm-screen.sh"), "look", "1", *extra], env=self.env,
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                           start_new_session=True)
                self.wait_for(lambda: self.logged("claude"))
                self.assertTrue(list(self.scratch.glob(f"{prefix}-*/display-1.png")))
                kill(process)
                process.wait(10)
                self.wait_for(lambda: not list(self.scratch.glob(f"{prefix}-*")))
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
        for name in ("look-old", "watch-old"):
            stale = self.scratch / name
            stale.mkdir(parents=True)
            (stale / "display-1.png").write_bytes(PNG)
        self.screen("check")
        self.assertEqual([], list(self.scratch.glob("watch-*")))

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
                     "fm-screen-typing.swift", "fm-screen-buttons.swift", "fm-screen-helper.plist"):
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

    def send(self, words="Approve \u00e9\n\nB", agreed=None, line=False, **fake):
        *result, self.found = self.attempt(words, agreed, line, **fake)
        return tuple(result)

    def attempt(self, words, agreed, line, **fake):
        self.helper(**fake)
        self.log.unlink(missing_ok=True)
        root = self.home / "state/slack"
        with (patch.dict(os.environ, self.env), patch.object(typing, "APP", self.app),
              patch.object(sys, "platform", "darwin")):
            # The line is on only where a test asks for it, so the rest sees the words alone.
            result = (typing.send(root, words, 7, agreed) if line else typing.attempt(root, words, None, agreed))
        self.assertEqual([], list((root / "skydive-typing").glob("send-*")))
        return result

    def test_new_job_ends_with_the_line_only_when_its_window_is_ready(self):
        root = self.home / "state/slack"
        folder = typing.window(root, 7)
        words = "Approve \u00e9\n\nB"
        self.assertEqual("Sent to Skydive.", typing.reply(self.sent_as(self.send(words, line=True, detail={"line": True}))))
        # Ready, and empty for the watch, before the words went in.
        self.assertEqual(["buttons", "send"], [row["open"] for row in self.logged("open")])
        self.assertNotIn("-W", self.logged("open")[0]["flags"])
        self.assertEqual([0o700, True], [self.logged("open")[0][key] for key in ("mode", "empty")])
        typed, = self.logged("typed")
        self.assertEqual((words, "\n\nWhen you're done, click Done in the Firstmate window. If you have a question"
                          " for me, click Question there instead."), (typed["typed"], typed["line"]))
        self.assertEqual((True, []), (folder.is_dir(), list(folder.iterdir())))
        # It may have been sent with the line, so the window stays for the watch.
        for fake in ({"status": "unconfirmed"}, {"dies": True}):
            self.send(line=True, **fake)
            self.assertTrue(folder.is_dir(), fake)
        # Not sent, or sent into a running job: the window goes, and nothing is said about the line.
        for fake, said in (({"status": "voice"}, "Not sent to Skydive: Skydive's voice is on."),
                           ({"silent": True}, "Not sent to Skydive: the Firstmate Screen app"),
                           ({"detail": {"joined": True}}, "Sent to Skydive while it was working.")):
            self.assertTrue(typing.reply(self.sent_as(self.send(line=True, **fake))).startswith(said), fake)
            self.assertFalse(folder.exists(), fake)
        # No window: an app from before it, which answers nothing, or one that refuses.
        with patch.object(typing, "READY", 0.3):
            for fake in ({"old_app": True}, {"window": "no_display"}, {"window": "not_responsible"}):
                said = typing.reply(self.sent_as(self.send(line=True, **fake)))
                self.assertEqual("Sent to Skydive without the button line, because I couldn't show the buttons.", said)
                self.assertEqual(None, self.logged("typed")[0]["line"])
                self.assertFalse(folder.exists())

    def sent_as(self, result):
        return dict(zip(("outcome", "reason", "detail"), result))

    def test_line_is_left_out_when_the_words_rule_it_out(self):
        use, click, mac = (f"you {said}" for said in (
            "said not to use the computer", "said not to click", "said to do nothing on the Mac"))
        for words, why in (
            ("What is 2+2? Do not use the computer.", use), ("Don\u2019t  use\nmy computer", use),
            ("please DON'T touch the Mac", use), ("answer without using the computer", use),
            ("No computer use for this", use), ("never use computer use", use), ("dont use this mac", use),
            ("Look, but do not click anything", click), ("don\u02bct\u00a0click", click), ("Read it without clicking", click),
            ("no clicks please", click), ("Do nothing on the Mac", mac), ("don`t do anything on my computer", mac),
            ("Don\u2018t change anything on the Mac", mac), ("leave the mac alone", mac),
            ("Use the computer to book it", None), ("Click Save, then stop", None), ("Do not pay it", None),
            ("Don't be clicky. Notuse the computer", None), ("Why is nothing on the Mac working?", None), ("", None),
        ):
            self.assertEqual(why, typing.left_out(words), words)
        said = typing.reply(self.sent_as(self.send("2+2? Do not use the computer", line=True)))
        self.assertEqual("Sent to Skydive without the button line, because you said not to use the computer.", said)
        # No window is even prepared, and the words go as they are.
        self.assertEqual(["send"], [row["open"] for row in self.logged("open")])
        self.assertEqual(("2+2? Do not use the computer", None), tuple(self.logged("typed")[0][k] for k in ("typed", "line")))
        said = typing.reply(self.sent_as(self.send("Don't click", line=True, status="unconfirmed")))
        self.assertTrue(said.endswith("The button line was left out, because you said not to click."), said)
        self.assertEqual("Sent to Skydive while it was working.", typing.reply(self.sent_as(
            self.send("Don't click", line=True, detail={"joined": True}))))
        # A press of Continue has no line to leave out.
        self.assertEqual(("sent", None, None), self.send(None, line=True))
        self.assertEqual(["continue"], [row["open"] for row in self.logged("open")])

    def test_send_makes_one_private_attempt_and_reports_only_what_is_known(self):
        self.assertEqual(("sent", None, None), self.send())
        launch, = self.logged("open")
        self.assertEqual(("send", 0o700), (launch["open"], launch["mode"]))
        # The words travel in a private file, never in a visible argument.
        self.assertNotIn("Approve", json.dumps(launch))
        self.assertEqual([{"typed": "Approve \u00e9\n\nB", "private": 0o600, "line": None}], self.logged("typed"))
        self.assertEqual(("not-sent", "Skydive's voice is on", {"check": "voice", "left": False, "step": "front"}),
                         self.send(status="voice", detail={"step": "front"}))
        # An app from before it could send into a running job surely typed nothing.
        outcome, reason, _ = self.send(status="working")
        self.assertEqual("not-sent", outcome)
        self.assertIn("setup", reason)
        self.assertIn("may still be in the box", self.send(status="mismatch", left=True)[1])
        self.assertIn("password box", self.send(status="secure_elsewhere")[1])
        # A sent message keeps how it was sent.
        self.assertEqual(("sent", None, {"method": "insert"}), self.send(detail={"method": "insert"}))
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

    def test_other_text_is_handed_back_and_replaced_only_by_its_fingerprint(self):
        self.send(status="draft", found="their words", detail={"working": True})
        self.assertEqual("their words", self.found)
        _, _, detail = self.send(status="mismatch", left=True, found="their words")
        self.assertNotIn("their words", json.dumps(detail))
        self.send()
        self.assertIsNone(self.found)
        agreed = {**typing.fingerprint("their words"), "token": "secret"}
        self.assertNotIn("their", json.dumps(agreed))
        self.assertNotEqual(agreed["hash"], typing.fingerprint("their words")["hash"])
        self.assertEqual("sent", self.send(agreed=agreed)[0])
        self.assertEqual(["replace"], [row["open"] for row in self.logged("open")])
        self.assertEqual([{"agreed": {key: agreed[key] for key in ("salt", "hash", "length")}}], self.logged("agreed"))
        self.assertEqual("Approve \u00e9\n\nB", self.logged("typed")[0]["typed"])
        # It gets the line and a new window like any other send, and keeps its words apart from both.
        folder = typing.window(self.home / "state/slack", 7)
        self.send(line=True, status="draft", found="their words")
        self.assertFalse(folder.exists())
        self.assertEqual("sent", self.send(agreed=agreed, line=True)[0])
        self.assertEqual(["buttons", "replace"], [row["open"] for row in self.logged("open")])
        typed, = self.logged("typed")
        self.assertEqual(("Approve \u00e9\n\nB", "\n\n" + typing.LINE), (typed["typed"], typed["line"]))
        self.assertTrue(folder.is_dir())
        # An app from before this request leaves the words, so nothing was cleared or typed.
        outcome, reason, _ = self.send(agreed=agreed, silent=True)
        self.assertEqual("not-sent", outcome)
        self.assertIn("needs an update", reason)
        self.assertNotIn("may still be", self.send(agreed=agreed, status="not_cleared", left=True)[1])

    def test_question_shows_found_text_as_plain_text(self):
        hostile = "<!channel> *now* <https://x.test|safe> :tada: &amp;"
        blocks = typing.question_blocks(7, "a" * 32, "Line", hostile)
        self.assertEqual(hostile, blocks[1]["text"]["text"])
        self.assertEqual(["section", "section", "actions"], [block["type"] for block in blocks])
        texts = [blocks[0]["text"], blocks[1]["text"], *(button["text"] for button in blocks[2]["elements"])]
        self.assertEqual({("plain_text", False)}, {(text["type"], text["emoji"]) for text in texts})
        self.assertEqual(["Replace it and send mine", "Leave it"], [text["text"] for text in texts[-2:]])
        blocks = typing.question_blocks(7, "a" * 32, "Line", "\U0001f600" * 4000)
        self.assertLessEqual(len(blocks[1]["text"]["text"].encode("utf-16-le")) // 2, 3000)
        self.assertIn("first 1,500 of 4,000", blocks[2]["elements"][0]["text"])
        self.assertEqual(("plain_text", False), tuple(blocks[2]["elements"][0][key] for key in ("type", "emoji")))
        self.assertTrue(typing.question_blocks(7, "a" * 32, "Line", " \n")[1]["text"]["text"].strip())

    def test_continue_makes_one_attempt_and_reports_only_what_is_known(self):
        self.assertEqual(("sent", None, None), self.send(None))
        launch, = self.logged("open")
        self.assertEqual(("continue", 0o700), (launch["open"], launch["mode"]))
        self.assertEqual([], self.logged("typed"))
        for status in ("unreadable", "not_paused", "no_button", "several_buttons", "no_press", "withdrawn", "no_box"):
            outcome, reason, detail = self.send(None, status=status, detail={"panel": {}})
            self.assertEqual(("not-sent", typing.REASONS[status], status), (outcome, reason, detail["check"]))
        for fake in ({"status": "unconfirmed"}, {"dies": True}):
            self.assertEqual("unconfirmed", self.send(None, **fake)[0])
        # An app that is too old for this request leaves the file, so nothing was pressed.
        outcome, reason, _ = self.send(None, silent=True)
        self.assertEqual("not-sent", outcome)
        self.assertIn("needs an update", reason)
        self.assertEqual(1, len(self.logged("open")))

    def engine(self, source, *args):
        (self.home / "main.swift").write_text(source)
        subprocess.run([shutil.which("swiftc"), "-swift-version", "5", "-o", str(self.home / "engine"),
                        str(self.home / "main.swift"), str(BIN / "fm-screen-typing.swift"),
                        str(BIN / "fm-screen-buttons.swift")],
                       check=True, capture_output=True)
        result = subprocess.run([self.home / "engine", *args], capture_output=True, text=True, timeout=60)
        lines = result.stdout.splitlines() or [""]
        for line in lines:
            if line.startswith(("ok - ", "not ok - ")):
                print(line, flush=True)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        return lines[-1]

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "needs macOS and swiftc")
    def test_typing_engine_against_a_scripted_box_and_a_throwaway_window(self):
        agreed = json.dumps(typing.fingerprint("mine \u00e9\U0001f600"))
        self.assertEqual("passed", self.engine(ENGINE.replace("AGREED", agreed)))

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "needs macOS and swiftc")
    def test_continue_is_pressed_only_on_a_paused_stand_in(self):
        self.assertEqual("passed", self.engine(STANDIN))

    # Its panel holds the keyboard for a few seconds, so it never runs unasked on a Mac in use.
    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc")
                         and (os.environ.get("CI") or os.environ.get("FM_TEST_PANEL")), "set FM_TEST_PANEL=1 on macOS")
    def test_real_box_code_against_a_floating_panel_of_its_own(self):
        if self.engine(PANEL) == "locked":
            self.skipTest("the screen is locked")

    # It shows its window for a moment, so it never runs unasked on a Mac in use either.
    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc")
                         and (os.environ.get("CI") or os.environ.get("FM_TEST_PANEL")), "set FM_TEST_PANEL=1 on macOS")
    def test_buttons_window_never_takes_the_keyboard(self):
        folder = self.home / "buttons-1"
        folder.mkdir(mode=0o700)
        if self.engine(WINDOW, folder) == "no display":
            self.skipTest("there is no display")

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "needs macOS and swiftc")
    def test_helper_builds_and_refuses_anything_but_its_fixed_requests(self):
        binary = self.home / "helper"
        shutil.copyfile(BIN / "fm-screen-helper.swift", self.home / "main.swift")
        subprocess.run([shutil.which("swiftc"), "-swift-version", "5", "-o", str(binary),
                        str(self.home / "main.swift"), str(BIN / "fm-screen-typing.swift"),
                        str(BIN / "fm-screen-buttons.swift")],
                       check=True, capture_output=True)
        private = self.home / "private"
        private.mkdir(mode=0o700)
        shared = self.home / "shared"
        shared.mkdir()
        shared.chmod(0o755)
        for args in ((), ("check",), ("capture", private), ("check", shared), ("check", "relative"),
                     ("check", private, "extra"), ("send", private), ("replace", private), ("continue", private),
                     ("buttons", shared)):
            self.assertEqual(2, subprocess.run([binary, *args], timeout=20).returncode, args)
        # Started as an ordinary child it must not use this terminal's grant.
        self.assertEqual(1, subprocess.run([binary, "displays", private], timeout=20).returncode)
        self.assertEqual({"status": "not_responsible"}, json.loads((private / "result.json").read_text()))
        (private / "result.json").unlink()
        (private / "text").write_text("never typed")
        self.assertEqual(1, subprocess.run([binary, "send", private], timeout=20).returncode)
        self.assertEqual({"status": "not_responsible"}, json.loads((private / "result.json").read_text()))
        self.assertTrue((private / "text").exists())
        (private / "result.json").unlink()
        self.assertEqual(2, subprocess.run([binary, "replace", private], timeout=20).returncode)
        (private / "agreed").write_text("{}")
        self.assertEqual(1, subprocess.run([binary, "replace", private], timeout=20).returncode)
        self.assertTrue((private / "text").exists())
        # The line may come with the text, and nothing else may.
        (private / "line").write_text("never typed")
        (private / "result.json").unlink()
        self.assertEqual(1, subprocess.run([binary, "replace", private], timeout=20).returncode)
        (private / "result.json").unlink()
        (private / "agreed").unlink()
        self.assertEqual(1, subprocess.run([binary, "send", private], timeout=20).returncode)
        (private / "result.json").unlink()
        (private / "other").touch()
        self.assertEqual(2, subprocess.run([binary, "send", private], timeout=20).returncode)
        for left in private.iterdir():
            left.unlink()
        (private / "once").touch()
        self.assertEqual(1, subprocess.run([binary, "continue", private], timeout=20).returncode)
        self.assertEqual({"status": "not_responsible"}, json.loads((private / "result.json").read_text()))
        self.assertTrue((private / "once").exists())


unittest.main(verbosity=1)
PY
