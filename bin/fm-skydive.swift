// Emit only process presence and geometry. Never access names or capture pixels.
import AppKit
import CoreGraphics

let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive")
if apps.isEmpty {
    print("null")
    exit(0)
}
guard apps.count == 1,
      let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
        as? [[String: Any]] else { exit(1) }

func bounds(_ rect: CGRect) -> [CGFloat] {
    [rect.minX, rect.minY, rect.width, rect.height]
}

var displays = [CGDirectDisplayID](repeating: 0, count: 32)
var count: UInt32 = 0
guard CGGetActiveDisplayList(UInt32(displays.count), &displays, &count) == .success,
      count > 0 else { exit(1) }
let screens = displays.prefix(Int(count)).map { bounds(CGDisplayBounds($0)) }
var windows: [[CGFloat]] = []
for item in list {
    guard item[kCGWindowOwnerPID as String] as? pid_t == apps[0].processIdentifier,
          let layer = item[kCGWindowLayer as String] as? Int,
          let raw = item[kCGWindowBounds as String] as? NSDictionary,
          let rect = CGRect(dictionaryRepresentation: raw as CFDictionary) else { continue }
    windows.append([CGFloat(layer)] + bounds(rect))
}
let sample = try JSONSerialization.data(withJSONObject: [screens, windows])
FileHandle.standardOutput.write(sample)
