// Screenshots the Denoise main window (works while it's in the background).
// Usage: swift tools/screenshot.swift out.png
import CoreGraphics
import Foundation

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "denoise.png"
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
guard let win = windows.first(where: { ($0["kCGWindowOwnerName"] as? String) == "Denoise" && ($0["kCGWindowLayer"] as? Int) == 0 }),
      let id = win["kCGWindowNumber"] as? Int else {
    print("No Denoise window on screen. Open it with: open build/Denoise.app"); exit(1)
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
p.arguments = ["-x", "-l", "\(id)", out]
try! p.run(); p.waitUntilExit()
print("wrote", out)
