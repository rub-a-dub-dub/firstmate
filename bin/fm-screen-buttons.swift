// The Done and Question window of Firstmate Screen, for one Skydive job.
// fm-screen-helper.swift runs it for its buttons request.
//
// bin/fm_skydive_typing.py starts it before a job is sent, still hidden, so it
// is known then whether Skydive can be told about it. The Skydive watch
// (bin/fm-skydive.py) shows it once the job is sent. They share one private
// directory, which belongs to that job alone:
//   show    made by the watch to show the window, and touched while it watches
//   click   made here for a click: "done" or "question". The watch takes it away
// The window ends when the directory is removed. It also ends, and removes the
// directory, when show is no longer touched, so a crash cannot leave it on screen.
//
// A click is only that file. Nothing here types, presses or reads anything.
// The window never takes the keyboard, which Skydive's box needs for a send.
import AppKit

/// Whether anyone still wants the window. Counted in uptime, so a sleeping Mac is not a crash.
struct Lease {
    static let hidden: TimeInterval = 180, shown: TimeInterval = 60
    private var beat: Date?, since: TimeInterval

    init(now: TimeInterval) { since = now }

    /// `beat` is when show was last touched, or nil before it exists.
    mutating func expired(beat: Date?, now: TimeInterval) -> Bool {
        if beat != self.beat { (self.beat, since) = (beat, now) }
        return now - since > (beat == nil ? Self.hidden : Self.shown)
    }
}

/// Where the window goes: the corner of `area` farthest from `others`, top right if there are none.
func corner(_ size: CGSize, in area: CGRect, avoiding others: [CGRect]) -> CGPoint {
    let room = area.insetBy(dx: 16, dy: 16)
    let left = room.minX, right = room.maxX - size.width, top = room.maxY - size.height, bottom = room.minY
    func gap(_ point: CGPoint) -> CGFloat {
        let frame = CGRect(origin: point, size: size)
        return others.map { other in
            hypot(max(0, other.minX - frame.maxX, frame.minX - other.maxX),
                  max(0, other.minY - frame.maxY, frame.minY - other.maxY))
        }.min() ?? 0
    }
    let corners = [(right, top), (left, top), (right, bottom), (left, bottom)].map { CGPoint(x: $0.0, y: $0.1) }
    return corners.dropFirst().reduce(corners[0]) { gap($1) > gap($0) ? $1 : $0 }
}

final class ButtonsPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class JobButton: NSButton {
    // The window never has the keyboard, so its first click must already count.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor final class JobButtons: NSObject {
    let panel: ButtonsPanel
    private let directory: URL
    private let note = NSTextField(labelWithString: "")
    private var lease = Lease(now: ProcessInfo.processInfo.systemUptime)
    private static let size = CGSize(width: 320, height: 104)

    /// Nil when there is no display to show it on.
    init?(_ directory: URL) {
        guard !NSScreen.screens.isEmpty else { return nil }
        self.directory = directory
        panel = ButtonsPanel(contentRect: CGRect(origin: .zero, size: Self.size),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.title = "Firstmate"
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        for (index, title) in ["Done", "Question"].enumerated() {
            let button = JobButton(title: title, target: self, action: #selector(clicked))
            button.bezelStyle = .regularSquare
            button.font = .systemFont(ofSize: 20, weight: .semibold)
            button.refusesFirstResponder = true
            button.identifier = NSUserInterfaceItemIdentifier(title.lowercased())
            button.frame = CGRect(x: 12 + index * 152, y: 32, width: 144, height: 60)
            panel.contentView?.addSubview(button)
        }
        note.frame = CGRect(x: 12, y: 8, width: 296, height: 18)
        note.alignment = .center
        note.textColor = .secondaryLabelColor
        panel.contentView?.addSubview(note)
    }

    @objc func clicked(_ button: NSButton) {
        guard let name = button.identifier?.rawValue else { return }
        // A newer click replaces one that the watch has not taken yet.
        let told = (try? Data(name.utf8).write(to: directory.appendingPathComponent("click"), options: .atomic)) != nil
        note.stringValue = told ? "\(button.title) clicked. Firstmate will look." : ""
    }

    /// One look at the directory. False when the window is no longer wanted.
    func step() -> Bool {
        let show = directory.appendingPathComponent("show").path
        guard FileManager.default.fileExists(atPath: directory.path) else { return false }
        let beat = (try? FileManager.default.attributesOfItem(atPath: show))?[.modificationDate] as? Date
        if lease.expired(beat: beat, now: ProcessInfo.processInfo.systemUptime) {
            try? FileManager.default.removeItem(at: directory)
            return false
        }
        if beat != nil { place() }
        return true
    }

    private func place() {
        let others = Self.skydiveFrames()
        // A button must not move while Skydive goes to click it, unless Skydive's own panel covers it.
        if panel.isVisible, !others.contains(where: { $0.intersects(panel.frame) }) { return }
        let screens = NSScreen.screens
        guard let screen = screens.first(where: { screen in others.contains { $0.intersects(screen.frame) } })
                ?? screens.first else { return }
        panel.setFrameOrigin(corner(panel.frame.size, in: screen.visibleFrame, avoiding: others))
        // Not makeKeyAndOrderFront, and no activation: the keyboard stays where it is.
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// Skydive's windows, without those that cover a whole display. Their frames need no permission.
    private static func skydiveFrames() -> [CGRect] {
        let processes = NSRunningApplication.runningApplications(withBundleIdentifier: SkydiveBox.bundle)
            .map(\.processIdentifier)
        let screens = NSScreen.screens.map(\.frame)
        guard let primary = screens.first, !processes.isEmpty,
              let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        return list.compactMap { item in
            guard let owner = item[kCGWindowOwnerPID as String] as? pid_t, processes.contains(owner),
                  let raw = item[kCGWindowBounds as String] as? NSDictionary,
                  var frame = CGRect(dictionaryRepresentation: raw as CFDictionary) else { return nil }
            // Window lists count down from the top of the first display, and AppKit counts up.
            frame.origin.y = primary.maxY - frame.maxY
            return screens.contains { frame.contains($0) } ? nil : frame
        }
    }
}
