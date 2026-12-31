// The typing half of Firstmate Screen: put the owner's words in Skydive's box
// and submit them once. fm-screen-helper.swift calls it for its send request.
//
// deliver() owns the order of the checks. The text goes in without the keyboard.
// Then each technique is one way to get the keyboard into Skydive's box:
//   as_found     Skydive is left as it is
//   reopen       Skydive is hidden, brought forward and shown again
//   click        one click in the box
//   our_window   a small window of ours is active, under our secure entry, as
//                Terminal and DiveSwitch have it
//   password     the same with a password field, for which macOS turns secure
//                entry on itself
//   diveswitch   DiveSwitch's own switch, only if the owner has it open and off
// A probe judges it, never a Return: one letter of the text is selected and
// typed over with itself, so the text stays the same and only the selection
// shows that the key came. The first technique that passes gets the one Return.
//   unproven     none passed: the one Return goes to Skydive's process anyway
// Once a Return is posted the answer is ok or unconfirmed, and nothing else is
// tried. EntryBox is everything it needs from an app, so tests drive it without
// Skydive or an Accessibility grant. SkydiveBox is the real one.
//
// Skydive's own names for its window, box and menu items are matched exactly.
// An update that renames one makes a send refuse; the "Stop Voice" item is the
// exception, because only its presence says that voice is on.
import AppKit
import ApplicationServices
import Carbon
import Security

/// Where a key goes: to Skydive's process, or wherever a real key would go.
/// The second is used only while our window or DiveSwitch is known to be active.
enum Route: String { case process, system }

protocol EntryBox: AnyObject {
    /// A reason not to type now, such as "working", or nil.
    func obstacle() -> String?
    var working: Bool? { get }
    var text: String? { get }
    /// The app says that the keyboard goes to this box.
    var focused: Bool { get }
    /// The app names something else that has the keyboard.
    var focusElsewhere: Bool { get }
    /// Roles, flags and error numbers that explain `focused`. Never a title, a label or a value.
    var focusReport: [String: Any] { get }
    func bringForward()
    /// Hide the app, bring it forward and show it again.
    func reopen() -> [String: Any]
    /// Put the text in without the keyboard, first as an insertion, then as a value.
    func insert(_ text: String)
    func replace(with text: String)
    /// What is selected in the box, in UTF-16 units.
    var selection: NSRange? { get }
    /// The result is Accessibility's error number, 0 for none.
    func select(_ range: NSRange) -> Int
    /// These are false when no key was sent.
    func type(_ text: String, by route: Route) -> Bool
    func pressSelectAll() -> Bool
    func pressRight() -> Bool
    func pressReturn(by route: Route) -> Bool
    /// The controls in the app's window, without any of its text.
    var controls: [[String: Any]] { get }
    /// Another program has secure entry on. Asked only while no way of ours has it on.
    var secureElsewhere: Bool { get }
    func secureEntry(_ on: Bool) -> Bool
    /// Make a small empty window of ours active, and put it away again.
    func takeKeyboard(password: Bool)
    func dropKeyboard()
    /// Our window is active and key, so a key that misses lands in it.
    var holdsKeyboard: Bool { get }
    /// Our window received a key.
    var caught: Bool { get }
    /// DiveSwitch is running, once, with its switch where we expect it.
    var switchFound: Bool { get }
    /// Bring DiveSwitch forward and turn its switch on, if it is known to be off.
    func switchOn()
    /// DiveSwitch is active, on, and secure entry is on.
    var switchHolds: Bool { get }
    /// Turn it off if we turned it on and it is known to be on. True once it is off.
    func switchOff() -> Bool
    /// DiveSwitch's own message, one of a fixed list.
    var switchMessage: String { get }
    /// One click inside the box. "click" is "clicked", or why none was sent.
    func click() -> [String: Any]
    /// Put the pointer back after the click.
    func restorePointer()
    func pause()
}

struct Delivery: Equatable {
    var status: String
    /// Text may still be in the box after a send that stopped before submitting.
    var left = false
    /// The way that ran, where it stopped and what the box looked like, without any text.
    var detail: [String: Any] = [:]

    static func == (one: Delivery, other: Delivery) -> Bool {
        one.status == other.status && one.left == other.left
    }
}

