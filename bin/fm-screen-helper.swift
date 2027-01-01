// Firstmate Screen: the one program that holds macOS Screen Recording and
// Accessibility for Firstmate. bin/fm-screen.sh builds it, installs it and asks
// it for pictures; bin/fm_skydive_typing.py asks it to type into Skydive or
// press its Continue button.
//
// Usage (through LaunchServices only): <request> <directory>
//   check               report both grants; never prompts
//   request-access      ask macOS for Screen Recording; may prompt
//   request-accessibility  ask macOS for Accessibility; may prompt
//   displays            one PNG of each awake, active display
//   displays-and-skydive  the same, plus one PNG per display holding only
//                       Skydive's windows, taken at the same moment
//   send                type the directory's one file, named text, into
//                       Skydive and press Return once; the file is removed
//                       before anything is typed, so no text is used twice.
//                       Another file, named line, may hold what to add to the
//                       end of that text unless Skydive is already working
//   replace             the same, but first clear text that is already in the
//                       box if it matches the salted hash in the directory's
//                       file named agreed; other text is left alone
//   continue            press Continue once if Skydive says it is paused for
//                       usage; the directory's one file, named once, is removed
//                       just before the press, so no request is used twice
//   buttons             get the Done and Question window ready, still hidden,
//                       and stay for it (fm-screen-buttons.swift)
// When text that is not ours stops a send, result.json holds it as "found" for
// the caller, which deletes that file at once.
// The requests are fixed words. The directory must already exist, belong to
// this user, be private and otherwise be empty; result.json is written last.
// It refuses to act when macOS holds another program responsible for it, so a
// terminal's own grant is never borrowed. It never wakes or unlocks the Mac.
import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

let skydive = "com.openai.sky.dive"
// Skydive's glass boxes hold light or dark text; mid gray should suit both.
// Global because ScreenCaptureKit does not retain it.
let backdrop = CGColor(gray: 0.45, alpha: 1)

struct Refused: Error { let reason: String }

func answer(_ directory: URL, _ result: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
        try? data.write(to: directory.appendingPathComponent("result.json"), options: .atomic)
    }
}

func finish(_ directory: URL, _ result: [String: Any]) -> Never {
    answer(directory, result)
    exit(result["status"] as? String == "ok" ? 0 : 1)
}

func privateDirectory(_ path: String, holding names: [String], maybe extra: String? = nil) -> URL? {
    var info = stat()
    guard path.hasPrefix("/"), lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
          info.st_uid == getuid(), info.st_mode & 0o077 == 0,
          (try? FileManager.default.contentsOfDirectory(atPath: path))?.filter({ $0 != extra }).sorted() == names
    else { return nil }
    return URL(fileURLWithPath: path, isDirectory: true)
}

// The process macOS checks permissions against. The lookup is not public API,
// so its absence is reported as unknown instead of guessed.
func responsibleProcess() -> pid_t? {
    typealias Lookup = @convention(c) (pid_t) -> pid_t
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2),
                             "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(symbol, to: Lookup.self)(getpid())
}

func awakeDisplays() throws -> [CGDirectDisplayID] {
    if screenLocked() { throw Refused(reason: "locked") }
    var count: UInt32 = 0
    var displays = [CGDirectDisplayID](repeating: 0, count: 32)
    guard CGGetActiveDisplayList(32, &displays, &count) == .success else {
        throw Refused(reason: "capture_failed")
    }
    let awake = displays.prefix(Int(count)).filter { CGDisplayIsAsleep($0) == 0 }
    if awake.isEmpty { throw Refused(reason: "asleep") }
    return Array(awake)
}

func picture(_ filter: SCContentFilter, to file: URL) async throws {
    let configuration = SCStreamConfiguration()
    configuration.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
    configuration.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
    configuration.showsCursor = false
    configuration.backgroundColor = backdrop
    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    guard let output = CGImageDestinationCreateWithURL(
        file as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw Refused(reason: "capture_failed")
    }
    CGImageDestinationAddImage(output, image, nil)
    guard CGImageDestinationFinalize(output) else { throw Refused(reason: "capture_failed") }
}

func capture(into directory: URL, withSkydive: Bool) async throws -> [[String: String]] {
    let awake = try awakeDisplays()
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let windows = content.windows.filter { $0.owningApplication?.bundleIdentifier == skydive }
    let apps = content.applications.filter { $0.bundleIdentifier == skydive }
    // Left to right, so "Display 1" is the leftmost.
    let displays = content.displays.filter { awake.contains($0.displayID) }
        .sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }
    if displays.isEmpty { throw Refused(reason: "capture_failed") }
    var results: [[String: String]] = []
    try await withThrowingTaskGroup(of: Void.self) { group in
        for (index, display) in displays.enumerated() {
            let name = "display-\(index + 1).png"
            var entry = ["screen": name]
            let whole = SCContentFilter(display: display, excludingWindows: [])
            group.addTask { try await picture(whole, to: directory.appendingPathComponent(name)) }
            if withSkydive, windows.contains(where: { $0.frame.intersects(display.frame) }) {
                let only = "skydive-\(index + 1).png"
                entry["skydive"] = only
                let filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
                group.addTask { try await picture(filter, to: directory.appendingPathComponent(only)) }
            }
            results.append(entry)
        }
        try await group.waitForAll()
    }
    // The screen may have locked while the pictures were being taken.
    _ = try awakeDisplays()
    return results
}

