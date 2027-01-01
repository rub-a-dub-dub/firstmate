// The typing half of Firstmate Screen: put the owner's words in Skydive's box
// and press Return once, or press its Continue button once when it is paused.
// fm-screen-helper.swift calls it for its send and continue requests.
//
// deliver() owns the order of the checks and never repeats a Return. Text can go
// into Skydive's box while keys do not reach it, above all over Screen Sharing.
// So one character of the text is selected and typed over with itself, which
// leaves the text as it was and moves only the selection. Return follows only
// when that shows that keys arrive. If it does not, Skydive is hidden, brought
// forward and shown again, which gives its box the keyboard, and asked once more.
// Every key goes to Skydive's process, never to whatever is in front.
//
// A box that gets the keyboard can select all of its text, and a letter typed
// then replaces everything. So an arrow key, which can only move the selection,
// has to arrive before that letter is sent. If the letter still replaces the
// text, deliver() clears it and starts over, once. It clears nothing else that
// it did not put there, except text whose salted hash the caller passes because
// the owner agreed to lose it. Any other text is given back as `found`.
//
// Skydive takes text while it works, which is how a question it stopped to ask
// is answered. Whether the text joins a running job is decided by one reading,
// before any text goes in: Skydive's "Stop Skydive" menu item can turn on while
// text is being entered with no job running, so a later reading could call an idle
// Skydive busy. If a job was running, only the emptied box can show that Return
// sent the text, because working proves nothing.
//
// resume() owns the checks before Continue. It uses no keyboard and no screen
// position, only the button's own accessibility press action, and never repeats
// it: Apple documents that a press which reports an error may still have worked.
//
// EntryBox and PausedPanel are everything these two need from an app, so tests
// drive them without Skydive or an Accessibility grant. SkydiveBox is the real one.
//
// Skydive's own names for its window, box and menu items are matched exactly.
// An update that renames one makes a send refuse; the "Stop Voice" item is the
// exception, because only its presence says that voice is on.
import AppKit
import ApplicationServices
import Carbon
import CryptoKit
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
    /// Text in the box that is not ours, for the owner only. Never saved.
    var found: String?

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

/// Text that the owner agreed to lose, known only by its salted hash and its length in UTF-16 units.
struct Agreed: Decodable {
    var salt: String, hash: String, length: Int

    func matches(_ text: String) -> Bool {
        text.utf16.count == length
            && SHA256.hash(data: Data((salt + text).utf8)).map { String(format: "%02x", $0) }.joined() == hash
    }
}

private func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

private func waited(_ seconds: TimeInterval, on box: EntryBox, _ ready: () -> Bool) -> Bool {
    let end = uptime() + seconds
    while !ready() {
        if uptime() >= end { return false }
        box.pause()
    }
    return true
}

private func emptied(_ box: EntryBox, _ pace: Double) -> Bool {
    box.replace(with: "")
    return waited(0.6 * pace, on: box) { same(box.text, "") }
}

/// `agreed` is the text in the box that may be cleared first. `ending` is added
/// to the words unless they go into a running job. `pace` stretches the short
/// waits before Return. Tests make them shorter.
func deliver(_ words: String, adding ending: String = "", to box: EntryBox, replacing agreed: Agreed? = nil,
             prepare: TimeInterval = 12, confirm: TimeInterval = 8, pace: Double = 1) -> Delivery {
    let limit = uptime() + prepare
    var notes: [String: Any] = [:]
    // Skydive can look busy because of text in its box, so a job counts as
    // running only if the readings before and after clearing it agree.
    var busy = true
    // The box is read last, so nothing else is asked between that and clearing it.
    if let agreed, box.obstacle() == nil, let working = box.working,
       let current = box.text, !current.isEmpty, agreed.matches(current) {
        guard emptied(box, pace) else { return Delivery(status: "not_cleared", left: true) }
        notes["replaced"] = true
        busy = working
    }
    func attempt() -> Delivery {
        var result = deliverOnce(words, adding: ending, to: box, busy: busy, limit: limit, confirm: confirm, pace: pace)
        result.detail.merge(notes) { $1 }
        return result
    }
    let first = attempt()
    guard first.status == "wiped" else { return first }
    notes["wiped"] = first.detail["probes"]
    busy = first.detail["joined"] as? Bool == true
    return attempt()
}

