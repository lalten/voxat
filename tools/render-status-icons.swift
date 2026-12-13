// Renders every menu bar icon state on dark and light menu bars, at 8x and at real size.
// Usage: swiftc app/Sources/Voxat/StatusGlyph.swift tools/render-status-icons.swift -o /tmp/ri && /tmp/ri out.png
import AppKit

@main enum RenderStatusIcons {
    static func main() {
        let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "status-icons.png"
        let states: [(String, StatusGlyph)] = [
            ("Off", StatusGlyph(shape: .flat)),
            ("Starting", StatusGlyph(shape: .wave, faded: true)),
            ("Ready", StatusGlyph(shape: .wave)),
            ("Live · quiet", StatusGlyph(shape: .wave, live: true, phase: 0.1, level: 0.05)),
            ("Live · talking", StatusGlyph(shape: .wave, live: true, phase: 0.35, level: 0.9)),
            ("Bypass", StatusGlyph(shape: .raw)),
            ("Bypass · live", StatusGlyph(shape: .raw, live: true, level: 0.6)),
            ("Ready + warning", StatusGlyph(shape: .wave, badge: true)),
            ("Live + warning", StatusGlyph(shape: .wave, live: true, badge: true, level: 0.5)),
            ("Off + warning", StatusGlyph(shape: .flat, badge: true)),
        ]
        let big: CGFloat = 8, gs = StatusGlyph.size
        let cellW = gs.width * big + 40, rowH = gs.height * big + 70
        let W = cellW * CGFloat(states.count), H = rowH * 2
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W), pixelsHigh: Int(H), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for (row, (appearance, bg)) in [(NSAppearance.Name.darkAqua, NSColor(white: 0.13, alpha: 1)),
                                         (.aqua, NSColor(white: 0.93, alpha: 1))].enumerated() {
            let y0 = H - rowH * CGFloat(row + 1)
            bg.setFill(); NSRect(x: 0, y: y0, width: W, height: rowH).fill()
            NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
                for (i, (name, g)) in states.enumerated() {
                    let x = cellW * CGFloat(i) + 20
                    // big
                    let ctx = NSGraphicsContext.current!.cgContext
                    ctx.saveGState()
                    ctx.translateBy(x: x, y: y0 + 46); ctx.scaleBy(x: big, y: big)
                    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                    g.draw(in: NSRect(origin: .zero, size: gs))
                    ctx.endTransparencyLayer()
                    ctx.restoreGState()
                    // real size (2x pixels)
                    ctx.saveGState()
                    ctx.translateBy(x: x, y: y0 + 12); ctx.scaleBy(x: 2, y: 2)
                    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                    g.draw(in: NSRect(origin: .zero, size: gs))
                    ctx.endTransparencyLayer()
                    ctx.restoreGState()
                    (name as NSString).draw(at: NSPoint(x: x + 60, y: y0 + 16), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor])
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
        print("wrote", out)
    }
}
