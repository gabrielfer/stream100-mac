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

enum DialTarget: Codable, Hashable {
    case none, system, microphone, foreground, others
    case apps([AppRef])
    case obs(String)

    var title: String {
        switch self {
        case .none: "Empty"
        case .system: "System"
        case .microphone: "Microphone"
        case .foreground: "Focused app"
        case .others: "Other apps"
        case .apps(let a): a.count == 1 ? a[0].name : a.isEmpty ? "Apps" : "\(a.count) apps"
        case .obs(let n): n.isEmpty ? "OBS" : n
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
        }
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
        }
    }
}

struct Dial: Codable, Hashable {
    var target = DialTarget.none
    var label = ""            // vazio = nome automático
    var iconPath: String?     // vazio = ícone automático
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
    var step = 2.0              // sensibilidade: 1 fina, 2 normal, 4 rápida
    /// O aparelho manda contagens finas, não cliques: no normal, 6 contagens = 1%.
    static let countsPerStep = 12.0
    var meterStyle = 4
    var showMeters = true
    var buttonLabels: Bool?     // opcional: arquivos antigos não têm; sem valor = sem texto
    var showButtonLabels: Bool { get { buttonLabels ?? false } set { buttonLabels = newValue } }
    var noBluetoothMic: Bool?   // opcional: arquivos antigos não têm; sem valor = o macOS decide
    var avoidBluetoothMic: Bool { get { noBluetoothMic ?? false } set { noBluetoothMic = newValue } }
    var dimAfterMinutes = 10    // 0 = nunca
    var dimLevel = 15
    var offWhenLocked = true
    var obsEnabled = false
    var obsHost = "127.0.0.1"
    var obsPort = 4455
}
func argument(_ name: String) -> String? {
    let a = CommandLine.arguments
    return a.firstIndex(of: name).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil }
}
struct AppVolume: Codable, Hashable { var volume = 1.0; var muted = false }

struct Config: Codable, Hashable {
    var profiles: [Profile]
    var active: UUID
    var settings = Settings()
    var appVolumes: [String: AppVolume] = [:]
    var micStandards: [String: Double]?   // por microfone: o nível que vale 100% no knob (opcional: arquivos antigos não têm)
    var wiredMics: [String]?              // microfones sem Bluetooth já usados, do mais recente ao mais antigo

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
    /// `--config <pasta>` usa outra pasta (para testes).
    static let folder = argument("--config").map { URL(fileURLWithPath: $0) } ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Stream100")
    static let file = folder.appendingPathComponent("config.json")
    static func load() -> Config {
        guard let d = try? Data(contentsOf: file) else { return initial() }
        if let c = try? JSONDecoder().decode(Config.self, from: d), !c.profiles.isEmpty, c.profiles.allSatisfy({ !$0.pages.isEmpty }) { return c }
        // Arquivo ilegível: guarda uma cópia em vez de sobrescrever.
        try? d.write(to: folder.appendingPathComponent("config-unreadable-\(Int(Date().timeIntervalSince1970)).json"))
        return initial()
    }
    func save() {
        try? FileManager.default.createDirectory(at: Config.folder, withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? e.encode(self).write(to: Config.file, options: .atomic)
    }
}