/// One try, from an empty box. "wiped" means that the test character replaced the text and was cleared.
private func deliverOnce(_ words: String, adding ending: String, to box: EntryBox, busy: Bool, limit: TimeInterval,
                         confirm: TimeInterval, pace: Double) -> Delivery {
    var words = words
    func wait(_ seconds: TimeInterval, _ ready: () -> Bool) -> Bool { waited(seconds, on: box, ready) }
    var step = "start"
    // What was done, saved for a sent message too.
    var done: [String: Any] = ["method": "none"], probes: [String: String] = [:]
    var filled = false
    let character = testCharacter(words)
    func ended(_ status: String, _ more: [String: Any] = [:]) -> Delivery {
        let detail: [String: Any] = ["step": step, "probes": probes, "focus": box.focusReport,
                                     "box_length": box.text.map { $0.utf16.count as Any } ?? "unreadable",
                                     "words_length": words.utf16.count]
        return Delivery(status: status, detail: done.merging(detail) { $1 }.merging(more) { $1 })
    }
    func stop(_ status: String) -> Delivery {
        // Described first, because clearing the box can change it.
        var result = ended(status)
        let current = box.text
        // This try saw the box empty and then saw all of its text there, and Return was not pressed.
        let leftover = filled && !same(current, words) && character.map { same(current, $0.text) } == true
        if leftover, status == "mismatch" { result.status = "wiped" }
        if leftover || same(current, words) {
            if !emptied(box, pace), result.status == "wiped" { result.status = "not_cleared" }
        } else if status == "mismatch", let current, !current.isEmpty {
            result = other(result, current)
        }
        result.left = !same(box.text, "")
        return result
    }
    func other(_ result: Delivery, _ text: String) -> Delivery {
        var result = result
        result.found = text
        result.detail["working"] = box.working as Any? ?? "unknown"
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
        guard uptime() < limit else { return "slow" }
        guard keyboard() else { return "focus" }
        return same(box.text, words) ? nil : "mismatch"
    }

    if let obstacle = box.obstacle() { return ended(obstacle) }
    guard let working = box.working else { return ended("unknown_state") }
    let joined = working && busy
    guard let current = box.text else { return ended("no_box") }
    guard current.isEmpty else { return other(ended("draft"), current) }
    if joined { done["joined"] = true }
    // From here on it is one text, so every check covers the ending too.
    if !joined, !ending.isEmpty {
        words += ending
        done["line"] = true
    }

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
    filled = true

    /// Whether keys reach the box: "passed", or the first thing that did not
    /// happen. `refusal` is set when something changed, which ends the send.
    var refusal: String?
    func probe(_ character: (text: String, range: NSRange)) -> String {
        let after = NSRange(location: NSMaxRange(character.range), length: 0)
        let end = NSRange(location: words.utf16.count, length: 0)
        func moved(_ range: NSRange, _ seconds: TimeInterval) -> Bool {
            let came = wait(seconds * pace) { box.selection == range }
            refusal = unready()
            return came && refusal == nil
        }
        /// The character stays selected for a moment. Getting the keyboard, or a late arrow, can change that.
        func selected() -> Bool {
            for _ in 0..<3 {
                box.select(character.range)
                guard moved(character.range, 0.6) else { return false }
                if !wait(0.2 * pace, { box.selection != character.range }) {
                    refusal = unready()
                    return refusal == nil
                }
            }
            return false
        }
        refusal = unready()
        guard refusal == nil else { return "not_tried" }
        if box.focusedElsewhere { return "other_focus" }
        defer { box.select(end) }
        // The first arrow can be spent on a box that selected everything just before it came.
        var arrives = false
        for _ in 0..<2 where !arrives {
            guard selected() else { return "not_selected" }
            arrives = box.pressRight() && moved(after, 0.7)
            guard refusal == nil else { return "no_key" }
        }
        guard arrives else { return "no_key" }
        guard selected() else { return "not_selected" }
        guard box.type(character.text), moved(after, 0.7) else { return "no_character" }
        // Characters can arrive where commands, which Return is, do not.
        guard box.pressSelectAll(), moved(NSRange(location: 0, length: end.location), 0.5) else { return "no_select_all" }
        guard box.pressRight(), moved(end, 0.5) else { return "no_arrow" }
        return "passed"
    }

    step = "keyboard"
    guard let character else { return stop("focus") }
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

/// One reading of Skydive's panel.
struct PanelLook {
    /// False when Skydive did not answer everything, so something may be missing here.
    var complete = true
    var hasBox = false
    var paused = false
    /// Every button named Continue.
    var buttons: [(enabled: Bool, pressable: Bool)] = []
    /// Roles, flags and counts. Never a title, a label or a value.
    var report: [String: Any] = [:]
}

protocol PausedPanel: AnyObject {
    var locked: Bool { get }
    var working: Bool? { get }
    func look() -> PanelLook
    /// Ask the one enabled Continue button of the last look to press itself. Returns macOS's result code.
    func pressContinue() -> Int
    func pause()
}

/// `claim` takes the request just before the press and is false if its caller has given up on it.
func resume(_ panel: PausedPanel, claim: () -> Bool, confirm: TimeInterval = 8) -> Delivery {
    let working = panel.working
    // Last of the readings, so nothing is asked of Skydive between it and the press.
    let before = panel.look()
    var detail: [String: Any] = ["working": working as Any? ?? "unknown", "panel": before.report]
    let enabled = before.buttons.filter(\.enabled)
    let refusal: String? = panel.locked ? "locked"
        : working == nil ? "unknown_state"
        : !before.complete ? "unreadable"
        : !before.hasBox ? "no_box"
        : !before.paused ? "not_paused"
        : enabled.isEmpty ? "no_button"
        : enabled.count > 1 ? "several_buttons"
        : !enabled[0].pressable ? "no_press"
        : !claim() ? "withdrawn" : nil
    if let refusal { return Delivery(status: refusal, detail: detail) }

    detail["press"] = panel.pressContinue()
    let end = ProcessInfo.processInfo.systemUptime + confirm
    while true {
        let after = panel.look(), working = panel.working
        if after.complete, !after.paused || after.buttons.isEmpty, working == true {
            return Delivery(status: "ok", detail: detail)
        }
        if ProcessInfo.processInfo.systemUptime >= end {
            detail["after"] = ["working": working as Any? ?? "unknown", "panel": after.report] as [String: Any]
            return Delivery(status: "unconfirmed", detail: detail)
        }
        panel.pause()
    }
}

func screenLocked() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
    return session["CGSSessionScreenIsLocked"] as? Bool == true
}

