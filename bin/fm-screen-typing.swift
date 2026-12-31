// The typing half of Firstmate Screen: put the owner's words in Skydive's box
// and press Return once. fm-screen-helper.swift calls it for its send request.
//
// deliver() owns the order of the checks and never repeats a Return. Text can go
// into Skydive's box while keys do not reach it, above all over Screen Sharing.
// So one character of the text is selected and typed over with itself, which
// leaves the text as it was and moves only the selection. Return follows only
// when that shows that keys arrive. If it does not, Skydive is hidden, brought
// forward and shown again, which gives its box the keyboard, and asked once more.
// Every key goes to Skydive's process, never to whatever is in front.
//
// Skydive takes text while it works, which is how a question it stopped to ask
// is answered. Whether it works is read once, before typing. If it does, only the
// emptied box can show that Return sent the text, because working proves nothing.
//
// EntryBox is everything deliver() needs from an app, so tests drive it without
// Skydive or an Accessibility grant. SkydiveBox is the real one.
//
// Skydive's own names for its window, box and menu items are matched exactly.
// An update that renames one makes a send refuse; the "Stop Voice" item is the
// exception, because only its presence says that voice is on.
import AppKit
import ApplicationServices
import Carbon
import Security

protocol EntryBox: AnyObject {
    /// A reason not to type now, such as "locked", or nil. Working is not one, but not knowing is.
    func obstacle() -> String?
    var working: Bool? { get }
    var text: String? { get }
    /// The keyboard goes to this box, so a Return would too.
    var focused: Bool { get }
    /// Roles and flags that explain `focused`. Never a title, a label or a value.
    var focusReport: [String: Any] { get }
    /// The app says that another of its controls has the keyboard.
    var focusedElsewhere: Bool { get }
    /// Another app has secure keyboard entry on, as a password box does.
    var secureElsewhere: Bool { get }
    /// Hide the app, bring it forward and show it again. Says what came of it.
    func reopen() -> [String: Bool]
    /// Put the text in without the keyboard, first as an insertion, then as a value.
    func insert(_ text: String)
    func replace(with text: String)
    /// What is selected in the box, in UTF-16 units.
    var selection: NSRange? { get }
    func select(_ range: NSRange)
    /// These are false when no key was sent.
    func type(_ text: String) -> Bool
    func pressSelectAll() -> Bool
    func pressRight() -> Bool
    func pressReturn() -> Bool
    func pause()
}

struct Delivery: Equatable {
    var status: String
    /// Text may still be in the box after a send that stopped before Return.
    var left = false
    /// How it was sent, or where it stopped and what the box looked like then. Never any text.
    var detail: [String: Any] = [:]

    static func == (one: Delivery, other: Delivery) -> Bool {
        one.status == other.status && one.left == other.left
    }
}

// String equality treats composed and decomposed letters as the same.
func same(_ one: String?, _ other: String) -> Bool {
    one.map { Array($0.utf16) == Array(other.utf16) } ?? false
}

/// The character to type over with itself, and where it is. A plain letter or
/// digit if there is one, because an app may change quotes or dashes as they are typed.
func testCharacter(_ words: String) -> (text: String, range: NSRange)? {
    guard let found = words.firstIndex(where: { $0.isASCII && ($0.isLetter || $0.isNumber) })
        // A keyboard event carries at most 20 UTF-16 units.
        ?? words.firstIndex(where: { !$0.isWhitespace && $0.utf16.count <= 20 }) else { return nil }
    let text = String(words[found])
    return (text, NSRange(location: words[..<found].utf16.count, length: text.utf16.count))
}

