import AppKit
let modeFile = CommandLine.arguments[1]
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
func win(_ l:Int,_ r:NSRect)->NSWindow { let w=NSWindow(contentRect:r,styleMask:.borderless,backing:.buffered,defer:false); w.level=NSWindow.Level(rawValue:l); w.ignoresMouseEvents=true; w.alphaValue=0.01; w.backgroundColor = .gray; return w }
let s = NSScreen.screens[0].frame
let ctl = win(104, NSRect(x:40,y:300,width:509,height:116))
let over = win(106, s)
ctl.orderFrontRegardless()
Timer.scheduledTimer(withTimeInterval:0.1,repeats:true){ _ in
  let m = ((try? String(contentsOfFile:modeFile, encoding:.utf8)) ?? "idle").trimmingCharacters(in:.whitespacesAndNewlines)
  if m == "quit" { exit(0) }
  let h: CGFloat = m == "work" ? 199 : 116
  if ctl.frame.height != h { ctl.setFrame(NSRect(x:40,y:300,width:509,height:h),display:true) }
  // "unclear": overlay stays up over an idle-height box
  if m == "idle" { over.orderOut(nil) } else if !over.isVisible { over.orderFrontRegardless() }
}
app.run()
