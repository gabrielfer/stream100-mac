import AppKit
import XCTest
@testable import Stream100Kit

/// What is sent to the screen. A wrong byte here shows as garbage on the device, or as a blank screen.
final class PanelTests: XCTestCase {
    /// Pixels as the panel takes them: 4 bits of alpha and RGB565, or 0 when transparent.
    private func randomPixels(_ n: Int, _ seed: UInt64) -> [UInt32] {
        var s = seed
        func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s }
        var out: [UInt32] = []
        while out.count < n {
            let alpha = UInt32(next() % 16), v = alpha == 0 ? 0 : alpha << 16 | UInt32(next() & 0xffff)
            out += [UInt32](repeating: v, count: Int(next() % 40) + 1)   // runs shorter and longer than the 15 that fit in one byte
        }
        return Array(out.prefix(n))
    }
    func testImagesSurviveCompression() {
        for (w, h) in [(32, 32), (110, 16)] { for seed in 1...30 as ClosedRange<UInt64> {
            let px = randomPixels(w * h, seed), e = Panel.element(0x35, 1, 2, px, w)
            XCTAssertEqual(Panel.decode(e, width: w), px, "\(w)×\(h), seed \(seed)")
        } }
    }
    func testImageHeader() {
        let e = Panel.icon(row: 1, slot: 3, nil)
        XCTAssertEqual(Array(e[0..<3]), [0x35, 1, 3])
        XCTAssertEqual(Int(e[3]) | Int(e[4]) << 8, e.count - 5, "the size in the header must match what follows")
        XCTAssertEqual(Panel.decode(e, width: 32), [UInt32](repeating: 0, count: 32 * 32), "no image = transparent")
    }
    func testIconKeepsColorAndPosition() {
        let img = Panel.draw(32, 32, .clear) { c in c.setFillColor(NSColor.red.cgColor); c.fill(CGRect(x: 0, y: 16, width: 16, height: 16)) }   // top left
        let px = Panel.decode(Panel.icon(row: 0, slot: 0, img), width: 32)
        XCTAssertEqual(px[2 * 32 + 2] >> 16, 15); XCTAssertEqual(px[20 * 32 + 20], 0)
        XCTAssertGreaterThan(px[2 * 32 + 2] >> 11 & 31, 25, "red stays red")
    }
    func testLabelsAlwaysFit() {
        for text in ["", "System", "Discord", "ação", "A very long application name that never fits", "日本語", "🎧 Music", "100%"] {
            let e = Panel.label(row: 0, slot: 1, text), px = Panel.decode(e, width: 110)
            XCTAssertEqual(px.count, 110 * 16, text)
            XCTAssertEqual(px.contains { $0 != 0 }, !text.isEmpty, "\"\(text)\" should be visible")
        }
    }
    func testLabelIsCentered() {
        let px = Panel.decode(Panel.label(row: 0, slot: 0, "System"), width: 110)
        let used = (0..<110).filter { x in (0..<16).contains { px[$0 * 110 + x] != 0 } }
        XCTAssertEqual(Double(used.first! + used.last!) / 2, 54.5, accuracy: 3)
    }
    func testVolume() {
        XCTAssertEqual(Panel.volume(2, 0, muted: false), [0x41, 2, 0, 0, 0, 0, 0x41, 0x82, 0, 0, 0, 0])
        XCTAssertEqual(Panel.volume(0, 1, muted: true), [0x41, 0x60, 255, 255, 255, 255, 0x41, 0xe0, 255, 255, 255, 255])
        XCTAssertEqual(Panel.volume(1, 7, muted: false), Panel.volume(1, 1, muted: false)); XCTAssertEqual(Panel.volume(1, -3, muted: false), Panel.volume(1, 0, muted: false))
    }
    func testLevelNeverPassesItsPeak() {
        for (l, p) in [(0.0, 0.0), (0.9, 0.2), (0.2, 0.9), (5, -1)] {
            let m = Panel.level(3, l, l, p, p)
            XCTAssertEqual(m.count, 12); XCTAssertEqual([m[1], m[7]], [3, 0x83])
            XCTAssertLessThanOrEqual(m[2], m[4]); XCTAssertLessThanOrEqual(m[4], 0x73)
        }
    }
    func testBrightnessStaysInRange() {
        XCTAssertEqual([-5, 0, 3, 100, 400].map { Panel.brightness($0).last! }, [0, 0, 3, 100, 100])
    }
    func testWakesUpDark() {
        let m = Panel.wake(brightness: 3), light = m.firstIndex(of: Panel.brightness(3))!
        let drawn = m.firstIndex { $0.starts(with: Panel.layout()) }!
        XCTAssertLessThan(light, drawn, "brightness goes first, or the screen flashes at full power")
        XCTAssertFalse(m.contains { $0.isEmpty })
    }
    func testBackgroundCoversEveryPixelOnce() {
        XCTAssertEqual(Set(Panel.phase.map { $0.1 * 8 + $0.0 }), Set(0..<32))
        let img = Panel.draw(480, 272, .black) { c in
            for i in 0..<8 { c.setFillColor(NSColor(srgbRed: Double(i & 1), green: Double(i >> 1 & 1), blue: Double(i >> 2), alpha: 1).cgColor); c.fill(CGRect(x: i * 60, y: 0, width: 60, height: 272)) }
        }
        let m = Panel.background(img); XCTAssertEqual(m.count, 32)
        let start = Panel.layout(custom: true).count + 7   // the palette of the first message
        let palette = (0..<256).map { UInt16(m[0][start + $0 * 2]) | UInt16(m[0][start + $0 * 2 + 1]) << 8 }
        let sent = Panel.pixels(img, 480, 272, .black)
        for (t, msg) in m.enumerated() {
            let data = Array(msg.suffix(60 * 68)), off = Panel.phase[t]
            for y in stride(from: 0, to: 68, by: 7) { for x in 0..<60 {
                XCTAssertEqual(palette[Int(data[y * 60 + x])], sent[(y * 4 + off.1) * 480 + x * 8 + off.0])
            } }
        }
    }
    func testPaletteFitsManyColors() {
        let px = (0..<5000).map { UInt16(truncatingIfNeeded: $0 &* 2654435761 >> 7) }
        let (palette, map) = Panel.quantize(px)
        XCTAssertEqual(palette.count, 256); XCTAssertEqual(Set(map.keys), Set(px), "every color needs a place in the palette")
    }
}