// String equality treats composed and decomposed letters as the same.
func same(_ one: String?, _ other: String) -> Bool {
    one.map { Array($0.utf16) == Array(other.utf16) } ?? false
}

/// Where the element on top is, as seen from the box. Only "box" and "inside" can be clicked.
func relation<Element: Equatable>(of top: Element, to box: Element, in window: Element,
                                  parent: (Element) -> Element?) -> String {
    if top == box { return "box" }
    var above = parent(top)
    for _ in 0..<10 {
        guard let element = above else { break }
        if element == box { return "inside" }
        above = parent(element)
    }
    return top != window && parent(box) == top ? "parent" : "none"
}

/// A letter or digit that one plain key stands for, and where it is in UTF-16 units.
func plainLetter(_ words: String) -> (text: String, at: Int)? {
    guard let found = words.firstIndex(where: { $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
    return (String(words[found]), words[..<found].utf16.count)
}

/// `settle` is how long the keyboard gets to follow a window, and the shorter
/// waits before a Return are multiples of it. The helper gives up 42 seconds
/// after it starts, so `prepare` and `confirm` together stay below that.
func deliver(_ words: String, to box: EntryBox, prepare: TimeInterval = 30, confirm: TimeInterval = 8,
             settle: TimeInterval = 0.3, progress: @escaping ([String: Any]) -> Void = { _ in }) -> Delivery {
    struct Stop: Error { let delivery: Delivery }
    func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    let start = now()
    func wait(_ seconds: TimeInterval, _ ready: () -> Bool = { false }) -> Bool {
        let end = now() + seconds
        while !ready() {
            if now() >= end { return false }
            box.pause()
        }
        return true
    }
    var placed = words
    var step = "start", method = "none", way = "none"
    var controls: [[String: Any]] = [], probes: [String: [String: Any]] = [:]
    func note(_ more: [String: Any]) {
        probes[way, default: [:]].merge(more) { $1 }
        progress(["step": step, "method": method, "way": way, "probes": probes])
    }

    /// The box compared with his words, without any of its text.
    func state() -> String {
        func plain(_ text: String) -> String { String(String.UnicodeScalarView(text.unicodeScalars.filter { !CharacterSet.newlines.contains($0) })) }
        guard let current = box.text else { return "unreadable" }
        return same(current, words) ? "same" : current.isEmpty ? "empty"
            : same(plain(current), plain(words)) ? "line_break" : "other"
    }
    func ended(_ status: String, _ more: [String: Any] = [:]) -> Delivery {
        let detail: [String: Any] = ["step": step, "method": method, "way": way, "probes": probes,
                                     "controls": controls, "focus": box.focusReport, "box": state(),
                                     "box_length": box.text.map { $0.utf16.count as Any } ?? "unreadable",
                                     "words_length": words.utf16.count]
        return Delivery(status: status, detail: detail.merging(more) { $1 })
    }
    /// Only for a send that certainly has not submitted.
    func stop(_ status: String) -> Stop {
        // Described first, because clearing the box can change it.
        var result = ended(status)
        if same(box.text, placed) {
            box.replace(with: "")
            _ = wait(settle * 2) { same(box.text, "") }
        }
        result.left = !same(box.text, "")
        return Stop(delivery: result)
    }
    // The words may have been sent, so nothing is cleared or tried again.
    func unconfirmed() -> Delivery {
        controls = box.controls
        return ended("unconfirmed", ["working": box.working as Any? ?? "unknown"])
    }

    // `arranged` means that secure entry is on by our doing, in whichever way.
    var secured = false, arranged = false, switched = false
    func letGo() -> Bool {
        let released = !secured || box.secureEntry(false)
        secured = false
        box.dropKeyboard()
        if switched { note(["message": box.switchMessage, "switched_off": box.switchOff()]) }
        switched = false
        arranged = false
        return released
    }
    /// A password box elsewhere holds secure entry too, and could get the keys.
    func free() throws {
        guard letGo() else { throw stop("secure_entry") }
        guard wait(settle * 5 / 3, { !box.secureElsewhere }) else { throw stop("secure_elsewhere") }
    }
    func secure() throws {
        guard box.secureEntry(true) else { throw stop("secure_entry") }
        secured = true
        arranged = true
    }
    /// Secure entry can keep another app from coming forward, so it is off then.
    func forward() throws {
        try free()
        box.bringForward()
    }

    func blocked() -> String? {
        if let obstacle = box.obstacle() { return obstacle }
        guard let current = box.text else { return "no_box" }
        return current.isEmpty ? nil : "draft"
    }
    /// The last checks before every key. Text comes last, so nothing is asked of
    /// Skydive between its answer and the key.
    func check(_ held: () -> Bool = { true }) throws {
        if let obstacle = box.obstacle() { throw stop(obstacle) }
        guard now() < start + prepare else { throw stop("slow") }
        guard arranged || !box.secureElsewhere else { throw stop("secure_elsewhere") }
        guard held() else { throw stop("focus") }
        guard same(box.text, words) else { throw stop("mismatch") }
    }

    /// Whether keys reach the box: "passed", or the first thing that did not happen.
    func probe(_ route: Route, _ held: () -> Bool) throws -> String {
        try check()
        guard let letter = plainLetter(words) else { return "no_letter" }
        let length = words.utf16.count
        func moved(_ location: Int, _ size: Int, _ seconds: TimeInterval) throws -> Bool {
            let came = wait(seconds) { box.selection == NSRange(location: location, length: size) }
            try check()
            return came
        }
        // A letter that is only late then changes the text, which stops the send.
        defer { _ = box.select(NSRange(location: length, length: 0)) }
        note(["select_error": box.select(NSRange(location: letter.at, length: 1))])
        guard try moved(letter.at, 1, settle * 2) else { return "not_selected" }
        if box.focusElsewhere { return "other_focus" }
        guard held() else { return "not_held" }
        guard box.type(letter.text, by: route) else { return "not_sent" }
        guard try moved(letter.at + 1, 0, settle * 7 / 3) else { return "no_letter_came" }
        // A shortcut is never sent where it could reach another app.
        if route == .system { return "passed" }
        guard box.pressSelectAll(), try moved(0, length, settle * 5 / 3) else { return "no_command_came" }
        guard box.pressRight(), try moved(length, 0, settle * 5 / 3) else { return "no_arrow_came" }
        return "passed"
    }

    /// The one Return. After it there is no other technique, whatever is seen.
    func submit(_ route: Route, _ held: () -> Bool = { true }) throws -> Delivery {
        note(["focus_at_return": box.focusReport, "return": route.rawValue])
        try check(held)
        guard box.pressReturn(by: route) else { throw stop("focus") }
        step = "confirm"
        let posted = now()
        note(["posted_ms": Int((posted - start) * 1000)])
        var seen: [String: Any] = [:]
        func after() -> Int { Int((now() - posted) * 1000) }
        let sent = wait(confirm) {
            // Long enough for the key to arrive, and then secure entry is not kept.
            if arranged, now() - posted > settle { _ = letGo() }
            let cleared = same(box.text, ""), working = box.working == true
            if cleared, seen["cleared_ms"] == nil { seen["cleared_ms"] = after() }
            if working, seen["working_ms"] == nil { seen["working_ms"] = after() }
            return cleared && working
        }
        note(seen)
        return sent ? Delivery(status: "ok", detail: ["method": method, "way": way, "probes": probes]) : unconfirmed()
    }

    /// Nil when keys do not reach the box this way.
    func attempt(_ routes: [Route], _ held: () -> Bool = { true }) throws -> Delivery? {
        note(["at_ms": Int((now() - start) * 1000), "focus": box.focusReport])
        for route in routes {
            let result = try probe(route, held)
            note([route.rawValue: result, "caught": box.caught])
            if result == "passed" { return try submit(route, held) }
        }
        return nil
    }
    /// The window server moves the keyboard a moment after an app is active.
    func settled(_ held: () -> Bool) -> Bool {
        guard wait(settle * 5, held) else { return false }
        _ = wait(settle)
        return held()
    }

    func fill() throws {
        // A line break in the text could submit it, so an empty box is filled again only while Skydive is idle.
        func nothingCame() -> Bool { !wait(settle * 8 / 3) { same(box.text, words) } && same(box.text, "") && box.working == false }
        method = "insert"
        box.insert(words)
        guard nothingCame() else { return }
        method = "value"
        box.replace(with: words)
        guard nothingCame() else { return }
        method = "type"
        // A typed line break could submit, so only plain lines are typed.
        let breaks: [Unicode.GeneralCategory] = [.control, .lineSeparator, .paragraphSeparator]
        if words.unicodeScalars.contains(where: { breaks.contains($0.properties.generalCategory) }) {
            throw stop("line_breaks")
        }
        // A keyboard event carries at most 20 UTF-16 units.
        placed = ""
        var rest = words.unicodeScalars[...]
        if !box.focused {
            try forward()
            try secure()
        }
        guard wait(settle * 7, { box.focused }) else { throw stop("focus") }
        while !rest.isEmpty {
            var chunk = ""
            while let next = rest.first, chunk.utf16.count + next.utf16.count <= 20 {
                chunk.unicodeScalars.append(next)
                rest.removeFirst()
            }
            guard now() < start + prepare else { throw stop("slow") }
            guard box.focused, box.type(chunk, by: .process) else { throw stop("focus") }
            placed += chunk
        }
        _ = wait(2) { same(box.text, words) }
    }

    func run() throws -> Delivery {
        if let reason = blocked() { return ended(reason) }
        if box.secureElsewhere { return ended("secure_elsewhere") }
        guard box.secureEntry(true) else { return ended("secure_entry") }
        secured = true
        arranged = true
        if let reason = blocked() { return ended(reason) }
        step = "text"
        try fill()
        if same(box.text, ""), box.working != false { return unconfirmed() }
        guard same(box.text, words) else { throw stop("mismatch") }
        step = "submit"
        controls = box.controls

        way = "as_found"
        try free()
        if let end = try attempt([.process]) { return end }

        way = "reopen"
        note(box.reopen())
        if let end = try attempt([.process]) { return end }

        way = "click"
        try forward()
        try check()
        let click = box.click()
        note(click)
        if click["click"] as? String == "clicked" {
            _ = wait(settle) { box.focused }
            box.restorePointer()
            if let end = try attempt([.process]) { return end }
        }

        for (name, password) in [("our_window", false), ("password", true)] {
            way = name
            try free()
            box.takeKeyboard(password: password)
            arranged = true
            if settled({ box.holdsKeyboard }) {
                // Our own secure entry has to start while our window is active and key.
                if !password {
                    try secure()
                    _ = wait(settle)
                }
                if let end = try attempt([.process, .system], { box.holdsKeyboard }) { return end }
            } else {
                note(["skipped": "not_key"])
            }
        }

        way = "diveswitch"
        try free()
        if box.switchFound {
            switched = true
            arranged = true
            box.switchOn()
            if settled({ box.switchHolds }) {
                if let end = try attempt([.process, .system], { box.switchHolds }) { return end }
            } else {
                note(["skipped": "not_on"])
            }
        } else {
            note(["skipped": "not_open"])
        }

        try free()
        way = "unproven"
        try forward()
        _ = wait(settle) { box.focused }
        if box.focusElsewhere { throw stop("focus") }
        return try submit(.process)
    }

    var result: Delivery
    do { result = try run() } catch { result = (error as! Stop).delivery }
    _ = letGo()
    // Letting go is noted too, after the rest was described.
    result.detail["probes"] = probes
    return result
}

// PROTOTYPE ONLY, remove in phase 2 with everything that calls it: main's
// listener waits 30 seconds, deletes the work folder and drops the detail of a
// sent message, so each send also leaves its result beside that folder.
func saveLastSend(_ result: [String: Any], beside directory: URL) {
    let folder = directory.deletingLastPathComponent()
    let temporary = folder.appendingPathComponent(".last-send-\(getpid())").path
    guard let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) else { return }
    unlink(temporary)
    guard FileManager.default.createFile(atPath: temporary, contents: data, attributes: [.posixPermissions: 0o600]),
          rename(temporary, folder.appendingPathComponent("last-send.json").path) == 0 else {
        unlink(temporary)
        return
    }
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
    private var window: AXUIElement
    private var box: AXUIElement
    private var pad: KeyWindow?
    private var switched = false
    private var pointer: (before: CGPoint, clicked: CGPoint)?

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
        // Set on this one, it holds for every element this process asks.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.6)
        app = AXUIElementCreateApplication(process)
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
        guard let items = session, let working else { return "unknown_state" }
        if working { return "working" }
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

    // The window or something around the box is no other control.
    var focusElsewhere: Bool {
        guard let found = Self.element(app, kAXFocusedUIElementAttribute), !CFEqual(found, window) else { return false }
        return relation(of: found, to: box, in: window) { Self.element($0, kAXParentAttribute) } == "none"
    }

    // Only a name in the form macOS uses, so no text can pass as one.
    private static func systemName(_ name: String?) -> String {
        guard let name else { return "none" }
        return name.range(of: "^AX[A-Za-z]{1,40}$", options: .regularExpression) == nil ? "other" : name
    }

    private static func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(element, &names) == .success ? names as? [String] ?? [] : []
    }

    private static func label(_ element: AXUIElement) -> String? {
        [kAXDescriptionAttribute, kAXTitleAttribute].lazy
            .compactMap { value(element, $0) as? String }.first { !$0.isEmpty }
    }

    var focusReport: [String: Any] {
        func missing(_ element: AXUIElement, _ name: String) -> String {
            var found: CFTypeRef?
            return "error \(AXUIElementCopyAttributeValue(element, name as CFString, &found).rawValue)"
        }
        func flag(_ element: AXUIElement, _ name: String) -> Any {
            Self.value(element, name) as? Bool as Any? ?? missing(element, name)
        }
        func role(_ element: AXUIElement, _ name: String) -> String {
            Self.systemName(Self.value(element, name) as? String)
        }
        func describe(_ element: AXUIElement, _ ours: AXUIElement) -> [String: Any] {
            ["role": role(element, kAXRoleAttribute), "subrole": role(element, kAXSubroleAttribute),
             "focused": flag(element, kAXFocusedAttribute), "main": flag(element, kAXMainAttribute),
             "expected": CFEqual(element, ours)]
        }
        func named(_ name: String, _ ours: AXUIElement) -> Any {
            guard let found = Self.value(app, name), CFGetTypeID(found) == AXUIElementGetTypeID()
            else { return missing(app, name) }
            return describe(found as! AXUIElement, ours)
        }
        return ["front": flag(app, kAXFrontmostAttribute), "secure_entry": IsSecureEventInputEnabled(),
                "box": describe(box, box), "window": describe(window, window),
                "focused_window": named(kAXFocusedWindowAttribute, window),
                "focused_element": named(kAXFocusedUIElementAttribute, box),
                "ours": ["active": NSApp?.isActive ?? false, "key": pad?.isKeyWindow ?? false],
                "keyboard_app": keyboardApp, "may_post": CGPreflightPostEventAccess()]
    }

    // A label is saved only when it is one of these words, never as Skydive gave it.
    private static let knownLabels = [
        "Send", "Submit", "Instructions", "Stop", "Stop Skydive", "Stop and hide composer", "Dismiss", "Close", "Reasoning",
        "Speak to Skydive", "Start Voice", "Stop Voice", "Microphone muted", "Unmute microphone", "Control computer"]

    var controls: [[String: Any]] {
        Self.descendants(window, depth: 10).prefix(200).lazy.compactMap { [box] element -> [String: Any]? in
            let actions = Self.actions(element)
            if actions.isEmpty { return nil }
            let label = Self.label(element)
            return ["role": Self.systemName(Self.value(element, kAXRoleAttribute) as? String),
                    "subrole": Self.systemName(Self.value(element, kAXSubroleAttribute) as? String),
                    "actions": actions.map { Self.systemName($0) },
                    "enabled": Self.value(element, kAXEnabledAttribute) as? Bool as Any? ?? "none",
                    "label": label.map { Self.knownLabels.contains($0) ? $0 : "other" } ?? "none",
                    "box": CFEqual(element, box)]
        }.prefix(40).map { $0 }
    }

    private func activate() {
        guard let running = NSRunningApplication(processIdentifier: process) else { return }
        if NSApp?.isActive == true { NSApp.yieldActivation(to: running) }
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        running.activate()
    }

    func bringForward() {
        activate()
        // Helps the focus request below, but the panel may not need it.
        for _ in 0..<20 where Self.value(app, kAXFrontmostAttribute) as? Bool != true { pause() }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    func reopen() -> [String: Any] {
        guard let running = NSRunningApplication(processIdentifier: process) else { return ["hid": false] }
        func wait(_ seconds: TimeInterval, _ ready: () -> Bool = { false }) {
            let end = ProcessInfo.processInfo.systemUptime + seconds
            while !ready(), ProcessInfo.processInfo.systemUptime < end { pause() }
        }
        func front() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == process }
        var report: [String: Any] = ["was_hidden": running.isHidden, "was_front": front()]
        if !running.isHidden {
            running.hide()
            wait(0.35) { running.isHidden }
        }
        report["hid"] = running.isHidden
        wait(0.1)
        activate()
        wait(0.9, front)
        for _ in 0..<2 where running.isHidden {
            running.unhide()
            wait(0.4) { !running.isHidden }
        }
        wait(0.1)
        report["front"] = front()
        report["shown"] = !running.isHidden
        // It may build its window anew. The text in the box is compared again before anything else.
        var found = Self.locate(app)
        wait(2) { found = found ?? Self.locate(app); return found != nil }
        report["same_box"] = found.map { CFEqual($0.1, box) } ?? false
        if let found { (window, box) = found }
        return report
    }

    var selection: NSRange? {
        guard let found = Self.value(box, kAXSelectedTextRangeAttribute), CFGetTypeID(found) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        return AXValueGetValue(found as! AXValue, .cfRange, &range) ? NSRange(location: range.location, length: range.length) : nil
    }

    func select(_ range: NSRange) -> Int {
        var range = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &range) else { return Int(AXError.failure.rawValue) }
        return Int(AXUIElementSetAttributeValue(box, kAXSelectedTextRangeAttribute as CFString, value).rawValue)
    }

    func insert(_ text: String) {
        AXUIElementSetAttributeValue(box, kAXSelectedTextAttribute as CFString, text as CFString)
    }

    func replace(with text: String) {
        AXUIElementSetAttributeValue(box, kAXValueAttribute as CFString, text as CFString)
    }

    // A key by the system's route goes wherever the keyboard is, so it needs our
    // window or DiveSwitch there. The other goes only to Skydive's process.
    private func press(_ key: Int, _ text: String? = nil, _ flags: CGEventFlags = [], by route: Route = .process) -> Bool {
        let events = [true, false].compactMap { CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: $0) }
        guard events.count == 2 else { return false }
        for event in events {
            // A key held at the Mac must not turn this into a shortcut.
            event.flags = flags
            if let text {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
        }
        guard route == .process || ownWindowIsKey || switchHolds else { return false }
        for event in events {
            if route == .process { event.postToPid(process) } else { event.post(tap: .cghidEventTap) }
        }
        return true
    }

    func type(_ text: String, by route: Route) -> Bool { press(kVK_ANSI_A, text, by: route) }
    func pressSelectAll() -> Bool { press(kVK_ANSI_A, nil, .maskCommand) }
    func pressRight() -> Bool { press(kVK_RightArrow) }
    func pressReturn(by route: Route) -> Bool { press(kVK_Return, by: route) }
    var secureElsewhere: Bool { IsSecureEventInputEnabled() }
    func secureEntry(_ on: Bool) -> Bool { (on ? EnableSecureEventInput() : DisableSecureEventInput()) == noErr }

    func takeKeyboard(password: Bool) {
        let pad = KeyWindow(password: password)
        self.pad = pad
        // macOS can ignore activate() from an app the owner did not click, but
        // Accessibility can bring an app forward, as it does for Skydive.
        NSApp.activate()
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(getpid()),
                                     kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        pad.show()
    }
    func dropKeyboard() {
        pad?.hide()
        pad = nil
    }
    private var ownWindowIsKey: Bool { NSApp.isActive && pad?.ready == true }
    var holdsKeyboard: Bool { ownWindowIsKey && keyboardApp != "other" }
    var caught: Bool { pad?.caught == true }

    // DiveSwitch is the owner's own tool, built and signed ad hoc on this Mac,
    // so only its identifier, its one window and its switch's name can be matched.
    private var diveSwitch: (app: NSRunningApplication, toggle: AXUIElement, window: AXUIElement)? {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "local.diveswitch.helper")
            .filter { !$0.isTerminated }
        guard running.count == 1 else { return nil }
        let app = AXUIElementCreateApplication(running[0].processIdentifier)
        let windows = (Self.value(app, kAXWindowsAttribute) as? [AXUIElement] ?? [])
            .filter { Self.value($0, kAXTitleAttribute) as? String == "DiveSwitch" }
        guard windows.count == 1 else { return nil }
        let toggles = Self.descendants(windows[0], depth: 6).filter {
            Self.label($0) == "Secure keyboard entry for Skydive" && Self.actions($0).contains(kAXPressAction)
        }
        return toggles.count == 1 ? (running[0], toggles[0], windows[0]) : nil
    }
    private static func isOn(_ toggle: AXUIElement) -> Bool? { (value(toggle, kAXValueAttribute) as? NSNumber)?.boolValue }
    var switchFound: Bool { diveSwitch != nil }

    func switchOn() {
        guard let found = diveSwitch, Self.isOn(found.toggle) == false else { return }
        // It turns on only while it is active, and it is not when nobody clicked it.
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(found.app.processIdentifier),
                                     kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        found.app.activate()
        for _ in 0..<20 where !found.app.isActive { pause() }
        guard found.app.isActive, Self.isOn(found.toggle) == false else { return }
        switched = true
        AXUIElementPerformAction(found.toggle, kAXPressAction as CFString)
    }

    var switchHolds: Bool {
        guard switched, let found = diveSwitch else { return false }
        return found.app.isActive && Self.isOn(found.toggle) == true && IsSecureEventInputEnabled()
    }

    func switchOff() -> Bool {
        guard switched else { return true }
        // It can turn itself off just before a press, which then turns it on.
        for _ in 0..<4 {
            guard let found = diveSwitch, Self.isOn(found.toggle) == true else { break }
            AXUIElementPerformAction(found.toggle, kAXPressAction as CFString)
            for _ in 0..<8 where Self.isOn(found.toggle) == true { pause() }
        }
        return diveSwitch.map { Self.isOn($0.toggle) == false } ?? !IsSecureEventInputEnabled()
    }

    private static let switchMessages = [
        "Key missed Skydive", "Click switch again", "Open Skydive first", "Already on elsewhere", "Couldn’t enable input",
        "Focus changed", "Time’s up", "Input not confirmed", "Draft cleared", "Input unavailable", "Type in Skydive",
        "Auto-off on clear", "Timer only", "Paused", "Ready for Skydive", "Set up auto-off →"]
    var switchMessage: String {
        guard let found = diveSwitch else { return "none" }
        return Self.descendants(found.window, depth: 6).lazy.compactMap { Self.value($0, kAXValueAttribute) as? String }
            .first(where: Self.switchMessages.contains) ?? "other"
    }

    /// Whose app macOS says has the keyboard.
    private var keyboardApp: String {
        Self.element(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute).map(owner) ?? "unknown"
    }

    private static func element(_ of: AXUIElement, _ name: String) -> AXUIElement? {
        value(of, name).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    private func owner(_ element: AXUIElement) -> String {
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success else { return "unknown" }
        return owner == getpid() ? "ours" : owner == process ? "skydive" : "other"
    }

    func click() -> [String: Any] {
        guard let place = Self.value(box, kAXPositionAttribute), CFGetTypeID(place) == AXValueGetTypeID()
        else { return ["click": "no_position"] }
        guard let extent = Self.value(box, kAXSizeAttribute), CFGetTypeID(extent) == AXValueGetTypeID()
        else { return ["click": "no_size"] }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(place as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size),
              size.width > 4, size.height > 4 else { return ["click": "zero_size"] }
        // Only the part that its scroll area and window show can be clicked.
        var shown = CGRect(origin: origin, size: size)
        var above = Self.element(box, kAXParentAttribute)
        for _ in 0..<10 {
            guard let element = above else { break }
            if let place = Self.value(element, kAXPositionAttribute), CFGetTypeID(place) == AXValueGetTypeID(),
               let extent = Self.value(element, kAXSizeAttribute), CFGetTypeID(extent) == AXValueGetTypeID() {
                var origin = CGPoint.zero, size = CGSize.zero
                if AXValueGetValue(place as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size) {
                    shown = shown.intersection(CGRect(origin: origin, size: size))
                }
            }
            if CFEqual(element, window) { break }
            above = Self.element(element, kAXParentAttribute)
        }
        guard shown.width > 8, shown.height > 8 else { return ["click": "not_visible"] }
        guard !CGEventSource.buttonState(.combinedSessionState, button: .left) else { return ["click": "button_down"] }
        guard let before = CGEvent(source: nil)?.location else { return ["click": "no_pointer"] }

        // What is on top there must be the box or something in it, not a window over it.
        var report: [String: Any] = [:]
        for (x, y) in [(0.5, 0.5), (0.25, 0.5), (0.75, 0.5), (0.5, 0.25), (0.5, 0.75)] {
            let point = CGPoint(x: shown.minX + shown.width * x, y: shown.minY + shown.height * y)
            var found: AXUIElement?
            let error = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &found)
            guard error == .success, let top = found else {
                report = ["click": "nothing_on_top", "error": Int(error.rawValue)]
                continue
            }
            let seen = relation(of: top, to: box, in: window) { Self.element($0, kAXParentAttribute) }
            report = ["click": "covered", "on_top": [
                "role": Self.systemName(Self.value(top, kAXRoleAttribute) as? String),
                "subrole": Self.systemName(Self.value(top, kAXSubroleAttribute) as? String),
                "app": owner(top), "relation": seen]]
            guard seen == "box" || seen == "inside" else { continue }
            let events = [CGEventType.leftMouseDown, .leftMouseUp].compactMap {
                CGEvent(mouseEventSource: nil, mouseType: $0, mouseCursorPosition: point, mouseButton: .left)
            }
            guard events.count == 2 else { return report.merging(["click": "no_events"]) { $1 } }
            pointer = (before, point)
            for event in events {
                event.flags = []
                event.setIntegerValueField(.mouseEventClickState, value: 1)
                event.post(tap: .cghidEventTap)
            }
            return report.merging(["click": "clicked"]) { $1 }
        }
        return report
    }

    func restorePointer() {
        // Not when the owner has moved it since.
        if let pointer, let now = CGEvent(source: nil)?.location, hypot(now.x - pointer.clicked.x, now.y - pointer.clicked.y) < 3 {
            CGWarpMouseCursorPosition(pointer.before)
        }
        pointer = nil
    }

    // Handles our own window's events too, which a plain run loop would not.
    func pause() {
        let end = Date(timeIntervalSinceNow: 0.05)
        guard NSApp != nil else { return RunLoop.current.run(until: end) }
        while let event = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
    }
}

