// Firstmate Screen: the one program that holds macOS Screen Recording for
// bin/fm-screen.sh, which builds it, installs it and is its only caller.
//
// Usage (through LaunchServices only): <request> <directory>
//   check               report the Screen Recording grant; never prompts
//   request-access      ask macOS for the grant; may prompt
//   displays            one PNG of each awake, active display
//   displays-and-skydive  the same, plus one PNG per display holding only
//                       Skydive's windows, taken at the same moment
// The requests are fixed words. The directory must already exist, belong to
// this user, be private and be empty; result.json is written there last.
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

func finish(_ directory: URL, _ result: [String: Any]) -> Never {
    if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
        try? data.write(to: directory.appendingPathComponent("result.json"), options: .atomic)
    }
    exit(result["status"] as? String == "ok" ? 0 : 1)
}

func privateEmptyDirectory(_ path: String) -> URL? {
    var info = stat()
    guard path.hasPrefix("/"), lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
          info.st_uid == getuid(), info.st_mode & 0o077 == 0,
          (try? FileManager.default.contentsOfDirectory(atPath: path))?.isEmpty == true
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
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    if session == nil || session?["CGSSessionScreenIsLocked"] as? Bool == true {
        throw Refused(reason: "locked")
    }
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

umask(0o077)
let arguments = CommandLine.arguments
guard arguments.count == 3,
      ["check", "request-access", "displays", "displays-and-skydive"].contains(arguments[1]),
      let directory = privateEmptyDirectory(arguments[2]) else { exit(2) }
let request = arguments[1]

let responsible = responsibleProcess()
let own = responsible.map { $0 == getpid() }
if own == false { finish(directory, ["status": "not_responsible"]) }

// ScreenCaptureKit needs a window-server connection, which this opens.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// Exit before the caller's 30-second timeout; never linger past it.
DispatchQueue.main.asyncAfter(deadline: .now() + 25) { exit(3) }

Task { @MainActor in
    let granted = CGPreflightScreenCaptureAccess()
    var report: [String: Any] = ["granted": granted, "own_permission": own as Any? ?? "unknown"]
    if request == "check" {
        report["status"] = "ok"
    } else if request == "request-access" {
        report["granted"] = granted || CGRequestScreenCaptureAccess()
        report["status"] = "ok"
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