/// The reports the device sends when something is turned or pressed.
final class DeviceTests: XCTestCase {
    private var events: [ControlEvent] = []
    private let device = Device()
    override func setUp() { events = []; device.onEvent = { [unowned self] in events.append($0) } }
    private func report(keys: UInt8 = 0, _ knobs: [Int16] = [0, 0, 0, 0]) -> [UInt8] {
        [1, keys, 0] + knobs.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
    }
    func testFirstReportIsOnlyTheStartingPoint() {
        device.decode(report(keys: 0xff, [900, 1, 2, 3])); XCTAssertEqual(events, [])
    }
    func testTurning() {
        device.decode(report([10, 0, 0, 0])); device.decode(report([14, 0, 0, -3]))
        XCTAssertEqual(events, [.turn(knob: 0, steps: 4), .turn(knob: 3, steps: -3)])
    }
    func testCounterWrapsAround() {
        let top = Int16.max, bottom = Int16.min
        device.decode(report([top, bottom, 0, 0])); device.decode(report([bottom + 1, top - 1, 0, 0]))
        XCTAssertEqual(events, [.turn(knob: 0, steps: 2), .turn(knob: 1, steps: -2)], "past the limit it goes on, instead of jumping 65,536 counts")
    }
    func testPressing() {
        device.decode(report()); device.decode(report(keys: 0x01)); device.decode(report(keys: 0x81)); device.decode(report())
        XCTAssertEqual(events, [.knob(0, down: true), .button(3, down: true), .knob(0, down: false), .button(3, down: false)])
    }
    func testShortReportIsIgnored() {
        device.decode(report()); device.decode([1, 0xff]); XCTAssertEqual(events, [])
    }
}