/// `pace` stretches the short waits before Return. Tests make them shorter.
func deliver(_ words: String, to box: EntryBox, prepare: TimeInterval = 12, confirm: TimeInterval = 8,
             pace: Double = 1) -> Delivery {
    func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    let limit = now() + prepare
    func wait(_ seconds: TimeInterval, _ ready: () -> Bool) -> Bool {
        let end = now() + seconds
        while !ready() {
            if now() >= end { return false }
            box.pause()
        }
        return true
    }
    var step = "start"
    // What was done, saved for a sent message too.
    var done: [String: Any] = ["method": "none"], probes: [String: String] = [:]
    func ended(_ status: String, _ more: [String: Any] = [:]) -> Delivery {
        let detail: [String: Any] = ["step": step, "probes": probes, "focus": box.focusReport,
                                     "box_length": box.text.map { $0.utf16.count as Any } ?? "unreadable",
                                     "words_length": words.utf16.count]
        return Delivery(status: status, detail: done.merging(detail) { $1 }.merging(more) { $1 })
    }
    func stop(_ status: String) -> Delivery {
        // Described first, because clearing the box can change it.
        var result = ended(status)
        if same(box.text, words) {
            box.replace(with: "")
            _ = wait(0.6 * pace) { same(box.text, "") }
        }
        result.left = !same(box.text, "")
        return result
    }
    // The words may have been sent, so nothing is cleared or tried again.
    func unconfirmed(_ more: [String: Any] = [:]) -> Delivery {
        ended("unconfirmed", more.merging(["working": box.working as Any? ?? "unknown"]) { $1 })
    }

    /// The checks before every key. Text comes last, so nothing is asked of
    /// Skydive between its answer and the key.
    func unready(_ keyboard: () -> Bool = { true }) -> String? {
        if let obstacle = box.obstacle() { return obstacle }
        guard now() < limit else { return "slow" }
        guard keyboard() else { return "focus" }
        return same(box.text, words) ? nil : "mismatch"
    }

    if let obstacle = box.obstacle() { return ended(obstacle) }
    guard let current = box.text else { return ended("no_box") }
    guard current.isEmpty else { return ended("draft") }
    guard let joined = box.working else { return ended("unknown_state") }
    if joined { done["joined"] = true }

    step = "text"
    for (method, put) in [("insert", box.insert), ("value", box.replace(with:))] {
        done["method"] = method
        put(words)
        if wait(0.8 * pace, { same(box.text, words) }) { break }
        // Putting it in again could repeat text that was taken and sent by its own line break.
        guard same(box.text, "") else { return stop("mismatch") }
        // In a running job nothing would show that, so there only text without one is safe.
        guard joined ? !words.contains(where: \.isNewline) : box.working == false else { return unconfirmed() }
    }
    guard same(box.text, words) else { return stop("mismatch") }

    /// Whether keys reach the box: "passed", or the first thing that did not
    /// happen. `refusal` is set when something changed, which ends the send.
    var refusal: String?
    func probe(_ character: (text: String, range: NSRange)) -> String {
        let end = NSRange(location: words.utf16.count, length: 0)
        func moved(_ range: NSRange, _ seconds: TimeInterval) -> Bool {
            let came = wait(seconds * pace) { box.selection == range }
            refusal = unready()
            return came && refusal == nil
        }
        refusal = unready()
        guard refusal == nil else { return "not_tried" }
        if box.focusedElsewhere { return "other_focus" }
        // A key that is only late then changes the text, which stops the send.
        defer { box.select(end) }
        box.select(character.range)
        guard moved(character.range, 0.6) else { return "not_selected" }
        guard box.type(character.text), moved(NSRange(location: NSMaxRange(character.range), length: 0), 0.7)
        else { return "no_character" }
        // Characters can arrive where commands, which Return is, do not.
        guard box.pressSelectAll(), moved(NSRange(location: 0, length: end.location), 0.5) else { return "no_select_all" }
        guard box.pressRight(), moved(end, 0.5) else { return "no_arrow" }
        return "passed"
    }

    step = "keyboard"
    guard let character = testCharacter(words) else { return stop("focus") }
    probes["as_found"] = probe(character)
    if let refusal { return stop(refusal) }
    if probes["as_found"] != "passed" {
        // Coming forward would take the keyboard from a password being typed.
        if box.secureElsewhere { return stop("secure_elsewhere") }
        done["reopened"] = box.reopen()
        probes["reopened"] = probe(character)
        if let refusal { return stop(refusal) }
        guard probes["reopened"] == "passed" else { return stop("focus") }
    }

    step = "return"
    _ = wait(1 * pace) { box.focused }
    let atReturn = box.focusReport
    if let reason = unready({ box.focused }) { return stop(reason) }
    guard box.pressReturn() else { return stop("focus") }
    step = "confirm"
    if wait(confirm, { same(box.text, "") && (joined || box.working == true) }) {
        return Delivery(status: "ok", detail: done.merging(["probes": probes]) { $1 })
    }
    return unconfirmed(["focus_at_return": atReturn])
}

