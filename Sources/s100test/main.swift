import AppKit
import Stream100Kit

// Usage: s100test [seconds] [background]
let secs = CommandLine.arguments.dropFirst().first.flatMap(Double.init) ?? 30
let withBackground = CommandLine.arguments.contains("background")
setvbuf(stdout, nil, _IOLBF, 0)
let device = Device()
var volumes = [0.25, 0.5, 0.75, 1.0]
let colors: [UInt16] = [Panel.rgb565(240, 140, 30), Panel.rgb565(60, 200, 90), Panel.rgb565(60, 140, 240), Panel.rgb565(170, 80, 230)]

func symbol(_ name: String, _ tint: NSColor) -> CGImage? {
    Panel.draw(32, 32, .clear) { _ in
        let cfg = NSImage.SymbolConfiguration(pointSize: 22, weight: .medium).applying(.init(paletteColors: [tint]))
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return }
        let s = min(30 / img.size.width, 30 / img.size.height, 1), w = img.size.width * s, h = img.size.height * s
        img.draw(in: NSRect(x: (32 - w) / 2, y: (32 - h) / 2, width: w, height: h))
    }
}
func paint() {
    device.send(Panel.wake(brightness: 80))
    if withBackground {
        device.send(Panel.background(Panel.draw(480, 272, .black) { c in
            let g = CGGradient(colorsSpace: nil, colors: [NSColor.systemIndigo.cgColor, NSColor.black.cgColor] as CFArray, locations: nil)!
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: 272), end: CGPoint(x: 480, y: 0), options: [])
        }))
    }
    device.send((0..<4).flatMap { Panel.meterColor($0, stops: [colors[$0], colors[$0]]) + Panel.volume($0, volumes[$0], muted: false) + Panel.led($0, 1) })
    let icons = [["speaker.wave.3.fill", "music.note", "mic.fill", "gamecontroller.fill"], ["playpause.fill", "forward.fill", "mic.slash.fill", "star.fill"]]
    let labels = [["System", "Music", "Microphone", "Game"], ["Button 1", "Button 2", "Button 3", "Button 4"]]
    for row in 0..<2 { for s in 0..<4 {
        device.send(Panel.icon(row: row, slot: s, symbol(icons[row][s], .white)))
        device.send(Panel.label(row: row, slot: s, labels[row][s]))
    } }
}
device.onConnection = { on in print(on ? "connected" : "disconnected"); if on { paint() } }
device.onRepaint = { print("gap while sending: repainting"); paint() }
device.onEvent = { e in
    print(e)
    if case let .turn(k, n) = e {
        volumes[k] = max(0, min(1, volumes[k] + Double(n) * 0.01))
        device.send(Panel.volume(k, volumes[k], muted: false))
    }
}
device.start()
var last = 0.0
let t0 = Date()
while Date().timeIntervalSince(t0) < secs {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    let t = Date().timeIntervalSince(t0)
    if device.pending == 0 {   // animated level bars
        device.send((0..<4).flatMap { k -> [UInt8] in let v = 0.5 + 0.45 * sin(t * 3 + Double(k)); return Panel.level(k, v, v * 0.9, v, v) })
    }
    if t - last > 5 { last = t; let s = device.stats; print(String(format: "t=%.0fs sent=%llu ok=%llu failed=%llu gaps=%llu error=0x%08x queue=%d", t, s.sent, s.completed, s.failed, s.gaps, UInt32(bitPattern: s.last_error), device.pending)) }
}
let s = device.stats
print("done: sent=\(s.sent) ok=\(s.completed) failed=\(s.failed)")
device.stop()
