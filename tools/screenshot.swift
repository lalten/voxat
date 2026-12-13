// Screenshots the Voxat main window (works while it's in the background).
// Usage: swift tools/screenshot.swift out.png [--menu]
// --menu captures the menu bar panel instead (open it first: open voxat://menu).
import CoreGraphics
import Foundation

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "voxat.png"
let menu = CommandLine.arguments.contains("--menu")
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
guard let win = windows.first(where: {
          ($0["kCGWindowOwnerName"] as? String) == "Voxat" && (menu ? ($0["kCGWindowLayer"] as? Int ?? 0) > 0
                                                                     : ($0["kCGWindowLayer"] as? Int) == 0)
      }),
      let id = win["kCGWindowNumber"] as? Int else {
    print("No Voxat window on screen. Open it with: open build/Voxat.app"); exit(1)
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
p.arguments = ["-x", "-l", "\(id)", out]
try! p.run(); p.waitUntilExit()
print("wrote", out)