func screenLocked() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
    return session["CGSSessionScreenIsLocked"] as? Bool == true
}

final class SkydiveBox: EntryBox {
    static let bundle = "com.openai.sky.dive"
    static let signature = "anchor apple generic and identifier \"\(bundle)\""
        + " and certificate leaf[subject.OU] = \"2DC432GLL2\""

    private let process: pid_t
    private let app: AXUIElement
    private let window: AXUIElement
    private let box: AXUIElement

    /// The box of the one running, genuine Skydive, or the reason there is none.
    static func find() -> (SkydiveBox?, String) {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            .filter { !$0.isTerminated }
        guard running.count == 1 else { return (nil, running.isEmpty ? "not_running" : "several") }
        let process = running[0].processIdentifier
        guard genuine(process) else { return (nil, "signature") }
        guard let found = SkydiveBox(process) else { return (nil, "no_box") }
        return (found, "")
    }

    private static func genuine(_ process: pid_t) -> Bool {
        var code: SecCode?
        var requirement: SecRequirement?
        let attributes = [kSecGuestAttributePid: process] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(signature as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    /// Only for find(), which checks the signature, and for tests on their own process.
    init?(_ process: pid_t) {
        self.process = process
        app = AXUIElementCreateApplication(process)
        // On this element it holds for every one this process asks, not only for `app`.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.6)
        guard let (window, box) = Self.locate(app) else { return nil }
        self.window = window
        self.box = box
    }

    private static func locate(_ app: AXUIElement) -> (AXUIElement, AXUIElement)? {
        let windows = (value(app, kAXWindowsAttribute) as? [AXUIElement] ?? [])
            .filter { value($0, kAXTitleAttribute) as? String == "Skydive Launcher" }
        guard windows.count == 1 else { return nil }
        let boxes = descendants(windows[0], depth: 10).filter {
            value($0, kAXRoleAttribute) as? String == kAXTextAreaRole
                && value($0, kAXDescriptionAttribute) as? String == "Instructions"
        }
        return boxes.count == 1 ? (windows[0], boxes[0]) : nil
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    private static func descendants(_ element: AXUIElement, depth: Int) -> [AXUIElement] {
        guard depth > 0 else { return [] }
        let children = value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        return children + children.flatMap { descendants($0, depth: depth - 1) }
    }

    /// The Session menu's items, or nil when the menu cannot be read.
    private var session: [AXUIElement]? {
        guard let bar = Self.value(app, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID()
        else { return nil }
        let menus = Self.value(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? []
        guard let menu = menus.first(where: { Self.value($0, kAXTitleAttribute) as? String == "Session" })
        else { return nil }
        return Self.descendants(menu, depth: 3)
    }

    private static func item(_ title: String, in items: [AXUIElement]) -> AXUIElement? {
        items.first { value($0, kAXTitleAttribute) as? String == title }
    }

    var working: Bool? {
        guard let items = session, let stop = Self.item("Stop Skydive", in: items) else { return nil }
        return Self.value(stop, kAXEnabledAttribute) as? Bool
    }

    func obstacle() -> String? {
        if screenLocked() { return "locked" }
        guard let items = session, working != nil else { return "unknown_state" }
        if Self.item("Stop Voice", in: items) != nil { return "voice" }
        guard let (_, current) = Self.locate(app), CFEqual(current, box) else { return "no_box" }
        return nil
    }

    var text: String? { Self.value(box, kAXValueAttribute) as? String }

    // Skydive's box is in a floating panel, which can hold the keyboard while
    // another app is in front and while Skydive names no focused window. AppKit
    // calls a text view focused only while its window has the keyboard, so the
    // box's own answer is the one needed. Skydive naming another element wins.
    var focused: Bool {
        guard Self.value(box, kAXFocusedAttribute) as? Bool == true else { return false }
        return Self.value(app, kAXFocusedUIElementAttribute).map { CFEqual($0, box) } ?? true
    }

    var focusReport: [String: Any] {
        func flag(_ element: AXUIElement, _ name: String) -> Any { Self.value(element, name) as? Bool as Any? ?? "none" }
        // Only a name in the form macOS uses for roles, so no text can pass as one.
        func role(_ element: AXUIElement, _ name: String) -> String {
            guard let role = Self.value(element, name) as? String else { return "none" }
            return role.range(of: "^AX[A-Za-z]{1,40}$", options: .regularExpression) == nil ? "other" : role
        }
        func describe(_ element: AXUIElement, _ ours: AXUIElement) -> [String: Any] {
            ["role": role(element, kAXRoleAttribute), "subrole": role(element, kAXSubroleAttribute),
             "focused": flag(element, kAXFocusedAttribute), "main": flag(element, kAXMainAttribute),
             "expected": CFEqual(element, ours)]
        }
        func named(_ name: String, _ ours: AXUIElement) -> Any {
            guard let found = Self.value(app, name), CFGetTypeID(found) == AXUIElementGetTypeID() else { return "none" }
            return describe(found as! AXUIElement, ours)
        }
        return ["front": flag(app, kAXFrontmostAttribute), "secure_entry": IsSecureEventInputEnabled(),
                "box": describe(box, box), "window": describe(window, window),
                "focused_window": named(kAXFocusedWindowAttribute, window),
                "focused_element": named(kAXFocusedUIElementAttribute, box)]
    }

    var focusedElsewhere: Bool {
        Self.value(app, kAXFocusedUIElementAttribute).map { !CFEqual($0, box) && !CFEqual($0, window) } ?? false
    }
    var secureElsewhere: Bool { IsSecureEventInputEnabled() }

    // Bringing Skydive forward without hiding it first did not give its box the
    // keyboard over Screen Sharing. The times are what worked there, with room to spare.
    func reopen() -> [String: Bool] {
        guard let running = NSRunningApplication(processIdentifier: process) else { return [:] }
        func wait(_ seconds: TimeInterval, _ ready: () -> Bool = { false }) {
            let end = ProcessInfo.processInfo.systemUptime + seconds
            while !ready(), ProcessInfo.processInfo.systemUptime < end { pause() }
        }
        func front() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == process }
        running.hide()
        wait(0.35) { running.isHidden }
        let hid = running.isHidden
        wait(0.1)
        // macOS can ignore activate() from an app the owner did not click.
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        running.activate()
        wait(0.9, front)
        for _ in 0..<2 where running.isHidden {
            running.unhide()
            wait(0.4) { !running.isHidden }
        }
        wait(0.1)
        wait(1) { Self.locate(app) != nil }
        return ["hid": hid, "front": front(), "shown": !running.isHidden]
    }

    var selection: NSRange? {
        guard let found = Self.value(box, kAXSelectedTextRangeAttribute), CFGetTypeID(found) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        guard AXValueGetValue(found as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    func select(_ range: NSRange) {
        var range = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &range) else { return }
        AXUIElementSetAttributeValue(box, kAXSelectedTextRangeAttribute as CFString, value)
    }

    func insert(_ text: String) {
        AXUIElementSetAttributeValue(box, kAXSelectedTextAttribute as CFString, text as CFString)
    }

    func replace(with text: String) {
        AXUIElementSetAttributeValue(box, kAXValueAttribute as CFString, text as CFString)
    }

    // Events go to Skydive's process, never to whatever is in front.
    private func press(_ key: Int, _ text: String? = nil, _ flags: CGEventFlags = []) -> Bool {
        let events = [true, false].compactMap {
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: $0)
        }
        guard events.count == 2 else { return false }
        for event in events {
            // A key held at the Mac must not turn this into a shortcut.
            event.flags = flags
            if let text {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event.postToPid(process)
        }
        return true
    }

    func type(_ text: String) -> Bool { press(kVK_ANSI_A, text) }
    func pressSelectAll() -> Bool { press(kVK_ANSI_A, nil, .maskCommand) }
    func pressRight() -> Bool { press(kVK_RightArrow) }
    func pressReturn() -> Bool { press(kVK_Return) }
    func pause() { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05)) }
}
