// The typing half of Firstmate Screen: put the owner's words in Skydive's box
// and press Return once. fm-screen-helper.swift calls it for its send request.
//
// deliver() owns the order of the checks and never repeats a Return. EntryBox
// is everything it needs from an app, so tests drive it without Skydive or an
// Accessibility grant. SkydiveBox is the real one.
//
// Skydive's own names for its window, box and menu items are matched exactly.
// An update that renames one makes a send refuse; the "Stop Voice" item is the
// exception, because only its presence says that voice is on.
import AppKit
import ApplicationServices
import Carbon
import Security

protocol EntryBox: AnyObject {
    /// A reason not to type now, such as "working", or nil.
    func obstacle() -> String?
    var working: Bool? { get }
    var text: String? { get }
    /// The keyboard goes to this box, so a Return would too.
    var focused: Bool { get }
    /// Roles and flags that explain `focused`. Never a title, a label or a value.
    var focusReport: [String: Any] { get }
    func bringForward()
    /// Put the text in without the keyboard, first as an insertion, then as a value.
    func insert(_ text: String)
    func replace(with text: String)
    func type(_ text: String) -> Bool
    func pressReturn() -> Bool
    func secureEntry(_ on: Bool) -> Bool
    func pause()
}

struct Delivery: Equatable {
    var status: String
    /// Text may still be in the box after a send that stopped before Return.
    var left = false
    /// Where it stopped and what the box looked like then, without any text.
    var detail: [String: Any] = [:]

    static func == (one: Delivery, other: Delivery) -> Bool {
        one.status == other.status && one.left == other.left
    }
}

// String equality treats composed and decomposed letters as the same.
func same(_ one: String?, _ other: String) -> Bool {
    one.map { Array($0.utf16) == Array(other.utf16) } ?? false
}

func deliver(_ words: String, to box: EntryBox, prepare: TimeInterval = 12, confirm: TimeInterval = 8) -> Delivery {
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
    var placed = words
    var step = "start", method = "none"
    func ended(_ status: String, left: Bool = false, _ more: [String: Any] = [:]) -> Delivery {
        let detail: [String: Any] = ["step": step, "method": method, "focus": box.focusReport,
                                     "box_length": box.text.map { $0.utf16.count as Any } ?? "unreadable",
                                     "words_length": words.utf16.count]
        return Delivery(status: status, left: left, detail: detail.merging(more) { $1 })
    }
    func stop(_ status: String) -> Delivery {
        // Described first, because clearing the box can change it.
        var result = ended(status)
        if same(box.text, placed) {
            box.replace(with: "")
            _ = wait(0.6) { same(box.text, "") }
        }
        result.left = !same(box.text, "")
        return result
    }

    /// Asks once more, because the first request can come before the app is in front.
    func focus() -> Bool {
        if wait(1, { box.focused }) { return true }
        box.bringForward()
        return wait(1) { box.focused }
    }

    func blocked() -> String? {
        if let obstacle = box.obstacle() { return obstacle }
        guard let current = box.text else { return "no_box" }
        return current.isEmpty ? nil : "draft"
    }

    if let reason = blocked() { return ended(reason) }
    // Before secure entry, which can keep another app from coming forward.
    box.bringForward()
    step = "secure"
    guard box.secureEntry(true) else { return ended("secure_entry") }
    defer { _ = box.secureEntry(false) }
    // Coming forward can take a moment, in which the owner may have acted.
    step = "front"
    if let reason = blocked() { return ended(reason) }

    // Neither of the first two ways needs the keyboard, so focus is not asked about yet.
    step = "text"
    method = "insert"
    box.insert(words)
    if !wait(0.8, { same(box.text, words) }), same(box.text, "") {
        method = "value"
        box.replace(with: words)
        if !wait(0.8, { same(box.text, words) }), same(box.text, "") {
            method = "type"
            // A typed line break could submit, so only plain lines are typed.
            let breaks: [Unicode.GeneralCategory] = [.control, .lineSeparator, .paragraphSeparator]
            if words.unicodeScalars.contains(where: { breaks.contains($0.properties.generalCategory) }) {
                return stop("line_breaks")
            }
            // A keyboard event carries at most 20 UTF-16 units.
            placed = ""
            var rest = words.unicodeScalars[...]
            guard focus() else { return stop("focus") }
            while !rest.isEmpty {
                var chunk = ""
                while let next = rest.first, chunk.utf16.count + next.utf16.count <= 20 {
                    chunk.unicodeScalars.append(next)
                    rest.removeFirst()
                }
                guard now() < limit else { return stop("slow") }
                guard box.focused, box.type(chunk) else { return stop("focus") }
                placed += chunk
            }
            _ = wait(2) { same(box.text, words) }
        }
    }

    guard same(box.text, words) else { return stop("mismatch") }
    step = "return"
    guard focus() else { return stop("focus") }
    if let obstacle = box.obstacle() { return stop(obstacle) }
    guard now() < limit else { return stop("slow") }
    let atReturn = box.focusReport
    guard box.focused else { return stop("focus") }
    // Last, so nothing is asked of Skydive between this answer and Return.
    guard same(box.text, words) else { return stop("mismatch") }
    guard box.pressReturn() else { return stop("focus") }
    // From here the words may have been sent, so nothing is cleared or retried.
    step = "confirm"
    if wait(confirm, { same(box.text, "") && box.working == true }) { return Delivery(status: "ok") }
    return ended("unconfirmed", ["focus_at_return": atReturn, "working": box.working as Any? ?? "unknown"])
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
        AXUIElementSetMessagingTimeout(app, 0.6)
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

    func bringForward() {
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: process)?.activate()
        // Helps the focus request below, but the panel may not need it.
        for _ in 0..<20 where Self.value(app, kAXFrontmostAttribute) as? Bool != true { pause() }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    func insert(_ text: String) {
        AXUIElementSetAttributeValue(box, kAXSelectedTextAttribute as CFString, text as CFString)
    }

    func replace(with text: String) {
        AXUIElementSetAttributeValue(box, kAXValueAttribute as CFString, text as CFString)
    }

    // Events go to Skydive's process, never to whatever is in front.
    private func press(_ key: Int, _ text: String? = nil) -> Bool {
        let events = [true, false].compactMap {
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: $0)
        }
        guard events.count == 2 else { return false }
        for event in events {
            // A key held at the Mac must not turn this into a shortcut.
            event.flags = []
            if let text {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event.postToPid(process)
        }
        return true
    }

    func type(_ text: String) -> Bool { press(kVK_ANSI_A, text) }
    func pressReturn() -> Bool { press(kVK_Return) }
    func secureEntry(_ on: Bool) -> Bool { (on ? EnableSecureEventInput() : DisableSecureEventInput()) == noErr }
    func pause() { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05)) }
}
