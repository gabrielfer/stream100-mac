// Draws the app icon, four level bars that end in a knob: swift make-icon.swift <folder.iconset>
import AppKit
let dir = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor { NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1) }
// The shape is drawn on a grid of 200, which fills 824 of the 1024 px, with y pointing down.
let shape = NSBezierPath()
shape.move(to: NSPoint(x: 62, y: 0)); shape.line(to: NSPoint(x: 138, y: 0))
shape.curve(to: NSPoint(x: 200, y: 62), controlPoint1: NSPoint(x: 182, y: 0), controlPoint2: NSPoint(x: 200, y: 18))
shape.line(to: NSPoint(x: 200, y: 138))
shape.curve(to: NSPoint(x: 138, y: 200), controlPoint1: NSPoint(x: 200, y: 182), controlPoint2: NSPoint(x: 182, y: 200))
shape.line(to: NSPoint(x: 62, y: 200))
shape.curve(to: NSPoint(x: 0, y: 138), controlPoint1: NSPoint(x: 18, y: 200), controlPoint2: NSPoint(x: 0, y: 182))
shape.line(to: NSPoint(x: 0, y: 62))
shape.curve(to: NSPoint(x: 62, y: 0), controlPoint1: NSPoint(x: 0, y: 18), controlPoint2: NSPoint(x: 18, y: 0))
shape.close()
let bars = NSBezierPath()
bars.windingRule = .evenOdd
for (i, top) in [CGFloat(86), 48, 109, 67.5].enumerated() {
    let x = 33 + CGFloat(i) * 36
    bars.appendRoundedRect(NSRect(x: x, y: top, width: 26, height: 158 - top), xRadius: 13, yRadius: 13)
    bars.appendOval(in: NSRect(x: x + 6.5, y: top + 6.5, width: 13, height: 13))
}
for (pt, scale) in [16, 32, 128, 256, 512].flatMap({ [($0, 1), ($0, 2)] }) {
    let n = pt * scale, s = CGFloat(n) / 1024
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let t = NSAffineTransform()
    t.scale(by: s); t.translateX(by: 100, yBy: 924); t.scaleX(by: 4.12, yBy: -4.12); t.concat()
    NSGradient(starting: rgb(0x94, 0x68, 0xF7), ending: rgb(0x62, 0x30, 0xD4))!.draw(in: shape, angle: 90)
    NSColor.white.setFill(); bars.fill()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"))
}
