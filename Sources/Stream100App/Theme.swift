import SwiftUI

/// The app's colors, each with a light and a dark version that follow the system while the app is open.
/// Almost everything is gray. The accent only marks what is on, the current page and the main action.
/// The replica of the device's screen does not use these: it shows the device's own colors.
enum Theme {
    static let window = dual(0xffffff, 0x1c1c1e)
    static let card = dual(0xf4f4f6, 0x2a2a2d)
    static let pill = dual(0xececef, 0x333337)
    static let ink = dual(0x1d1d1f, 0xf5f5f7)
    static let soft = dual(0x66666b, 0xa6a6ad)
    static let line = dual(0xe3e3e7, 0x3e3e43)
    static let side = dual(0xf7f7f9, 0x242427)
    /// Also in Assets.xcassets, which macOS uses for what it draws by itself.
    static let accent = dual(0x7340e6, 0x8553f0)
    static let onAccent = dual(0xffffff, 0xffffff)
    static let danger = dual(0xd70015, 0xff6961)

    static func dual(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { a in
            let c = a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: Double(c >> 16 & 255) / 255, green: Double(c >> 8 & 255) / 255, blue: Double(c & 255) / 255, alpha: 1)
        }
    }
}
extension ShapeStyle where Self == Color { static func theme(_ c: NSColor) -> Color { Color(nsColor: c) } }

/// A small dot and a word: the accent when connected, gray when not.
struct StatusLabel: View {
    let on: Bool, text: String
    var body: some View {
        HStack(spacing: 6) { Circle().fill(.theme(on ? Theme.accent : Theme.soft)).frame(width: 7, height: 7).accessibilityHidden(true); Text(text) }
            .foregroundStyle(.theme(Theme.soft)).accessibilityElement(children: .combine)
    }
}

extension View {
    /// The grouped forms, in the panel on the right and in Settings.
    func themedForm() -> some View { formStyle(.grouped).scrollContentBackground(.hidden).background(.theme(Theme.side)).tint(.theme(Theme.accent)) }
}
