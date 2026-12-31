// The typing half of Firstmate Screen: put the owner's words in Skydive's box
// and submit them once. fm-screen-helper.swift calls it for its send request.
//
// deliver() owns the order of the checks and the three ways to submit:
//   control   Skydive's own send button, or the press action of its text box
//   keyboard  a small window of ours takes the keyboard and secure entry, then
//             one Return goes the way a real key does and lands in Skydive's
//             panel. This is what makes Terminal and DiveSwitch work.
//   click     one click in the box, then one Return to Skydive's process
// It moves to the next way only when the last one certainly submitted nothing:
// there was no such control, no Return was sent, or our own window caught it.
// Anything else that is not seen to work is unconfirmed, and ends. EntryBox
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

/// What came of asking a control to submit.
enum Press { case refused, pressed }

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
    /// The controls in the app's window, without any of its text.
    var controls: [[String: Any]] { get }
    /// Look for a control that submits, then, after the last checks, press it.
    func findControl() -> Bool
    func pressControl() -> Press
    /// Another program has secure entry on. Asked only while ours is off.
    var secureElsewhere: Bool { get }
    func secureEntry(_ on: Bool) -> Bool
    /// Make a small empty window of ours active, and put it away again.
    func takeKeyboard()
    func dropKeyboard()
    /// Our window is active and key, so a Return that misses lands in it.
    var holdsKeyboard: Bool { get }
    /// One Return, sent as the keyboard would. False when none was sent.
    func returnAsKeyboard() -> Bool
    /// Our window received that Return.
    var caughtReturn: Bool { get }
    /// One click inside the box. False when none was sent.
    func click() -> Bool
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
    var way = "none", tried: [String: String] = [:], controls: [[String: Any]] = []
    func ended(_ status: String, left: Bool = false, _ more: [String: Any] = [:]) -> Delivery {
        let detail: [String: Any] = ["step": step, "method": method, "way": way, "tried": tried,
                                     "controls": controls, "focus": box.focusReport,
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

    var secured = false
    func release() {
        if secured { _ = box.secureEntry(false) }
        secured = false
    }
    /// A password box elsewhere holds secure entry too, and could get the keys.
    func secure() -> String? {
        guard wait(0.5, { !box.secureElsewhere }) else { return "secure_elsewhere" }
        secured = box.secureEntry(true)
        return secured ? nil : "secure_entry"
    }
    defer { release() }

    if let reason = blocked() { return ended(reason) }
    if box.secureElsewhere { return ended("secure_elsewhere") }
    // Before secure entry, which can keep another app from coming forward.
    box.bringForward()
    step = "secure"
    if let reason = secure() { return ended(reason) }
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
    step = "submit"
    controls = box.controls

    /// The last checks before every way. Text comes last, so nothing is asked
    /// of Skydive between its answer and the submit.
    func unready(_ keyboard: () -> Bool = { true }) -> String? {
        if let obstacle = box.obstacle() { return obstacle }
        guard now() < limit else { return "slow" }
        guard keyboard() else { return "focus" }
        return same(box.text, words) ? nil : "mismatch"
    }
    func sent() -> Bool { same(box.text, "") && box.working == true }
    func done() -> Delivery { Delivery(status: "ok", detail: ["method": method, "way": way, "tried": tried]) }
    // The words may have been sent, so nothing is cleared or tried again.
    func unconfirmed(_ more: [String: Any] = [:]) -> Delivery {
        step = "confirm"
        return ended("unconfirmed", more.merging(["working": box.working as Any? ?? "unknown"]) { $1 })
    }

    way = "control"
    tried[way] = "none"
    if box.findControl() {
        if let reason = unready() { return stop(reason) }
        tried[way] = "refused"
        if box.pressControl() == .pressed {
            tried[way] = "pressed"
            return wait(confirm, sent) ? done() : unconfirmed()
        }
    }

    // Secure entry has to start while our own window is active and key.
    way = "keyboard"
    release()
    box.takeKeyboard()
    defer { box.dropKeyboard() }
    tried[way] = "not_key"
    if wait(1.5, { box.holdsKeyboard }) {
        if let reason = secure() { return stop(reason) }
        // The window server moves the keyboard a moment after the app is active.
        _ = wait(0.3) { false }
        let atReturn = box.focusReport
        let held = box.holdsKeyboard
        if let reason = unready() { return stop(reason) }
        if held, box.returnAsKeyboard() {
            tried[way] = "sent"
            if wait(confirm, { box.caughtReturn || sent() }), !box.caughtReturn { return done() }
            guard box.caughtReturn else { return unconfirmed(["focus_at_return": atReturn]) }
            tried[way] = "caught"
        }
    }
    box.dropKeyboard()

    way = "click"
    release()
    box.bringForward()
    if let reason = secure() { return stop(reason) }
    tried[way] = "not_needed"
    if !wait(1, { box.focused }) {
        if let reason = unready() { return stop(reason) }
        tried[way] = box.click() ? "clicked" : "no_point"
        let focused = wait(1) { box.focused }
        box.restorePointer()
        guard focused else { return stop("focus") }
    }
    let atReturn = box.focusReport
    if let reason = unready({ box.focused }) { return stop(reason) }
    guard box.pressReturn() else { return stop("focus") }
    return wait(confirm, sent) ? done() : unconfirmed(["focus_at_return": atReturn])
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
    private lazy var pad = KeyWindow()
    private var control: AXUIElement?
    private var pointer: CGPoint?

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
        func flag(_ element: AXUIElement, _ name: String) -> Any { Self.value(element, name) as? Bool as Any? ?? "none" }
        func role(_ element: AXUIElement, _ name: String) -> String {
            Self.systemName(Self.value(element, name) as? String)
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
                "focused_element": named(kAXFocusedUIElementAttribute, box),
                "ours": ["active": NSApp?.isActive ?? false, "key": pad.isKeyWindow],
                "keyboard_app": keyboardApp]
    }

    // A label is saved only when it is one of these words, never as Skydive gave it.
    private static let sendLabels = ["Send", "Submit"]
    private static let knownLabels = sendLabels + [
        "Instructions", "Stop", "Stop Skydive", "Stop and hide composer", "Dismiss", "Close", "Reasoning",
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

    // Skydive's text view has a press action of its own, seen in version
    // 26.1222. That it submits is not proven, so it counts as a possible submit.
    func findControl() -> Bool {
        control = nil
        let buttons = Self.descendants(window, depth: 10).filter {
            Self.value($0, kAXRoleAttribute) as? String == kAXButtonRole
                && Self.label($0).map(Self.sendLabels.contains) == true
        }
        guard buttons.count < 2 else { return false }
        let found = buttons.first ?? box
        guard Self.actions(found).contains(kAXPressAction),
              Self.value(found, kAXEnabledAttribute) as? Bool != false else { return false }
        control = found
        return true
    }

    func pressControl() -> Press {
        guard let control else { return .refused }
        switch AXUIElementPerformAction(control, kAXPressAction as CFString) {
        case .actionUnsupported, .invalidUIElement, .notImplemented, .apiDisabled, .illegalArgument: return .refused
        default: return .pressed
        }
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

    private static func keys(_ key: Int) -> [CGEvent] {
        [true, false].compactMap {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: $0)
            // A key held at the Mac must not turn this into a shortcut.
            event?.flags = []
            return event
        }
    }

    // Events go to Skydive's process, never to whatever is in front.
    private func press(_ key: Int, _ text: String? = nil) -> Bool {
        let events = Self.keys(key)
        guard events.count == 2 else { return false }
        for event in events {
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
    var secureElsewhere: Bool { IsSecureEventInputEnabled() }
    func secureEntry(_ on: Bool) -> Bool { (on ? EnableSecureEventInput() : DisableSecureEventInput()) == noErr }

    func takeKeyboard() {
        // macOS can ignore activate() from an app the owner did not click, but
        // Accessibility can bring an app forward, as it does for Skydive.
        NSApp.activate()
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(getpid()),
                                     kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        pad.show()
    }
    func dropKeyboard() { pad.orderOut(nil) }
    private var ownWindowIsKey: Bool { NSApp.isActive && pad.isKeyWindow && pad.firstResponder === pad.contentView }
    var holdsKeyboard: Bool { ownWindowIsKey && keyboardApp != "other" }
    var caughtReturn: Bool { pad.caught }

    /// Whose app macOS says has the keyboard.
    private var keyboardApp: String {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.6)
        var owner: pid_t = 0
        guard let found = Self.value(system, kAXFocusedApplicationAttribute), CFGetTypeID(found) == AXUIElementGetTypeID(),
              AXUIElementGetPid(found as! AXUIElement, &owner) == .success else { return "unknown" }
        return owner == getpid() ? "ours" : owner == process ? "skydive" : "other"
    }

    func returnAsKeyboard() -> Bool {
        let events = Self.keys(kVK_Return)
        guard events.count == 2, ownWindowIsKey else { return false }
        for event in events { event.post(tap: .cghidEventTap) }
        return true
    }

    func click() -> Bool {
        guard let place = Self.value(box, kAXPositionAttribute), CFGetTypeID(place) == AXValueGetTypeID(),
              let extent = Self.value(box, kAXSizeAttribute), CFGetTypeID(extent) == AXValueGetTypeID(),
              let before = CGEvent(source: nil)?.location,
              !CGEventSource.buttonState(.combinedSessionState, button: .left) else { return false }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(place as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size),
              size.width > 4, size.height > 4 else { return false }
        let point = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        // The element on top at that point must be the box, not a window over it.
        var top: AXUIElement?
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.6)
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &top) == .success,
              let top, CFEqual(top, box) else { return false }
        let events = [CGEventType.leftMouseDown, .leftMouseUp].compactMap {
            CGEvent(mouseEventSource: nil, mouseType: $0, mouseCursorPosition: point, mouseButton: .left)
        }
        guard events.count == 2 else { return false }
        pointer = before
        for event in events {
            event.flags = []
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    func restorePointer() {
        if let pointer { CGWarpMouseCursorPosition(pointer) }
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

/// A small window with an empty view, which holds the keyboard the way
/// Terminal does. It keeps nothing, and notes only a Return this process sent.
final class KeyWindow: NSWindow {
    final class Pad: NSView {
        var caught = false
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == UInt16(kVK_Return),
               event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) { caught = true }
        }
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    var caught: Bool { (contentView as? Pad)?.caught == true }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 24, height: 24), styleMask: .borderless,
                   backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = Pad(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
    }

    func show() {
        if let screen = NSScreen.main?.visibleFrame {
            setFrameOrigin(NSPoint(x: screen.maxX - 32, y: screen.minY + 8))
        }
        makeKeyAndOrderFront(nil)
        makeFirstResponder(contentView)
    }
}
