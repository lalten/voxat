import AppKit

/// The menu bar mark: the app icon's line, jagged noise on the left that resolves into a clean wave.
/// Every state is a variation of that one line, so the icon always reads as Voxat:
///
/// - off:      a flat line (no signal)
/// - starting: the wave, faded
/// - ready:    the wave, monochrome and still (on, but no app is listening)
/// - live:     the wave in mint, flowing, its height following your voice (an app is listening)
/// - raw:      the whole line jagged (bypass: apps get the unprocessed mic); mint when live
/// - badge:    a small orange warning triangle cut into the top-right corner
///
/// Self-contained (AppKit only) so tools/render-status-icons.swift can render a preview sheet.
struct StatusGlyph: Equatable {
    enum Shape: Equatable { case flat, wave, raw }

    var shape: Shape = .wave
    var live = false          // mint + flowing
    var faded = false         // starting up
    var badge = false         // something needs attention
    var phase: CGFloat = 0    // 0..1, scrolls the wave while live
    var level: CGFloat = 0    // 0..1 voice level, swells the wave while live

    static let size = NSSize(width: 24, height: 16)

    func image(accessibility: String) -> NSImage {
        let glyph = self
        let image = NSImage(size: Self.size, flipped: false) { rect in
            glyph.draw(in: rect)
            return true
        }
        // Monochrome states are templates, so macOS tints them like every other menu bar icon.
        image.isTemplate = !live && !badge
        image.accessibilityDescription = accessibility
        return image
    }

    /// Mint on a dark menu bar; a deeper teal on a light one, where pale mint would wash out.
    static func liveColor() -> NSColor {
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark ? NSColor(srgbRed: 0.36, green: 0.95, blue: 0.80, alpha: 1)
                    : NSColor(srgbRed: 0.00, green: 0.58, blue: 0.48, alpha: 1)
    }

    func draw(in rect: NSRect) {
        // textColor is fully opaque (labelColor is 85%), so the mark matches its menu bar neighbours.
        let ink: NSColor = live ? Self.liveColor() : .textColor
        // Leave the badge its own corner instead of drawing it over the wave.
        var lineRect = rect
        if badge { lineRect.size.width -= Self.badgeSide + 0.5 }
        let ctx = NSGraphicsContext.current?.cgContext
        // Fade the line as one shape (per-segment alpha would darken where round caps overlap).
        ctx?.saveGState()
        ctx?.setAlpha(faded ? 0.4 : 1)
        ctx?.beginTransparencyLayer(auxiliaryInfo: nil)
        drawLine(in: lineRect, color: ink)
        ctx?.endTransparencyLayer()
        ctx?.restoreGState()
        if badge { drawBadge(in: rect) }
    }

    // MARK: Line

    private func drawLine(in rect: NSRect, color: NSColor) {
        let inset: CGFloat = 1.5
        let x0 = rect.minX + inset, x1 = rect.maxX - inset
        let mid = rect.midY
        let maxAmp = rect.height / 2 - 1.6

        // Height: a calm resting wave, swelling with the voice when live.
        let amp: CGFloat
        switch shape {
        case .flat: amp = 0
        case .wave, .raw: amp = live ? 0.5 + 0.5 * min(1, max(0, level)) : 0.72
        }

        let samples = 96
        var points: [NSPoint] = []
        var widths: [CGFloat] = []
        for i in 0...samples {
            let t = CGFloat(i) / CGFloat(samples)
            // 0 = noise, 1 = clean wave. The raw shape is noise all the way across.
            let clean: CGFloat = shape == .raw ? 0 : smoothstep(0.24, 0.52, t)
            let envelope = pow(sin(.pi * t), 0.55)       // ends settle on the centre line
            let noise = jag(t) * 0.7
            let wave = sin(2 * .pi * (1.15 * t - phase) + 0.9)
            let y = ((1 - clean) * noise + clean * wave) * envelope * amp * maxAmp
            points.append(NSPoint(x: x0 + (x1 - x0) * t, y: mid + y))
            // Thin and nervous where it's noise, confident where it's clean (like the app icon).
            widths.append(shape == .flat ? 1.5 : 1.2 + 0.75 * clean)
        }

        // One filled outline (offset left/right by half the local width) instead of many short
        // strokes: no seams or doubled antialiasing where segments meet.
        var left: [NSPoint] = [], right: [NSPoint] = []
        for i in 0...samples {
            let a = points[max(0, i - 1)], b = points[min(samples, i + 1)]
            var nx = -(b.y - a.y), ny = b.x - a.x
            let len = max(0.0001, (nx * nx + ny * ny).squareRoot())
            nx /= len; ny /= len
            let h = widths[i] / 2
            left.append(NSPoint(x: points[i].x + nx * h, y: points[i].y + ny * h))
            right.append(NSPoint(x: points[i].x - nx * h, y: points[i].y - ny * h))
        }
        let outline = NSBezierPath()
        outline.move(to: left[0])
        left.dropFirst().forEach { outline.line(to: $0) }
        right.reversed().forEach { outline.line(to: $0) }
        outline.close()
        outline.windingRule = .nonZero
        color.setFill()
        outline.fill()
        // Round caps at both ends (filled separately so their winding can't punch holes).
        for (p, w) in [(points[0], widths[0]), (points[samples], widths[samples])] {
            NSBezierPath(ovalIn: NSRect(x: p.x - w / 2, y: p.y - w / 2, width: w, height: w)).fill()
        }
    }

