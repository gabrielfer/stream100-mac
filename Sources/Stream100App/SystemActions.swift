import AppKit
import Security

// The part that only passes orders to macOS. When to give them is decided in Controller.swift, where the tests can check it.

enum SystemActions {
    enum Media: Int { case playPause = 2, next = 4, previous = 5 }
    static func media(_ m: Media) {
        typealias F = @convention(c) (Int, CFDictionary?) -> Bool
        let h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW)
        if let p = dlsym(h, "MRMediaRemoteSendCommand"), unsafeBitCast(p, to: F.self)(m.rawValue, nil) { return }
        // Fallback: media keys (needs Accessibility).
        let key = m == .playPause ? 16 : m == .next ? 17 : 18
        for down in [true, false] {
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: .init(rawValue: down ? 0xa00 : 0xb00), timestamp: 0, windowNumber: 0,
                               context: nil, subtype: 8, data1: key << 16 | (down ? 0xa : 0xb) << 8, data2: -1)?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
    static var canType: Bool { AXIsProcessTrusted() }
    static func askToType() { _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }
    static func press(_ h: Hotkey) {
        guard canType else { return askToType() }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: h.keyCode, keyDown: down)
            e?.flags = CGEventFlags(rawValue: h.flags).union(implied(h.keyCode)); e?.post(tap: .cghidEventTap)
        }
    }
    /// Quits Discord and opens it again. macOS often reports it with pid -1, so its process is looked up and followed directly.
    @discardableResult @MainActor static func reopenDiscord() -> Task<Bool, Never> {
        Task { @MainActor in
            guard let pid = DiscordMute.findPID(current: 0), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: DiscordMute.bundleID) else { return false }
            kill(pid, SIGTERM)   // the normal way to ask it to quit
            for _ in 0..<60 where kill(pid, 0) == 0 { try? await Task.sleep(for: .milliseconds(250)) }
            guard kill(pid, 0) != 0 else { return false }
            let c = NSWorkspace.OpenConfiguration(); c.activates = false
            for _ in 0..<8 {   // right after quitting, macOS may still refuse to open it
                try? await Task.sleep(for: .seconds(1))
                _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: c)
                try? await Task.sleep(for: .seconds(1))
                if let new = DiscordMute.findPID(current: 0), new != pid { return true }
            }
            return false
        }
    }
    static func open(path: String) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    static func open(link: String) { if let u = web(link) { NSWorkspace.shared.open(u) } }
}

@MainActor final class RealDesk: Desk {
    nonisolated init() {}
    func media(_ m: SystemActions.Media) { SystemActions.media(m) }
    func press(_ h: Hotkey) { SystemActions.press(h) }
    func askToType() { SystemActions.askToType() }
    func open(path: String) { SystemActions.open(path: path) }
    func open(link: String) { SystemActions.open(link: link) }
    var windowOpen: Bool { NSApp.windows.contains { $0.isVisible && $0.canBecomeMain } }
    func followForeground(_ f: @escaping @MainActor (AppRef) -> Void) {
        func note(_ app: NSRunningApplication?) {
            guard let app, app.processIdentifier != getpid(), app.activationPolicy == .regular, let id = app.bundleIdentifier else { return }
            f(AppRef(bundleID: id, name: app.localizedName ?? id))
        }
        note(NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { note(app) }
        }
    }
    func followLock(_ f: @escaping @MainActor (Bool) -> Void) {
        for (n, v) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            DistributedNotificationCenter.default().addObserver(forName: .init(n), object: nil, queue: .main) { _ in MainActor.assumeIsolated { f(v) } }
        }
    }
}

/// The OBS password, kept in the macOS Keychain and never in the settings file.
enum Secret {
    private static let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Stream100 OBS", kSecAttrAccount as String: "obs-websocket"]
    static func read() -> String {
        var out: CFTypeRef?
        let q = base.merging([kSecReturnData as String: true]) { $1 }
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? String(data: out as? Data ?? Data(), encoding: .utf8) ?? "" : ""
    }
    static func write(_ s: String) {
        SecItemDelete(base as CFDictionary)
        if !s.isEmpty { SecItemAdd(base.merging([kSecValueData as String: Data(s.utf8)]) { $1 } as CFDictionary, nil) }
    }
}