/// A small window that holds the keyboard the way Terminal does. In it is an
/// empty view, or an empty password field for which macOS turns secure entry
/// on. It keeps nothing, and notes only that a key came.
final class KeyWindow: NSWindow, NSTextFieldDelegate {
    final class Pad: NSView {
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {
            (window as? KeyWindow)?.caught = true
        }
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    private(set) var caught = false
    private let field: NSSecureTextField?

    init(password: Bool) {
        let frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        field = password ? NSSecureTextField(frame: frame) : nil
        super.init(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        field?.delegate = self
        contentView = field ?? Pad(frame: frame)
    }

    /// It is key, and what is in it has the keyboard.
    var ready: Bool {
        guard isKeyWindow else { return false }
        return field.map { $0.currentEditor() != nil && IsSecureEventInputEnabled() } ?? (firstResponder === contentView)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        caught = true
        return true
    }
    func controlTextDidChange(_ note: Notification) { caught = true }

    func show() {
        if let screen = NSScreen.main?.visibleFrame {
            setFrameOrigin(NSPoint(x: screen.maxX - 32, y: screen.minY + 8))
        }
        makeKeyAndOrderFront(nil)
        makeFirstResponder(contentView)
    }

    func hide() {
        makeFirstResponder(nil)
        field?.stringValue = ""
        orderOut(nil)
    }
}
