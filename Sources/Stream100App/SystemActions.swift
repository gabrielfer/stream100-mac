import AppKit
import Security
import ServiceManagement
import UniformTypeIdentifiers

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
    @discardableResult @MainActor static func reopenDiscord() -> Task<Bool, Never> {
        let c = NSWorkspace.OpenConfiguration(); c.activates = false
        return Task { @MainActor in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: DiscordMute.bundleID) else { return false }
            return await Reopening(pid: { DiscordMute.findPID(current: 0) }, quit: { kill($0, SIGTERM) }, alive: { kill($0, 0) == 0 },   // the normal way to ask it to quit
                                   open: { _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: c) }).run()
        }
    }
    static func open(path: String) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    static func open(link: String) { if let u = web(link) { NSWorkspace.shared.open(u) } }
}

@MainActor final class RealDesk: Desk {
    private let apps: NotificationCenter, mac: NotificationCenter   // replaced in the tests
    nonisolated init(apps: NotificationCenter = NSWorkspace.shared.notificationCenter, mac: NotificationCenter = DistributedNotificationCenter.default()) { self.apps = apps; self.mac = mac }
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
        apps.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { note(app) }
        }
    }
    func followLock(_ f: @escaping @MainActor (Bool) -> Void) {
        for (n, v) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            mac.addObserver(forName: .init(n), object: nil, queue: .main) { _ in MainActor.assumeIsolated { f(v) } }
        }
    }
    func icon(app id: String) -> NSImage? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { icon(file: $0.path) } }
    func icon(file path: String) -> NSImage { NSWorkspace.shared.icon(forFile: path) }
    var canType: Bool { SystemActions.canType }
    var hasSpotify: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: SpotifyControl.bundleID) != nil }
    var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }
    func openAtLogin(_ on: Bool) throws { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
    var password: String { get { Secret.read() } set { Secret.write(newValue) } }
    func choose(_ types: [UTType], in folder: URL?) -> URL? {
        let p = NSOpenPanel(); p.allowedContentTypes = types; p.directoryURL = folder
        return p.runModal() == .OK ? p.url : nil
    }
    func open(_ p: Privacy) { NSWorkspace.shared.open(p.page) }
    func reopenDiscord() { SystemActions.reopenDiscord() }
    func beep() { NSSound.beep() }
    func showWindow() { MainWindow.show() }
    func quit() { NSApp.terminate(nil) }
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
