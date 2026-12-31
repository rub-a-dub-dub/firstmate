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
    /// In front, with the keyboard going to this box.
    var focused: Bool { get }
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
    func stop(_ status: String) -> Delivery {
        if same(box.text, placed) {
            box.replace(with: "")
            _ = wait(0.6) { same(box.text, "") }
        }
        return Delivery(status: status, left: !same(box.text, ""))
    }

    func blocked() -> String? {
        if let obstacle = box.obstacle() { return obstacle }
        guard let current = box.text else { return "no_box" }
        return current.isEmpty ? nil : "draft"
    }

    if let reason = blocked() { return Delivery(status: reason) }
    box.bringForward()
    guard wait(2, { box.focused }) else { return Delivery(status: "focus") }
    // Coming forward can take a moment, in which the owner may have acted.
    if let reason = blocked() { return Delivery(status: reason) }

    var secure = false
    defer { if secure { _ = box.secureEntry(false) } }
    box.insert(words)
    if !wait(0.8, { same(box.text, words) }), same(box.text, "") {
        box.replace(with: words)
        if !wait(0.8, { same(box.text, words) }), same(box.text, "") {
            // A typed line break could submit, so only plain lines are typed.
            let breaks: [Unicode.GeneralCategory] = [.control, .lineSeparator, .paragraphSeparator]
            if words.unicodeScalars.contains(where: { breaks.contains($0.properties.generalCategory) }) {
                return stop("line_breaks")
            }
            secure = box.secureEntry(true)
            guard secure else { return stop("secure_entry") }
            // A keyboard event carries at most 20 UTF-16 units.
            placed = ""
            var rest = words.unicodeScalars[...]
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
    if let obstacle = box.obstacle() { return stop(obstacle) }
    guard now() < limit else { return stop("slow") }
    guard box.focused else { return stop("focus") }
    // Last, so nothing is asked of Skydive between this answer and Return.
    guard same(box.text, words) else { return stop("mismatch") }
    guard box.pressReturn() else { return stop("focus") }
    // From here the words may have been sent, so nothing is cleared or retried.
    let started = wait(confirm) { same(box.text, "") && box.working == true }
    return Delivery(status: started ? "ok" : "unconfirmed")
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

    private init?(_ process: pid_t) {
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

    private func isElement(_ name: String, _ expected: AXUIElement) -> Bool {
        Self.value(app, name).map { CFEqual($0, expected) } ?? false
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

    var focused: Bool {
        Self.value(app, kAXFrontmostAttribute) as? Bool == true
            && isElement(kAXFocusedWindowAttribute, window)
            && isElement(kAXFocusedUIElementAttribute, box)
    }

    func bringForward() {
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: process)?.activate()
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
