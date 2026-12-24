import AppKit
import CoreGraphics
import Foundation

// Renders a crisp vector macOS app icon into an .iconset directory for iconutil.
guard CommandLine.arguments.count == 2 else {
    fputs("usage: make-icon <out.iconset>\n", stderr)
    exit(2)
}
let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func render(size: Int) -> Data {
    let s = CGFloat(size)
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                        bytesPerRow: size * 4, space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS squircle background (80% inset with rounded corners)
    let pad = s * 0.09
    let box = CGRect(x: pad, y: pad, width: s - 2 * pad, height: s - 2 * pad)
    let radius = box.width * 0.225
    let bgPath = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()
    let grad = CGGradient(colorsSpace: cs, colors: [
        CGColor(red: 0.07, green: 0.11, blue: 0.20, alpha: 1.0),
        CGColor(red: 0.04, green: 0.06, blue: 0.12, alpha: 1.0),
    ] as CFArray, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])

    // Subtle radial emerald/cyan glow behind the ultrawide display
    let glow = CGGradient(colorsSpace: cs, colors: [
        CGColor(red: 0.12, green: 0.85, blue: 0.72, alpha: 0.34),
        CGColor(red: 0.10, green: 0.50, blue: 0.95, alpha: 0.0),
    ] as CFArray, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(glow,
        startCenter: CGPoint(x: s * 0.5, y: s * 0.56), startRadius: 0,
        endCenter: CGPoint(x: s * 0.5, y: s * 0.56), endRadius: s * 0.42, options: [])
    ctx.restoreGState()

    // Subtle inner rim highlight
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
    ctx.setLineWidth(max(1, s * 0.012))
    ctx.strokePath()

    // Ultrawide monitor bezel
    let mw = s * 0.62, mh = s * 0.30
    let mx = (s - mw) / 2, my = s * 0.44
    let monitor = CGRect(x: mx, y: my, width: mw, height: mh)
    let mPath = CGPath(roundedRect: monitor, cornerWidth: s * 0.035, cornerHeight: s * 0.035, transform: nil)
    ctx.saveGState()
    ctx.addPath(mPath)
    ctx.clip()
    let screenGrad = CGGradient(colorsSpace: cs, colors: [
        CGColor(red: 0.10, green: 0.88, blue: 0.72, alpha: 1.0),
        CGColor(red: 0.16, green: 0.52, blue: 0.98, alpha: 1.0),
    ] as CFArray, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(screenGrad, start: CGPoint(x: mx, y: my + mh), end: CGPoint(x: mx + mw, y: my), options: [])
    ctx.restoreGState()

    ctx.addPath(mPath)
    ctx.setStrokeColor(CGColor(red: 0.92, green: 0.97, blue: 1.0, alpha: 0.92))
    ctx.setLineWidth(max(1, s * 0.022))
    ctx.strokePath()

    // Monitor stand
    ctx.setFillColor(CGColor(red: 0.85, green: 0.92, blue: 0.98, alpha: 0.88))
    let stem = CGRect(x: s * 0.47, y: s * 0.34, width: s * 0.06, height: s * 0.09)
    ctx.fill(stem)
    let base = CGPath(roundedRect: CGRect(x: s * 0.37, y: s * 0.31, width: s * 0.26, height: s * 0.036),
                      cornerWidth: s * 0.018, cornerHeight: s * 0.018, transform: nil)
    ctx.addPath(base); ctx.fillPath()

    // Relay lightning / chevron inside the screen
    let bolt = CGMutablePath()
    bolt.move(to: CGPoint(x: s * 0.53, y: my + mh * 0.82))
    bolt.addLine(to: CGPoint(x: s * 0.43, y: my + mh * 0.48))
    bolt.addLine(to: CGPoint(x: s * 0.50, y: my + mh * 0.48))
    bolt.addLine(to: CGPoint(x: s * 0.47, y: my + mh * 0.18))
    bolt.addLine(to: CGPoint(x: s * 0.57, y: my + mh * 0.52))
    bolt.addLine(to: CGPoint(x: s * 0.50, y: my + mh * 0.52))
    bolt.closeSubpath()
    ctx.addPath(bolt)
    ctx.setFillColor(CGColor(red: 0.05, green: 0.09, blue: 0.16, alpha: 0.92))
    ctx.fillPath()

    let img = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: img)
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
] {
    try render(size: px).write(to: outDir.appendingPathComponent(name))
}