final class SkydiveBox: EntryBox, PausedPanel {
    static let bundle = "com.openai.sky.dive"
    static let signature = "anchor apple generic and identifier \"\(bundle)\""
        + " and certificate leaf[subject.OU] = \"2DC432GLL2\""

    private let process: pid_t
    private let app: AXUIElement
    private let window: AXUIElement
    private let box: AXUIElement
    private var continueButton: AXUIElement?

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

    private static func launchers(_ app: AXUIElement) -> [AXUIElement] {
        (value(app, kAXWindowsAttribute) as? [AXUIElement] ?? [])
            .filter { value($0, kAXTitleAttribute) as? String == "Skydive Launcher" }
    }

    private static func isBox(_ element: AXUIElement) -> Bool {
        value(element, kAXRoleAttribute) as? String == kAXTextAreaRole
            && value(element, kAXDescriptionAttribute) as? String == "Instructions"
    }

    private static func locate(_ app: AXUIElement) -> (AXUIElement, AXUIElement)? {
        let windows = launchers(app)
        guard windows.count == 1 else { return nil }
        let boxes = descendants(windows[0], depth: 10).filter(isBox)
        return boxes.count == 1 ? (windows[0], boxes[0]) : nil
    }

    /// Explains "no_box" with counts and roles, never text.
    static func outline() -> [String: Any] {
        guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first
        else { return [:] }
        let app = AXUIElementCreateApplication(running.processIdentifier), panels = launchers(app)
        let parts = panels.flatMap { descendants($0, depth: 10) }
        return ["windows": (value(app, kAXWindowsAttribute) as? [AXUIElement])?.count as Any? ?? "unreadable",
                "panels": panels.count, "boxes": parts.filter(isBox).count,
                "roles": Dictionary(parts.map { (role($0, kAXRoleAttribute), 1) }, uniquingKeysWith: +)]
    }