    /// Fixed zig-zag noise in -1...1: crisp, irregular spikes like the app icon's left half.
    /// Vertices every 1/24 of the width land exactly on samples (96 / 24 = 4), so peaks stay sharp.
    private static let spikes: [CGFloat] = [0, 0.55, -0.85, 0.35, -0.5, 1.0, -0.7, 0.8, -0.95, 0.45, -0.3, 0.9, -0.6,
                                            0.7, -1.0, 0.5, -0.45, 0.95, -0.75, 0.3, -0.6, 0.85, -0.4, 0.6, 0]
    private func jag(_ t: CGFloat) -> CGFloat {
        let f = t * 24
        let i = min(23, Int(f)), frac = f - CGFloat(i)
        return Self.spikes[i] * (1 - frac) + Self.spikes[i + 1] * frac
    }

    private func smoothstep(_ e0: CGFloat, _ e1: CGFloat, _ x: CGFloat) -> CGFloat {
        let t = min(1, max(0, (x - e0) / (e1 - e0)))
        return t * t * (3 - 2 * t)
    }

    // MARK: Badge

    /// A small warning triangle in the top-right corner, with a gap cut into the line behind it.
    static let badgeSide: CGFloat = 8

    private func drawBadge(in rect: NSRect) {
        let side = Self.badgeSide
        let h = side * 0.88
        let origin = NSPoint(x: rect.maxX - side, y: rect.midY - h / 2 + 0.5)
        func triangle(grow: CGFloat) -> NSBezierPath {
            let p = NSBezierPath()
            p.move(to: NSPoint(x: origin.x - grow, y: origin.y - grow * 0.6))
            p.line(to: NSPoint(x: origin.x + side + grow, y: origin.y - grow * 0.6))
            p.line(to: NSPoint(x: origin.x + side / 2, y: origin.y + h + grow))
            p.close()
            p.lineJoinStyle = .round
            return p
        }
        // Knock out the line around the badge so it reads as a separate mark.
        if let ctx = NSGraphicsContext.current {
            ctx.saveGraphicsState()
            ctx.compositingOperation = .clear
            let gap = triangle(grow: 1.6)
            gap.lineWidth = 1.6
            gap.fill(); gap.stroke()
            ctx.restoreGraphicsState()
        }
        let tri = triangle(grow: 0)
        NSColor.systemOrange.setFill()
        NSColor.systemOrange.setStroke()
        tri.lineWidth = 1.2
        tri.fill(); tri.stroke()

        // The "!": a short bar and a dot, knocked out of the triangle.
        NSGraphicsContext.current?.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .clear
        let cx = origin.x + side / 2
        NSBezierPath(roundedRect: NSRect(x: cx - 0.6, y: origin.y + 2.6, width: 1.2, height: 2.9),
                     xRadius: 0.6, yRadius: 0.6).fill()
        NSBezierPath(ovalIn: NSRect(x: cx - 0.65, y: origin.y + 0.9, width: 1.3, height: 1.3)).fill()
        NSGraphicsContext.current?.restoreGraphicsState()
    }
}
