import AppKit

/// Screen commands for the Stream 100 (480×272). The native elements have fixed positions in the firmware:
/// row 0 = knobs, row 1 = buttons; 4 columns.
public enum Panel {
    public static let width = 480, height = 272

    static func le(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
    public static func rgb565(_ r: Int, _ g: Int, _ b: Int) -> UInt16 {
        let red = (r >> 3) << 11, green = (g >> 2) << 5, blue = b >> 3
        return UInt16(red | green | blue)
    }

    /// Messages that wake the panel after connecting.
    public static func wake(brightness: Int, meterStyle: Int = 4) -> [[UInt8]] {
        var reset: [UInt8] = [0x14, 0x12, 0, 0, 0, 0]
        for c in 0..<4 { reset += [0x30, UInt8(c), 0] }
        reset += [0x32] + [UInt8](repeating: 0, count: 25)
        reset += [0x38] + [UInt8](repeating: 0, count: 15)
        for c in 0..<4 {
            for bank in [UInt8(c), 0x80 | UInt8(c)] {
                reset += [0x34, bank] + [UInt8](repeating: 0, count: 7)
                reset += [0x40, bank, 0, 0, 0, 0, 0x41, bank, 0, 0xc0, 0, 0xc0]
            }
        }
        var out: [[UInt8]] = [
            [0x10, 0x01, 0x0a, 0, 0, 0, 0xf4, 0x65, 0x36, 0x20, 0x51, 0x01] + [UInt8](repeating: 0, count: 12) + [0x11, 0],
            reset, self.brightness(brightness), [0x14], [0x14], [0x14],   // brightness first, so it does not light up at full power
        ]
        out += [[UInt8]](repeating: [0x00], count: 24)   // lets the panel settle
        out.append(layout() + meters(style: meterStyle))
        out.append(self.brightness(brightness))
        return out
    }
    public static func brightness(_ v: Int) -> [UInt8] { [0x31, 1, 0, UInt8(max(0, min(100, v)))] }
    public static func led(_ button: Int, _ state: Int) -> [UInt8] { [0x30, UInt8(button), UInt8(state)] }
    /// `custom`: uses the background we send instead of the factory one.
    /// `lines`: color (ARGB) of the button separators, without the colored line in the middle (style 1). Without it, the factory style 4.
    public static func layout(custom: Bool = false, lines: UInt32? = nil) -> [UInt8] {
        let c: UInt32 = lines ?? 0xffffffff
        var m: [UInt8] = [0x38, 0, custom ? 0xff : 0]
        m += [UInt8](repeating: 0xff, count: 8)
        m.append(lines == nil ? 4 : 1)
        for i in 0..<4 { m.append(UInt8(c >> UInt32(i * 8) & 0xff)) }
        return m
    }
    public static func meters(style: Int) -> [UInt8] {
        let companion: UInt8 = style == 2 ? 2 : 1
        let one: [UInt8] = [0x80 | UInt8(style), companion, 7, 7, 0, 0x64]
        return [0x32, 0] + one + one + one + one
    }
    /// Bar colors of one channel; `stops` goes from bottom to top (up to 16).
    public static func meterColor(_ ch: Int, stops: [UInt16], clip: UInt16 = 0xf800, cap: UInt16 = 0xffff, back: UInt16 = 0x2104) -> [UInt8] {
        let s = Array(stops.prefix(16))
        func bank(_ id: UInt8, _ colors: [UInt16], _ stops: [UInt16]) -> [UInt8] {
            var m: [UInt8] = [0x34, id]
            for c in colors { m += le(c) }
            m.append(UInt8(stops.count))
            for c in stops { m += le(c) }
            return m
        }
        return bank(UInt8(ch), [back, clip, cap], s) + bank(0x80 | UInt8(ch), [0x2104, 0xf800, 0xffff], [0x8410, 0x8410])
    }
    public static func volume(_ ch: Int, _ v: Double, muted: Bool) -> [UInt8] {
        let level: Double = max(0, min(1, v)) * 65535
        let raw = le(UInt16(level)), id: UInt8 = (muted ? 0x60 : 0) | UInt8(ch)
        let front: [UInt8] = [0x41, id], back: [UInt8] = [0x41, 0x80 | id]
        return front + raw + raw + back + raw + raw
    }
    /// Levels 0...1 (current and peak, left and right).
    public static func level(_ ch: Int, _ l: Double, _ r: Double, _ pl: Double, _ pr: Double) -> [UInt8] {
        func q(_ x: Double) -> UInt8 { UInt8(max(0, min(1, x)) * 0x73) }
        let v: [UInt8] = [q(l), q(r), max(q(l), q(pl)), max(q(r), q(pr))]
        let front: [UInt8] = [0x40, UInt8(ch)], back: [UInt8] = [0x40, 0x80 | UInt8(ch)]
        return front + v + back + v
    }

    // ---- images ----
    public static func icon(row: Int, slot: Int, _ image: CGImage?) -> [UInt8] {
        element(0x35, row, slot, image, 32, 32)
    }
    public static func label(row: Int, slot: Int, _ text: String, color: NSColor = .white) -> [UInt8] {
        let c = color.usingColorSpace(.sRGB) ?? .white
        let rgb = [c.redComponent, c.greenComponent, c.blueComponent].map { Double($0) * 255 }
        return element(0x36, row, slot, textMask(text).map { pixel(rgb[0], rgb[1], rgb[2], alpha: Double($0) / 255) }, 110)
    }

    private static var glyphCache: [String: [UInt8]] = [:]   // only used on the main thread
    /// 110×16 text aligned to the pixels: each letter takes a whole number of pixels and uses the
    /// offset (and a slight width change) that makes its stems the sharpest.
    static func textMask(_ text: String) -> [UInt8] {
        let w = 110, h = 16, cell = 32, pad = 8, base = 4.0
        func font(_ name: String) -> CTFont { (NSFont(name: name, size: 12.85) ?? .systemFont(ofSize: 13, weight: .semibold)) as CTFont }
        func glyphs(_ t: String, _ f: CTFont) -> [(CTFont, CGGlyph, Double)] {
            t.flatMap { ch -> [(CTFont, CGGlyph, Double)] in
                let u = Array(String(ch).utf16); var g = [CGGlyph](repeating: 0, count: u.count), use = f
                if !CTFontGetGlyphsForCharacters(f, u, &g, u.count) {
                    use = CTFontCreateForString(f, String(ch) as CFString, CFRange(location: 0, length: u.count))
                    CTFontGetGlyphsForCharacters(use, u, &g, u.count)
                }
                return g.filter { $0 != 0 }.map { gl in var gl = gl; return (use, gl, CTFontGetAdvancesForGlyphs(use, .horizontal, &gl, nil, 1)) }
            }
        }
        func width(_ g: [(CTFont, CGGlyph, Double)]) -> Int { g.reduce(0) { $0 + Int($1.2.rounded()) } }
        // Bold; if it does not fit, the narrower regular version; if that does not fit either, an ellipsis.
        var run = glyphs(text, font("Tahoma-Bold"))
        if width(run) > w { run = glyphs(text, font("Tahoma")) }
        var cut = text
        while width(run) > w, !cut.isEmpty { cut.removeLast(); run = glyphs(cut.trimmingCharacters(in: .whitespaces) + "…", font("Tahoma")) }

        var out = [UInt8](repeating: 0, count: w * h), x = (w - width(run)) / 2
        for (f, g, adv) in run {
            let key = "\(CTFontCopyPostScriptName(f))/\(g)"
            var best = glyphCache[key] ?? [], top = -Double.infinity
            if best.isEmpty { for sx in [1, 0.98, 1.02, 0.95, 1.05, 0.92, 1.08] { for k in -4...4 {
                var buf = [UInt8](repeating: 0, count: cell * h)
                buf.withUnsafeMutableBytes { p in
                    guard let c = CGContext(data: p.baseAddress, width: cell, height: h, bitsPerComponent: 8, bytesPerRow: cell,
                                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
                    c.setAllowsFontSmoothing(false); c.setShouldSmoothFonts(false)
                    c.setAllowsFontSubpixelPositioning(true); c.setShouldSubpixelPositionFonts(true)
                    c.setAllowsFontSubpixelQuantization(false); c.setShouldSubpixelQuantizeFonts(false)
                    c.setFillColor(gray: 1, alpha: 1)
                    c.translateBy(x: Double(pad) + Double(k) / 8 + adv * (1 - sx) / 2, y: base); c.scaleBy(x: sx, y: 1)
                    var gl = g, o = CGPoint.zero; CTFontDrawGlyphs(f, &gl, &o, 1, c)
                }
                // Sharpness: the closer to all-or-nothing, the better.
                var sum = 0.0, sq = 0.0; for v in buf where v > 0 { let d = Double(v); sum += d; sq += d * d }
                let score = sq / max(sum, 1) - abs(Double(k)) * 0.4 - abs(sx - 1) * 60
                if score > top { top = score; best = buf }
            } }; glyphCache[key] = best }
            for y in 0..<h { for cx in 0..<cell where best[y * cell + cx] > 0 {
                let px = x + cx - pad; guard px >= 0, px < w else { continue }
                let v = max(0, min(1, (Double(best[y * cell + cx]) / 255 - 0.2) / 0.6))
                out[y * w + px] = max(out[y * w + px], UInt8(v * 255))
            } }
            x += Int(adv.rounded())
        }
        return out
    }

    /// 20-bit pixel: 4 of alpha + RGB565 already multiplied by the alpha, as the panel expects.
    static func pixel(_ r: Double, _ g: Double, _ b: Double, alpha: Double) -> UInt32 {
        let nib = Int((alpha * 15).rounded()); guard nib > 0 else { return 0 }
        let k = Double(nib) / 15
        let color = rgb565(Int(r * k), Int(g * k), Int(b * k))
        return UInt32(nib) << 16 | UInt32(color)
    }
    static func element(_ op: UInt8, _ row: Int, _ slot: Int, _ image: CGImage?, _ w: Int, _ h: Int) -> [UInt8] {
        let raw = rgba(image, w, h, nil)
        func channel(_ at: Int, _ a: Double) -> Double { min(255, Double(raw[at]) * 255 / a) }
        var px = [UInt32](repeating: 0, count: w * h)
        for i in 0..<w * h {
            let at = i * 4, a = Double(raw[at + 3])
            if a > 0 { px[i] = pixel(channel(at, a), channel(at + 1, a), channel(at + 2, a), alpha: a / 255) }
        }
        return element(op, row, slot, px, w)
    }
    /// RLE per line: byte = repeat<<4 | alpha (0 = transparent, no color), then the RGB565 color.
    static func element(_ op: UInt8, _ row: Int, _ slot: Int, _ px: [UInt32], _ w: Int) -> [UInt8] {
        var rle: [UInt8] = []
        for y in 0..<px.count / w {
            var x = 0
            while x < w {
                let v = px[y * w + x]; var n = 1
                while x + n < w && px[y * w + x + n] == v { n += 1 }
                x += n
                while n > 0 {
                    let run = x == w ? n : min(n, 15), nib = UInt8(v >> 16)
                    rle.append(UInt8(x == w ? 0 : run) << 4 | nib)
                    if nib > 0 { rle += le(UInt16(v & 0xffff)) }
                    n -= run
                }
            }
        }
        let head: [UInt8] = [op, UInt8(row), UInt8(slot)]
        return head + le(UInt16(rle.count)) + rle
    }

    /// Undoes `element`, to check what the device receives. Returns 20-bit pixels.
    public static func decode(_ e: [UInt8], width w: Int) -> [UInt32] {
        var out: [UInt32] = [], k = 5
        while k < e.count {
            let run = Int(e[k] >> 4), nib = UInt32(e[k] & 15); k += 1
            var v: UInt32 = 0
            if nib > 0, k + 1 < e.count { v = nib << 16 | UInt32(e[k]) | UInt32(e[k + 1]) << 8; k += 2 }
            out += [UInt32](repeating: v, count: run == 0 ? w - out.count % w : run)
        }
        return out
    }
    public static func draw(_ w: Int, _ h: Int, _ back: NSColor, _ body: (CGContext) -> Void) -> CGImage? {
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.setFillColor(back.cgColor); c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        body(c)
        NSGraphicsContext.restoreGraphicsState()
        return c.makeImage()
    }
    static func rgba(_ image: CGImage?, _ w: Int, _ h: Int, _ back: NSColor?) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        buf.withUnsafeMutableBytes { p in
            guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            let r = CGRect(x: 0, y: 0, width: w, height: h)
            if let back { c.setFillColor(back.cgColor); c.fill(r) }
            c.interpolationQuality = .high
            if let image { c.draw(image, in: r) }
        }
        return buf
    }
    static func pixels(_ image: CGImage?, _ w: Int, _ h: Int, _ back: NSColor) -> [UInt16] {
        let buf = rgba(image, w, h, back)
        var out = [UInt16](repeating: 0, count: w * h)
        for i in 0..<w * h { let at = i * 4; out[i] = rgb565(Int(buf[at]), Int(buf[at + 1]), Int(buf[at + 2])) }
        return out
    }

    // Each block is an interleaved 60×68 subsample of the whole picture (firmware order).
    static let phase: [(Int, Int)] = [
        (0, 0), (4, 0), (0, 2), (4, 2), (2, 0), (6, 0), (2, 2), (6, 2),
        (0, 1), (2, 1), (4, 1), (6, 1), (0, 3), (2, 3), (4, 3), (6, 3),
        (1, 0), (3, 0), (5, 0), (7, 0), (1, 2), (3, 2), (5, 2), (7, 2),
        (1, 1), (3, 1), (5, 1), (7, 1), (1, 3), (3, 3), (5, 3), (7, 3),
    ]
    /// Full-screen background: 32 messages; the first one carries the layout and the 256-color palette.
    public static func background(_ image: CGImage?, lines: UInt32? = nil) -> [[UInt8]] {
        let px = pixels(image, width, height, .black)
        let (palette, map) = quantize(px)
        return phase.enumerated().map { t, off in
            var m: [UInt8] = []
            if t == 0 { m += layout(custom: true, lines: lines) + [0x33, 0, 0, 0, 0, 1, 0] + palette.flatMap(le) }
            m += [0x37, 1, UInt8(t), 0, 0, 0, 0, 0xf0, 0x0f]
            m.reserveCapacity(m.count + 4080)
            for y in 0..<68 {
                let line = (y * 4 + off.1) * width + off.0
                for x in 0..<60 { m.append(map[px[line + x * 8]]!) }
            }
            return m
        }
    }
    /// Median cut to at most 256 RGB565 colors.
    static func quantize(_ px: [UInt16]) -> ([UInt16], [UInt16: UInt8]) {
        var count: [UInt16: Int] = [:]
        for p in px { count[p, default: 0] += 1 }
        func ch(_ c: UInt16, _ i: Int) -> Int {
            switch i { case 0: return Int(c >> 11) << 1; case 1: return Int(c >> 5 & 63); default: return Int(c & 31) << 1 }
        }
        var boxes: [[UInt16]] = [Array(count.keys)]
        func spread(_ b: [UInt16]) -> (Int, Int) {
            (0..<3).map { i in let v = b.map { ch($0, i) }; return (v.max()! - v.min()!, i) }.max { $0.0 < $1.0 }!
        }
        var spreads = [spread(boxes[0])]
        while boxes.count < 256 {
            guard let k = spreads.indices.filter({ boxes[$0].count > 1 }).max(by: { spreads[$0].0 < spreads[$1].0 }) else { break }
            let axis = spreads[k].1, s = boxes[k].sorted { ch($0, axis) < ch($1, axis) }
            let half = s.reduce(0) { $0 + count[$1]! } / 2
            var acc = 0, cut = 0
            for (i, c) in s.enumerated() { acc += count[c]!; if acc >= half { cut = i + 1; break } }
            cut = max(1, min(s.count - 1, cut))
            boxes[k] = Array(s[..<cut]); boxes.append(Array(s[cut...]))
            spreads[k] = spread(boxes[k]); spreads.append(spread(boxes.last!))
        }
        var palette = [UInt16](repeating: 0, count: 256), map: [UInt16: UInt8] = [:]
        for (i, b) in boxes.enumerated() {
            let n = b.reduce(0) { $0 + count[$1]! }
            func average(_ a: Int) -> Int { b.reduce(0) { (sum: Int, c: UInt16) -> Int in sum + ch(c, a) * count[c]! } / n }
            let red = UInt16(average(0) >> 1) << 11, green = UInt16(average(1)) << 5, blue = UInt16(average(2) >> 1)
            palette[i] = red | green | blue
            for c in b { map[c] = UInt8(i) }
        }
        return (palette, map)
    }
}