    // Only a name in the form macOS uses for roles, so no text can pass as one.
    private static func role(_ element: AXUIElement, _ name: String) -> String { role(value(element, name)) }
    private static func role(_ value: CFTypeRef?) -> String {
        guard let role = value as? String else { return "none" }
        return role.range(of: "^AX[A-Za-z]{1,40}$", options: .regularExpression) == nil ? "other" : role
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
        func describe(_ element: AXUIElement, _ ours: AXUIElement) -> [String: Any] {
            ["role": Self.role(element, kAXRoleAttribute), "subrole": Self.role(element, kAXSubroleAttribute),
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

    var locked: Bool { screenLocked() }

    // The usage pause, as one text or as "Paused" directly followed by the rest.
    // Skydive may say "Paused" for another reason, and may show its usage at any
    // time. macOS leaves plain containers out, so sharing a parent proves nothing.
    private static let limitLeft = "\\d{1,3}% of [\\w -]{1,30} limit left"
    private static func reads(_ text: String, _ pattern: String) -> Bool {
        text.range(of: "^\\s*(?:\(pattern))\\s*$", options: [.regularExpression, .caseInsensitive]) != nil
    }

    func look() -> PanelLook {
        var look = PanelLook()
        var unread: [String: Int] = [:], roles: [String: Int] = [:], buttons: [[String: Any]] = []
        var pausedTexts = 0, limitTexts = 0, boxes = 0, elsewhere: [String] = []
        let limit = ProcessInfo.processInfo.systemUptime + 5
        continueButton = nil

        func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var result: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(element, name as CFString, &result)
            if error == .success { return result }
            if [.noValue, .attributeUnsupported].contains(error) { return nil }
            unread["\(name) \(error.rawValue)", default: 0] += 1
            // Apps answer some attributes with odd errors, but a child or an answer must not go missing.
            if name == kAXChildrenAttribute || [.cannotComplete, .invalidUIElement, .apiDisabled].contains(error) {
                look.complete = false
            }
            return nil
        }
        func words(_ element: AXUIElement, _ names: [String]) -> [String] {
            names.compactMap { (read(element, $0) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        func examine(_ button: AXUIElement, _ children: [AXUIElement]) {
            var names = words(button, [kAXTitleAttribute, kAXDescriptionAttribute]), source = "own"
            if names.isEmpty {
                source = "child"
                names = children.filter { read($0, kAXRoleAttribute) as? String == kAXStaticTextRole }
                    .flatMap { words($0, [kAXValueAttribute]) }
            }
            // Every name it has must agree: "Continue" described as something else is another button.
            let named = !names.isEmpty && names.allSatisfy { $0 == "Continue" }
            let enabled = read(button, kAXEnabledAttribute) as? Bool
            var actions: CFArray?
            let answered = AXUIElementCopyActionNames(button, &actions) == .success
            let pressable = answered && (actions as? [String] ?? []).contains(kAXPressAction)
            if named {
                look.buttons.append((enabled == true, pressable))
                if enabled == true { continueButton = button }
            }
            guard buttons.count < 30 else { return }
            let partly = names.contains { $0.localizedCaseInsensitiveContains("continue") }
            buttons.append(["subrole": Self.role(button, kAXSubroleAttribute), "enabled": enabled as Any? ?? "none",
                            "press": pressable, "continue": named ? source : partly ? "partly" : "no"])
        }
        func walk(_ element: AXUIElement, _ depth: Int, inButton: Bool) {
            guard depth > 0, ProcessInfo.processInfo.systemUptime < limit else {
                look.complete = false
                unread["too_much", default: 0] += 1
                return
            }
            let children = read(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            let role = Self.role(read(element, kAXRoleAttribute))
            let inside = inButton || role == kAXButtonRole
            roles[role, default: 0] += 1
            if role == kAXTextAreaRole {
                // What is typed in a box is not something that Skydive says.
                if Self.isBox(element) { boxes += 1 }
                return
            }
            if role == kAXButtonRole { examine(element, children) }
            var afterPaused = false
            for child in children {
                let role = Self.role(read(child, kAXRoleAttribute))
                let follows = afterPaused
                afterPaused = false
                if role == kAXTextAreaRole { continue }
                for text in words(child, [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute]) {
                    let whole = Self.reads(text, "Paused\\s*[·•]\\s*\(Self.limitLeft)")
                    if text.lowercased().hasPrefix("paused") { pausedTexts += 1 }
                    if text.lowercased().hasSuffix("limit left") { limitTexts += 1 }
                    if role == kAXStaticTextRole {
                        if whole || follows && Self.reads(text, "[·•]?\\s*\(Self.limitLeft)") { look.paused = true }
                        if Self.reads(text, "Paused") || follows && Self.reads(text, "[·•]") { afterPaused = true }
                    }
                    let odd = whole ? role != kAXStaticTextRole : text == "Continue" && role != kAXButtonRole
                    if odd, !inside, elsewhere.count < 10 {
                        elsewhere.append((whole ? "paused " : "continue ") + role)
                    }
                }
            }
            for child in children { walk(child, depth - 1, inButton: inside) }
        }

        let panels = Self.launchers(app)
        if panels.count == 1 { walk(panels[0], 25, inButton: false) } else { look.complete = false }
        look.hasBox = boxes == 1
        look.report = ["complete": look.complete, "panels": panels.count, "boxes": boxes, "paused": look.paused,
                       "paused_texts": pausedTexts, "limit_texts": limitTexts, "buttons": buttons,
                       "elsewhere": elsewhere, "roles": roles, "unread": unread]
        return look
    }

    func pressContinue() -> Int {
        guard let continueButton else { return Int(AXError.invalidUIElement.rawValue) }
        return Int(AXUIElementPerformAction(continueButton, kAXPressAction as CFString).rawValue)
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
