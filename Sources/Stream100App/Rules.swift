import AppKit
import CoreAudio
import Foundation

// Decisions kept apart from the sound and the device, so `swift test` can check them on any Mac.

/// The microphones as `MicHold` sees them.
@MainActor protocol Microphones: AnyObject {
    var mainMic: AudioObjectID { get }
    /// The microphone an app is really recording from.
    func mic(usedBy id: String) -> AudioObjectID?
    func isMuted(_ mic: AudioObjectID) -> Bool
    func mute(_ muted: Bool, _ mic: AudioObjectID)
}

/// When Discord's button is hidden, nobody can confirm the mute. In that case the microphone Discord uses is muted
/// in its place, and given back later. A microphone the user muted themselves is never touched.
@MainActor final class MicHold {
    private unowned let mics: Microphones
    private(set) var mic: AudioObjectID? { didSet { if mic != oldValue { onChange?() } } }
    /// Called before the microphone itself changes, so the hold is already saved if the app closes right then.
    var onChange: (() -> Void)?
    init(_ mics: Microphones) { self.mics = mics }

    var active: Bool { mic.map(mics.isMuted) ?? false }
    /// Takes over a hold from before the app closed.
    func resume(_ id: AudioObjectID) { if mics.isMuted(id) { mic = id } }
    func take() {
        let m = mics.mic(usedBy: DiscordMute.bundleID) ?? mics.mainMic
        if !mics.isMuted(m) { mic = m; mics.mute(true, m) }
    }
    func release() { if let m = mic { mic = nil; mics.mute(false, m) } }
    /// If Discord switches microphones in the meantime, the mute goes with it.
    func follow() {
        guard let old = mic, mics.isMuted(old), let new = mics.mic(usedBy: DiscordMute.bundleID), new != old else { return }
        if mics.isMuted(new) { mic = nil } else { mic = new; mics.mute(true, new) }
        mics.mute(false, old)
    }
    /// Discord's state was read again. When its button is back, the mute is handed over to it and the microphone released.
    /// Returns true when Discord still has to be asked to mute.
    func settle(visible: Bool, muted: Bool?) -> Bool {
        guard let m = mic else { return false }
        if !mics.isMuted(m) { mic = nil; return false }   // someone else unmuted it
        guard visible else { return false }
        if muted == true { release(); return false }
        return true
    }
}

/// Tells speech from background noise, for the microphone bar.
struct VoiceMeter {
    private(set) var noise: Float = 0.012
    /// 0 while nobody speaks; from 0.1 to 1 with a voice.
    mutating func level(_ heard: Float, silenced: Bool) -> Double {
        if silenced { return 0 }
        // Background noise: falls quickly during pauses and rises slowly, so speech does not count as noise.
        if heard > 0 { noise = max(0.001, heard < noise ? noise * 0.7 + heard * 0.3 : min(noise * 1.01, 0.03)) }
        let floor = max(0.008, noise * 2.5)
        return heard < floor ? 0 : max(0.1, min(1, log(Double(heard / floor)) / log(Double(0.5 / floor))))
    }
}

/// Discord listening to a microphone other than the main one. It takes a moment to follow a change, so it only counts after 3 s.
struct StrayMic {
    private var since: Date?
    mutating func check(used: [AudioObjectID], main: AudioObjectID, now: Date = Date()) -> AudioObjectID? {
        guard let first = used.first, !used.contains(main) else { since = nil; return nil }
        let start = since ?? now; since = start
        return now.timeIntervalSince(start) > 3 ? first : nil
    }
}

extension AppVolume {
    /// What the sound is multiplied by: a more natural curve than a linear one.
    var gain: Float { muted ? 0 : Float(volume * volume) }
    /// Turning the knob up unmutes; turning it down does not.
    func moved(to v: Double) -> AppVolume { AppVolume(volume: v, muted: muted && v <= volume) }
}
enum Screen { case on, dim, off }
extension Hotkey {
    /// The keys pressed in this event, written as macOS writes them in its menus.
    init(_ e: NSEvent) {
        let f = e.modifierFlags.intersection([.command, .option, .control, .shift])
        let names: [UInt16: String] = [36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 76: "⌤", 115: "↖", 116: "⇞", 117: "⌦", 119: "↘", 121: "⇟", 123: "←", 124: "→", 125: "↓", 126: "↑"]
        let special = e.specialKey.map { (0xF704...0xF726).contains($0.rawValue) ? "F\($0.rawValue - 0xF703)" : nil } ?? nil
        let key = names[e.keyCode] ?? special ?? e.charactersIgnoringModifiers?.uppercased() ?? "?"
        let mods = (f.contains(.control) ? "⌃" : "") + (f.contains(.option) ? "⌥" : "") + (f.contains(.shift) ? "⇧" : "") + (f.contains(.command) ? "⌘" : "")
        self.init(keyCode: e.keyCode, flags: UInt64(f.rawValue), label: mods + key)
    }
}
extension Settings {
    /// What the device screen should be now. Locking the Mac only turns it off for those who asked for that.
    func screen(turnedOff: Bool, locked: Bool, idle: TimeInterval) -> Screen {
        turnedOff || locked && offWhenLocked ? .off : dimAfterMinutes > 0 && idle > Double(dimAfterMinutes) * 60 ? .dim : .on
    }
    /// The volume after turning the knob by `counts`.
    func turned(_ v: Double, by counts: Int) -> Double { max(0, min(1, v + Double(counts) * step / Settings.countsPerStep / 100)) }
}

extension SystemActions {
    /// A real keyboard marks function, navigation and arrow keys. Without the mark, shortcuts of other apps ignore them.
    static func implied(_ key: UInt16) -> CGEventFlags {
        switch key {
        case 123...126: [.maskSecondaryFn, .maskNumericPad]   // arrows
        case 122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,   // F1 to F20
             114, 115, 116, 117, 119, 121: .maskSecondaryFn   // help, home, page up, forward delete, end, page down
        default: []
        }
    }
    /// The address of a website button. Only web pages: any other kind could run something on the Mac.
    static func web(_ link: String) -> URL? {
        guard let u = URL(string: link.contains("://") ? link : "https://" + link), ["http", "https"].contains(u.scheme?.lowercased() ?? "") else { return nil }
        return u
    }
}
