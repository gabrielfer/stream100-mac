import SwiftUI

/// A place on the device.
enum Slot: Hashable {
    case dial(Int), button(Int)
    /// The next one in that direction. On the device, each knob has a button below it.
    func moved(_ d: MoveCommandDirection) -> Slot {
        switch (self, d) {
        case (.dial(let i), .left): .dial(max(0, i - 1))
        case (.dial(let i), .right): .dial(min(3, i + 1))
        case (.dial(let i), .down): .button(i)
        case (.button(let i), .left): .button(max(0, i - 1))
        case (.button(let i), .right): .button(min(3, i + 1))
        case (.button(let i), .up): .dial(i)
        default: self
        }
    }
}

/// A palette item, dragged as JSON text.
enum PaletteItem: Codable, Hashable {
    case dial(DialTarget), button(ButtonAction)
    var json: String { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "" }
    init?(json: String) { guard let v = try? JSONDecoder().decode(PaletteItem.self, from: Data(json.utf8)) else { return nil }; self = v }
    /// Where it goes: the selected place or, if that is of the other kind, the first empty one. Never on top of something that was not selected.
    func place(selected: Slot, on page: Page) -> Slot? {
        switch (self, selected) {
        case (.dial, .dial), (.button, .button): selected
        case (.dial, _): page.dials.firstIndex { $0.target == .none }.map(Slot.dial)
        case (.button, _): page.buttons.firstIndex { $0.action == .none }.map(Slot.button)
        }
    }
}
struct PaletteEntry: Identifiable { let id = UUID(); let item: PaletteItem, name: String, symbol: String }
let palette: [(String, [PaletteEntry])] = [
    ("Volume (knobs)", [
        .init(item: .dial(.system), name: "System volume", symbol: "speaker.wave.3.fill"),
        .init(item: .dial(.microphone), name: "Microphone", symbol: "mic.fill"),
        .init(item: .dial(.apps([])), name: "One or more apps", symbol: "app.fill"),
        .init(item: .dial(.foreground), name: "Focused app", symbol: "macwindow"),
        .init(item: .dial(.others), name: "All other apps", symbol: "square.stack.3d.up.fill"),
        .init(item: .dial(.crossfade(nil, nil)), name: "Crossfader (two apps)", symbol: "arrow.left.and.right"),
        .init(item: .dial(.obs("")), name: "OBS audio source", symbol: "record.circle"),
    ]),
    ("Sound", [
        .init(item: .button(.muteMicrophone), name: "Mute microphone", symbol: "mic.slash.fill"),
        .init(item: .button(.muteDiscord), name: "Mute me on Discord", symbol: "mic.slash.circle.fill"),
        .init(item: .button(.muteDial(0)), name: "Mute a channel", symbol: "speaker.slash.fill"),
        .init(item: .button(.muteSystem), name: "Mute system", symbol: "speaker.slash"),
        .init(item: .button(.muteAll), name: "Mute all", symbol: "speaker.slash.circle.fill"),
        .init(item: .button(.pushToMute), name: "Hold to mute", symbol: "hand.raised.fill"),
        .init(item: .button(.pushToTalk), name: "Hold to talk", symbol: "mic.badge.plus"),
        .init(item: .button(.solo(0)), name: "Solo a channel", symbol: "headphones"),
    ]),
    ("Media", [
        .init(item: .button(.playPause), name: "Play/Pause", symbol: "playpause.fill"),
        .init(item: .button(.nextTrack), name: "Next track", symbol: "forward.end.fill"),
        .init(item: .button(.previousTrack), name: "Previous track", symbol: "backward.end.fill"),
    ]),
    ("Navigation", [
        .init(item: .button(.nextPage), name: "Next page", symbol: "chevron.right.2"),
        .init(item: .button(.previousPage), name: "Previous page", symbol: "chevron.left.2"),
        .init(item: .button(.goToPage(nil)), name: "Go to a page", symbol: "doc.on.doc.fill"),
        .init(item: .button(.switchProfile(nil)), name: "Switch profile", symbol: "person.crop.circle.fill"),
        .init(item: .button(.screenOff), name: "Turn off the screen", symbol: "moon.fill"),
    ]),
    ("Mac", [
        .init(item: .button(.hotkey(Hotkey())), name: "Keyboard shortcut", symbol: "keyboard.fill"),
        .init(item: .button(.launch("")), name: "Open app or file", symbol: "arrow.up.forward.app.fill"),
        .init(item: .button(.url("")), name: "Open website", symbol: "globe"),
    ]),
    ("Spotify", [
        .init(item: .button(.spotify(.playPause)), name: "Play/Pause Spotify", symbol: "playpause.circle.fill"),
        .init(item: .button(.spotify(.next)), name: "Next song", symbol: "forward.end.fill"),
        .init(item: .button(.spotify(.previous)), name: "Previous song", symbol: "backward.end.fill"),
        .init(item: .button(.spotify(.shuffle)), name: "Shuffle", symbol: "shuffle"),
        .init(item: .button(.spotify(.repeating)), name: "Repeat", symbol: "repeat"),
        .init(item: .button(.spotify(.play(""))), name: "Play a playlist or song", symbol: "music.note.list"),
    ]),
    ("OBS", [
        .init(item: .button(.obs(.scene(""))), name: "Switch scene", symbol: "rectangle.on.rectangle.fill"),
        .init(item: .button(.obs(.toggleStream)), name: "Start/stop streaming", symbol: "dot.radiowaves.left.and.right"),
        .init(item: .button(.obs(.toggleRecord)), name: "Start/stop recording", symbol: "record.circle.fill"),
        .init(item: .button(.obs(.toggleMute(""))), name: "Mute a source", symbol: "speaker.slash.fill"),
        .init(item: .button(.obs(.toggleVirtualCam)), name: "Virtual camera", symbol: "web.camera.fill"),
        .init(item: .button(.obs(.saveReplay)), name: "Save replay", symbol: "gobackward"),
    ]),
]