@MainActor func attempt(from directory: URL, _ act: () -> Delivery) -> Delivery {
    // One at a time, even if an earlier caller has gone away.
    let lock = open(directory.deletingLastPathComponent().appendingPathComponent("lock").path,
                    O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { return Delivery(status: "busy") }
    guard AXIsProcessTrusted() else { return Delivery(status: "accessibility") }
    if screenLocked() { return Delivery(status: "locked") }
    return act()
}

@MainActor func send(from directory: URL, replacing: Bool) -> Delivery {
    var agreed: Agreed?
    if replacing {
        agreed = (try? Data(contentsOf: directory.appendingPathComponent("agreed")))
            .flatMap { try? JSONDecoder().decode(Agreed.self, from: $0) }
        if agreed == nil { return Delivery(status: "no_text") }
    }
    let file = directory.appendingPathComponent("text")
    guard let words = try? String(contentsOf: file, encoding: .utf8), !words.isEmpty,
          unlink(file.path) == 0 else { return Delivery(status: "no_text") }
    let line = directory.appendingPathComponent("line")
    let ending = try? String(contentsOf: line, encoding: .utf8)
    if ending == nil, FileManager.default.fileExists(atPath: line.path) { return Delivery(status: "no_text") }
    let (box, reason) = SkydiveBox.find()
    guard let box else { return Delivery(status: reason) }
    return deliver(words, adding: ending ?? "", to: box, replacing: agreed)
}

@MainActor func pressContinue(from directory: URL) -> Delivery {
    let (panel, reason) = SkydiveBox.find()
    guard let panel else {
        return Delivery(status: reason, detail: reason == "no_box" ? ["panel": SkydiveBox.outline()] : [:])
    }
    return resume(panel, claim: { unlink(directory.appendingPathComponent("once").path) == 0 })
}

umask(0o077)
let arguments = CommandLine.arguments
// Each request, with the files its directory must hold.
let requests = ["check": [], "request-access": [], "request-accessibility": [], "displays": [],
                "displays-and-skydive": [], "send": ["text"], "replace": ["agreed", "text"], "continue": ["once"],
                "buttons": []]
guard arguments.count == 3, let files = requests[arguments[1]],
      let directory = privateDirectory(arguments[2], holding: files, maybe: files.contains("text") ? "line" : nil)
else { exit(2) }
let request = arguments[1]

let responsible = responsibleProcess()
let own = responsible.map { $0 == getpid() }
if own == false { finish(directory, ["status": "not_responsible"]) }

// ScreenCaptureKit needs a window-server connection, which this opens.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// Exit before the caller's 30-second timeout; never linger past it. Not on the
// main queue, which a send keeps busy. The window instead ends with its job.
if request != "buttons" { DispatchQueue.global().asyncAfter(deadline: .now() + 25) { exit(3) } }

Task { @MainActor in
    if request == "buttons" {
        guard let buttons = JobButtons(directory) else { finish(directory, ["status": "no_display"]) }
        answer(directory, ["status": "ok"])
        while buttons.step() { try? await Task.sleep(nanoseconds: 500_000_000) }
        exit(0)
    }
    let granted = CGPreflightScreenCaptureAccess()
    var report: [String: Any] = ["granted": granted, "accessibility": AXIsProcessTrusted(),
                                 "own_permission": own as Any? ?? "unknown"]
    if request == "check" {
        report["status"] = "ok"
    } else if request == "request-access" {
        report["granted"] = granted || CGRequestScreenCaptureAccess()
        report["status"] = "ok"
    } else if request == "request-accessibility" {
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        report["accessibility"] = AXIsProcessTrustedWithOptions(prompt)
        report["status"] = "ok"
    } else if ["send", "replace", "continue"].contains(request) {
        let delivery = attempt(from: directory) {
            request == "continue" ? pressContinue(from: directory)
                : send(from: directory, replacing: request == "replace")
        }
        report["status"] = delivery.status
        report["left"] = delivery.left
        report["detail"] = delivery.detail
        report["found"] = delivery.found
    } else if !granted {
        // Asking ScreenCaptureKit for anything here would prompt.
        report["status"] = "permission"
    } else {
        do {
            report["displays"] = try await capture(into: directory, withSkydive: request == "displays-and-skydive")
            report["status"] = "ok"
        } catch let refusal as Refused {
            report["status"] = refusal.reason
        } catch {
            report["status"] = "capture_failed"
        }
    }
    finish(directory, report)
}
app.run()
