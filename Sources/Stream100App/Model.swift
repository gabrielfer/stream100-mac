import AppKit
import SwiftUI

struct RGB: Codable, Hashable {
    var r = 0.24, g = 0.55, b = 0.95
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    init(_ c: Color) {
        let n = NSColor(c).usingColorSpace(.sRGB) ?? .systemBlue
        self.init(n.redComponent, n.greenComponent, n.blueComponent)
    }
    var color: Color { Color(.sRGB, red: r, green: g, blue: b) }
    var ns: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
    var argb: UInt32 { 0xff000000 | UInt32(r * 255) << 16 | UInt32(g * 255) << 8 | UInt32(b * 255) }
    static let defaults = [RGB(0.95, 0.55, 0.12), RGB(0.25, 0.8, 0.35), RGB(0.24, 0.55, 0.95), RGB(0.67, 0.32, 0.9)]
}

struct AppRef: Codable, Hashable { var bundleID: String; var name: String }
extension AppRef {
    /// The app at this place on the disk.
    init?(at u: URL) {
        guard let id = Bundle(url: u)?.bundleIdentifier else { return nil }
        self.init(bundleID: id, name: FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: ""))
    }
}

enum DialTarget: Codable, Hashable {
    case none, system, microphone, foreground, others
    case apps([AppRef])
    case obs(String)
    /// One knob between two apps: all the way left only the first plays, all the way right only the second.
    case crossfade(AppRef?, AppRef?)

    var title: String {
        switch self {
        case .none: "Empty"
        case .system: "System"
        case .microphone: "Microphone"
        case .foreground: "Focused app"
        case .others: "Other apps"
        case .apps(let a): a.count == 1 ? a[0].name : a.isEmpty ? "Apps" : "\(a.count) apps"
        case .obs(let n): n.isEmpty ? "OBS" : n
        case .crossfade(let a, let b): a == nil || b == nil ? "Crossfader" : "\(a!.name) | \(b!.name)"
        }
    }
    var symbol: String {
        switch self {
        case .none: "circle.dashed"
        case .system: "speaker.wave.3.fill"
        case .microphone: "mic.fill"
        case .foreground: "macwindow"
        case .others: "square.stack.3d.up.fill"
        case .apps: "app.fill"
        case .obs: "record.circle"
        case .crossfade: "arrow.left.and.right"
        }
    }
}

/// The crossfader has no volume of its own: its position comes from the volumes of the two apps, so it is always
/// right even if another knob changes one of them. In the middle, both play at the same level.
enum Crossfade {
    static func position(_ a: Double, _ b: Double) -> Double {
        let top = max(a, b); if top <= 0 { return 0.5 }
        return a >= b ? b / top / 2 : 1 - a / top / 2
    }
    static func volumes(at x: Double, level: Double) -> (Double, Double) {
        let top = level > 0 ? level : 1
        return (top * min(1, 2 * (1 - x)), top * min(1, 2 * x))
    }
}

struct Hotkey: Codable, Hashable { var keyCode: UInt16 = 0; var flags: UInt64 = 0; var label = "" }

enum OBSAction: Codable, Hashable {
    case scene(String), toggleMute(String), toggleStream, toggleRecord, toggleVirtualCam, saveReplay
}

enum ButtonAction: Codable, Hashable {
    case none
    case muteDial(Int), muteMicrophone, muteDiscord, muteSystem, muteAll, pushToMute, pushToTalk, solo(Int)
    case playPause, nextTrack, previousTrack
    case nextPage, previousPage, goToPage(UUID?), switchProfile(UUID?)
    case hotkey(Hotkey), launch(String), url(String)
    case screenOff
    case obs(OBSAction)
    case spotify(SpotifyAction)

    var title: String {
        switch self {
        case .none: "Empty"
        case .muteDial(let i): "Mute \(i + 1)"
        case .muteMicrophone: "Mute mic"
        case .muteDiscord: "Mute Discord"
        case .muteSystem: "Mute system"
        case .muteAll: "Mute all"
        case .pushToMute: "Hold to mute"
        case .pushToTalk: "Hold to talk"
        case .solo(let i): "Solo \(i + 1)"
        case .playPause: "Play/Pause"
        case .nextTrack: "Next"
        case .previousTrack: "Previous"
        case .nextPage: "Page +"
        case .previousPage: "Page −"
        case .goToPage: "Go to page"
        case .switchProfile: "Profile"
        case .hotkey(let h): h.label.isEmpty ? "Shortcut" : h.label
        case .launch(let p): p.isEmpty ? "Open" : FileManager.default.displayName(atPath: p).replacingOccurrences(of: ".app", with: "")
        case .url(let u): URL(string: u)?.host ?? "Site"
        case .screenOff: "Screen off"
        case .obs(let a):
            switch a {
            case .scene(let s): s.isEmpty ? "Scene" : s
            case .toggleMute(let s): s.isEmpty ? "Mute OBS" : s
            case .toggleStream: "Stream"
            case .toggleRecord: "Record"
            case .toggleVirtualCam: "Virtual camera"
            case .saveReplay: "Save replay"
            }
        case .spotify(let a):
            switch a {
            case .playPause: "Spotify"
            case .next: "Next song"
            case .previous: "Last song"
            case .shuffle: "Shuffle"
            case .repeating: "Repeat"
            case .play: "Playlist"
            }
        }
    }
    var symbol: String {
        switch self {
        case .none: "square.dashed"
        case .muteDial, .muteSystem: "speaker.slash.fill"
        case .muteMicrophone, .muteDiscord: "mic.slash.fill"
        case .muteAll: "speaker.slash.circle.fill"
        case .pushToMute: "hand.raised.fill"
        case .pushToTalk: "mic.badge.plus"
        case .solo: "headphones"
        case .playPause: "playpause.fill"
        case .nextTrack: "forward.end.fill"
        case .previousTrack: "backward.end.fill"
        case .nextPage: "chevron.right.2"
        case .previousPage: "chevron.left.2"
        case .goToPage: "doc.on.doc.fill"
        case .switchProfile: "person.crop.circle.fill"
        case .hotkey: "keyboard.fill"
        case .launch: "arrow.up.forward.app.fill"
        case .url: "globe"
        case .screenOff: "moon.fill"
        case .obs(let a):
            switch a {
            case .scene: "rectangle.on.rectangle.fill"
            case .toggleMute: "speaker.slash.fill"
            case .toggleStream: "dot.radiowaves.left.and.right"
            case .toggleRecord: "record.circle.fill"
            case .toggleVirtualCam: "web.camera.fill"
            case .saveReplay: "gobackward"
            }
        case .spotify(let a):
            switch a {
            case .playPause: "playpause.circle.fill"
            case .next: "forward.end.fill"
            case .previous: "backward.end.fill"
            case .shuffle: "shuffle"
            case .repeating: "repeat"
            case .play: "music.note.list"
            }
        }
    }
}

