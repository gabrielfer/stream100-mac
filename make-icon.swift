// Draws the app icon: swift make-icon.swift <folder.iconset>
import AppKit
let dir = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
for (pt, scale) in [16, 32, 128, 256, 512].flatMap({ [($0, 1), ($0, 2)] }) {
    let n = pt * scale, s = CGFloat(n) / 1024
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let t = NSAffineTransform(); t.scale(by: s); t.concat()
    let box = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    NSGradient(starting: NSColor(white: 0.2, alpha: 1), ending: NSColor(white: 0.07, alpha: 1))!.draw(in: box, angle: -90)
    let colors = [NSColor(srgbRed: 0.95, green: 0.55, blue: 0.12, alpha: 1), NSColor(srgbRed: 0.25, green: 0.8, blue: 0.35, alpha: 1), NSColor(srgbRed: 0.24, green: 0.55, blue: 0.95, alpha: 1), NSColor(srgbRed: 0.67, green: 0.32, blue: 0.9, alpha: 1)]
    for (i, h) in [CGFloat(0.55), 0.85, 0.4, 0.7].enumerated() {
        let x = 232 + CGFloat(i) * 154
        NSColor(white: 1, alpha: 0.13).setFill(); NSBezierPath(roundedRect: NSRect(x: x, y: 262, width: 98, height: 500), xRadius: 49, yRadius: 49).fill()
        colors[i].setFill(); NSBezierPath(roundedRect: NSRect(x: x, y: 262, width: 98, height: 500 * h), xRadius: 49, yRadius: 49).fill()
    }
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"))
}
