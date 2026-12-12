// Renders the Denoise app icon at any size. Usage: render-icon <size> <out.png>
import AppKit
import CoreGraphics

let size = CGFloat(Double(CommandLine.arguments[1])!)
let out = URL(fileURLWithPath: CommandLine.arguments[2])
let s = size / 1024  // design grid is 1024

let cs = CGColorSpace(name: CGColorSpace.displayP3)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.scaleBy(x: s, y: s)
func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(colorSpace: cs, components: [r, g, b, a])! }

// macOS icon grid: 824pt squircle centered, with drop shadow.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let squircle = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: c(0, 0, 0, 0.35))
ctx.addPath(squircle); ctx.setFillColor(c(0.07, 0.08, 0.16)); ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(squircle); ctx.clip()
// Graphite base, lit from the top.
let bg = CGGradient(colorsSpace: cs, colors: [c(0.17, 0.18, 0.21), c(0.09, 0.10, 0.12), c(0.05, 0.055, 0.07)] as CFArray,
                    locations: [0, 0.5, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
// Mint bloom under the clean half.
let glow = CGGradient(colorsSpace: cs, colors: [c(0.30, 0.95, 0.78, 0.22), c(0.30, 0.95, 0.78, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 660, y: 500), startRadius: 0,
                       endCenter: CGPoint(x: 660, y: 500), endRadius: 400, options: [])
// Faint baseline.
ctx.setStrokeColor(c(1, 1, 1, 0.05)); ctx.setLineWidth(3)
ctx.move(to: CGPoint(x: 190, y: 512)); ctx.addLine(to: CGPoint(x: 834, y: 512)); ctx.strokePath()

// One continuous line: noisy on the left, settling into a clean wave on the right.
let x0: CGFloat = 196, x1: CGFloat = 828, midY: CGFloat = 512
func smoothstep(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat { let t = max(0, min(1, (x - a) / (b - a))); return t * t * (3 - 2 * t) }
var rng: UInt64 = 0x2545F4914F6CDD1D
func rnd() -> CGFloat { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return CGFloat(Double(rng >> 11) / Double(1 << 53)) * 2 - 1 }
let knots = (0..<200).map { _ in rnd() }
func valueNoise(_ u: CGFloat) -> CGFloat {           // smooth-ish noise, u in knot units
    let i = Int(u), f = u - CGFloat(i)
    let a = knots[i % knots.count], b = knots[(i + 1) % knots.count]
    let t = f * f * (3 - 2 * f)
    return a + (b - a) * t
}
// Sample the line: noise is sharp per-sample jitter that dies out toward the middle.
var pts: [(CGPoint, CGFloat)] = []   // point, noisiness
var x = x0
var i = 0
while x <= x1 {
    let t = (x - x0) / (x1 - x0)
    let env = pow(sin(.pi * t), 0.7)
    let wave = 175 * env * sin(t * .pi * 5.0)
    let noisiness = 1 - smoothstep(0.12, 0.36, t)
    // Spikes on a 9pt grid, linearly interpolated so the fade-out stays smooth.
    let g = (x - x0) / 9, gi = Int(g), gf = g - CGFloat(gi)
    func spike(_ k: Int) -> CGFloat { (k % 2 == 0 ? 1 : -1) * (0.35 + 0.65 * abs(knots[k % knots.count])) * 120 }
    let jitter = spike(gi) + (spike(gi + 1) - spike(gi)) * gf
    let y = midY + wave * (1 - 0.6 * noisiness) + jitter * env * noisiness
    pts.append((CGPoint(x: x, y: y), noisiness))
    x += 1.5
    i += 1
}
func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
func strokeSegments(widthScale: CGFloat) {
    for k in 1..<pts.count {
        let (p0, n0) = pts[k - 1], (p1, _) = pts[k]
        ctx.setLineWidth(lerp(24, 7, n0) * widthScale)
        ctx.move(to: p0); ctx.addLine(to: p1); ctx.strokePath()
    }
}
ctx.setLineCap(.round); ctx.setLineJoin(.round)

// Glow (faded out toward the noisy side).
ctx.beginTransparencyLayer(auxiliaryInfo: nil)
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 38, color: c(0.30, 1.0, 0.80, 0.6))
ctx.setStrokeColor(c(0.35, 1, 0.82))
strokeSegments(widthScale: 1)
ctx.restoreGState()
ctx.setBlendMode(.destinationIn)
let fade = CGGradient(colorsSpace: cs, colors: [c(0, 0, 0, 0), c(0, 0, 0, 0), c(0, 0, 0, 1)] as CFArray, locations: [0, 0.3, 0.62])!
ctx.drawLinearGradient(fade, start: CGPoint(x: x0, y: 0), end: CGPoint(x: x1, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
ctx.endTransparencyLayer()

// The line itself, colored grey -> mint along x.
ctx.beginTransparencyLayer(auxiliaryInfo: nil)
ctx.setStrokeColor(c(1, 1, 1))
strokeSegments(widthScale: 1)
ctx.setBlendMode(.sourceIn)
let waveGrad = CGGradient(colorsSpace: cs,
                          colors: [c(0.40, 0.42, 0.48), c(0.52, 0.56, 0.62), c(0.35, 0.92, 0.80), c(0.58, 1.0, 0.87)] as CFArray,
                          locations: [0, 0.22, 0.5, 1])!
ctx.drawLinearGradient(waveGrad, start: CGPoint(x: x0, y: 0), end: CGPoint(x: x1, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
ctx.endTransparencyLayer()

// Top sheen + inner edge highlight.
let sheen = CGGradient(colorsSpace: cs, colors: [c(1, 1, 1, 0.07), c(1, 1, 1, 0)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 600), options: [])
ctx.restoreGState()

ctx.addPath(CGPath(roundedRect: body.insetBy(dx: 2, dy: 2), cornerWidth: 183, cornerHeight: 183, transform: nil))
ctx.setStrokeColor(c(1, 1, 1, 0.10)); ctx.setLineWidth(3); ctx.strokePath()

let img = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: img)
try! rep.representation(using: .png, properties: [:])!.write(to: out)