struct Dial: Codable, Hashable {
    var target = DialTarget.none
    var label = ""            // empty = automatic name
    var iconPath: String?     // empty = automatic icon
    var color: RGB
}
struct PadButton: Codable, Hashable {
    var action = ButtonAction.none
    var label = ""
    var iconPath: String?
}
struct Page: Codable, Hashable, Identifiable {
    var id = UUID()
    var name = "Page"
    var dials = RGB.defaults.map { Dial(color: $0) }
    var buttons = [PadButton](repeating: PadButton(), count: 4)
}
struct Profile: Codable, Hashable, Identifiable {
    var id = UUID()
    var name = "Default"
    var pages = [Page()]
    var useBackgroundColor = false
    var backgroundColor = RGB(0.08, 0.08, 0.14)
    var backgroundImage: String?
}
struct Settings: Codable, Hashable {
    var brightness = 80
    var step = 2.0              // sensitivity: 1 fine, 2 normal, 4 fast
    /// The device sends fine counts, not clicks: on normal, 6 counts = 1%.
    static let countsPerStep = 12.0
    var meterStyle = 4
    var showMeters = true
    var buttonLabels: Bool?     // optional: old files do not have it; no value = no text
    var showButtonLabels: Bool { get { buttonLabels ?? false } set { buttonLabels = newValue } }
    var noBluetoothMic: Bool?   // optional: old files do not have it; no value = macOS decides
    var avoidBluetoothMic: Bool { get { noBluetoothMic ?? false } set { noBluetoothMic = newValue } }
    var discordMicWarning: Bool?   // optional: old files do not have it; no value = warn
    var warnDiscordMic: Bool { get { discordMicWarning ?? true } set { discordMicWarning = newValue } }
    var dimAfterMinutes = 10    // 0 = never
    var dimLevel = 15
    var offWhenLocked = false
    var obsEnabled = false
    var obsHost = "127.0.0.1"
    var obsPort = 4455
}
func argument(_ name: String, in a: [String] = CommandLine.arguments) -> String? {
    a.firstIndex(of: name).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil }
}
struct AppVolume: Codable, Hashable { var volume = 1.0; var muted = false }

struct Config: Codable, Hashable {
    var profiles: [Profile]
    var active: UUID
    var settings = Settings()
    var appVolumes: [String: AppVolume] = [:]
    var micStandards: [String: Double]?   // per microphone: the level that counts as 100% on the knob (optional: old files do not have it)
    var heldMic: String?                  // microphone muted in place of Discord's button, so it can still be released after a restart
    var wiredMics: [String]?              // microphones without Bluetooth used so far, most recent first

    static func initial() -> Config {
        var page = Page(name: "Main")
        page.dials[0].target = .system
        page.dials[1].target = .foreground
        page.dials[2].target = .microphone
        page.buttons[0].action = .playPause
        page.buttons[1].action = .nextTrack
        page.buttons[2].action = .muteMicrophone
        page.buttons[3].action = .nextPage
        let p = Profile(pages: [page])
        return Config(profiles: [p], active: p.id)
    }
    /// `--config <folder>` uses another folder. `swift test` always gets one of its own, so no test can ever touch the user's layout.
    static let folder = argument("--config").map { URL(fileURLWithPath: $0) } ?? (NSClassFromString("XCTestCase") == nil
        ? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Stream100")
        : FileManager.default.temporaryDirectory.appendingPathComponent("stream100-tests-\(getpid())"))
    static let file = folder.appendingPathComponent("config.json")
    /// nil when the file cannot be used.
    static func decode(_ d: Data) -> Config? {
        guard let c = try? JSONDecoder().decode(Config.self, from: d), !c.profiles.isEmpty, c.profiles.allSatisfy({ !$0.pages.isEmpty }) else { return nil }
        return c
    }
    static func load() -> Config {
        guard let d = try? Data(contentsOf: file) else { return initial() }
        if let c = decode(d) { return c }
        // Unreadable file: keep a copy instead of overwriting it.
        try? d.write(to: folder.appendingPathComponent("config-unreadable-\(Int(Date().timeIntervalSince1970)).json"))
        return initial()
    }
    func save() {
        try? FileManager.default.createDirectory(at: Config.folder, withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? e.encode(self).write(to: Config.file, options: .atomic)
    }
}
