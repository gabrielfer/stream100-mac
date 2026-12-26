import AppKit

enum SpotifyAction: Codable, Hashable { case playPause, next, previous, shuffle, repeating, play(String) }

/// Controls the Spotify app on this Mac through Apple Events. It needs no Spotify account data or API key.
@MainActor
final class SpotifyControl: ObservableObject {
    nonisolated static let bundleID = "com.spotify.client"
    @Published private(set) var playing = false
    @Published private(set) var shuffling = false
    @Published private(set) var repeating = false
    /// The user refused to let Stream 100 control Spotify.
    @Published private(set) var denied = false
    var onChange: (() -> Void)?
    private let queue = DispatchQueue(label: "stream100.spotify", qos: .userInitiated)   // an event can take a while

    static var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil }
    static var running: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }

    init() {
        // Spotify announces every play and pause to the whole Mac, so there is no need to ask from time to time.
        DistributedNotificationCenter.default().addObserver(forName: .init("com.spotify.client.PlaybackStateChanged"), object: nil, queue: .main) { [weak self] n in
            let state = n.userInfo?["Player State"] as? String
            MainActor.assumeIsolated { self?.playing = state == "Playing"; self?.onChange?(); self?.refresh() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == Self.bundleID else { return }
            MainActor.assumeIsolated { self?.playing = false; self?.shuffling = false; self?.repeating = false; self?.onChange?() }
        }
    }
    /// Reads the current state. It never makes macOS ask for permission: that waits for the first button press.
    func refresh() {
        guard Self.running else { return }
        queue.async { [weak self] in
            guard Self.permission(ask: false) == noErr else { return }
            let state = Self.get("pPlS")?.enumCodeValue, shuffle = Self.get("pShu")?.booleanValue, again = Self.get("pRep")?.booleanValue
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                self.denied = false
                if let state { self.playing = state == Self.code("kPSP") }
                if let shuffle { self.shuffling = shuffle }
                if let again { self.repeating = again }
                self.onChange?()
            } }
        }
    }
    func run(_ a: SpotifyAction) {
        guard Self.running else {
            // Closed: only the actions that start music open it.
            switch a { case .playPause, .play: open { [weak self] in self?.run(a) }; default: break }
            return
        }
        queue.async { [weak self] in
            let allowed = Self.permission(ask: true)
            if allowed == noErr {
                switch a {
                case .playPause: Self.send("spfy", "PlPs")
                case .next: Self.send("spfy", "Next")
                case .previous: Self.send("spfy", "Prev")
                case .shuffle: Self.toggle("pShu")
                case .repeating: Self.toggle("pRep")
                case .play(let link): if let u = Self.uri(link) { Self.send("spfy", "PCtx", ["----": NSAppleEventDescriptor(string: u)]) }
                }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.denied = allowed == OSStatus(errAEEventNotPermitted) } }
            // Spotify answers before it applies the change, so its state is only right a moment later.
            for t in [0.25, 1.0] { DispatchQueue.main.asyncAfter(deadline: .now() + t) { MainActor.assumeIsolated { self?.refresh() } } }
        }
    }
    private func open(_ then: @escaping @MainActor () -> Void) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) else { return }
        let c = NSWorkspace.OpenConfiguration(); c.activates = false
        NSWorkspace.shared.openApplication(at: app, configuration: c) { running, _ in
            guard running != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MainActor.assumeIsolated { if Self.running { then() } } }   // it ignores commands while it loads
        }
    }
    /// Accepts a link copied from Spotify or a Spotify URI.
    nonisolated static func uri(_ link: String) -> String? {
        let s = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("spotify:") { return s }
        guard let u = URL(string: s), u.host == "open.spotify.com" else { return nil }
        let p = u.pathComponents.filter { $0 != "/" && !$0.hasPrefix("intl-") }
        return p.count >= 2 ? "spotify:\(p[0]):\(p[1])" : nil
    }

    // MARK: Apple Events
    nonisolated private static func code(_ s: String) -> FourCharCode { s.utf8.reduce(0) { $0 << 8 | FourCharCode($1) } }
    nonisolated static func permission(ask: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask)
    }
    @discardableResult
    nonisolated private static func send(_ suite: String, _ id: String, _ parameters: [String: NSAppleEventDescriptor] = [:]) -> NSAppleEventDescriptor? {
        let e = NSAppleEventDescriptor(eventClass: code(suite), eventID: code(id), targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: bundleID), returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        for (k, v) in parameters { e.setParam(v, forKeyword: code(k)) }
        return try? e.sendEvent(options: [.waitForReply, .neverInteract], timeout: 3).paramDescriptor(forKeyword: keyDirectObject)
    }
    /// A property of the app itself, such as "shuffling of application".
    nonisolated private static func property(_ name: String) -> NSAppleEventDescriptor {
        let r = NSAppleEventDescriptor.record()
        r.setDescriptor(NSAppleEventDescriptor(typeCode: code("prop")), forKeyword: code("want"))
        r.setDescriptor(NSAppleEventDescriptor(enumCode: code("prop")), forKeyword: code("form"))
        r.setDescriptor(NSAppleEventDescriptor(typeCode: code(name)), forKeyword: code("seld"))
        r.setDescriptor(NSAppleEventDescriptor.null(), forKeyword: code("from"))
        return r.coerce(toDescriptorType: code("obj ")) ?? r
    }
    nonisolated private static func get(_ name: String) -> NSAppleEventDescriptor? { send("core", "getd", ["----": property(name)]) }
    /// Reads the value right before changing it: it may have been changed in Spotify.
    nonisolated private static func toggle(_ name: String) { if let on = get(name)?.booleanValue { set(name, !on) } }
    nonisolated private static func set(_ name: String, _ on: Bool) { send("core", "setd", ["----": property(name), "data": NSAppleEventDescriptor(boolean: on)]) }
}
