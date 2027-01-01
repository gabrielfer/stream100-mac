import AppKit

/// The Spotify app, or a stand-in for it in the tests.
protocol SpotifyApp: AnyObject, Sendable {
    var running: Bool { get }
    /// Opens it and calls back when it is ready to take orders.
    @MainActor func open(_ then: @escaping @MainActor () -> Void)
    func permission(ask: Bool) -> OSStatus
    func send(_ e: NSAppleEventDescriptor) -> NSAppleEventDescriptor?
    /// Calls back at every play and pause, with the new state, and when the app quits.
    func follow(played: @escaping @MainActor (Bool) -> Void, quit: @escaping @MainActor () -> Void)
}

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

    private let app: SpotifyApp, events: SpotifyEvents
    var running: Bool { app.running }
    /// Whether the user already let Stream 100 control Spotify. It does not ask.
    var allowed: Bool { app.permission(ask: false) == noErr }

    init(_ app: SpotifyApp = RealSpotify()) {
        self.app = app; events = SpotifyEvents(app: app)
        app.follow { [weak self] in self?.playing = $0; self?.onChange?(); self?.refresh() }
            quit: { [weak self] in self?.playing = false; self?.shuffling = false; self?.repeating = false; self?.onChange?() }
    }
    /// Reads the current state. It never makes macOS ask for permission: that waits for the first button press.
    func refresh() {
        guard app.running else { return }
        queue.async { [weak self, app, events] in
            guard app.permission(ask: false) == noErr else { return }
            let state = events.get("pPlS")?.enumCodeValue, shuffle = events.get("pShu")?.booleanValue, again = events.get("pRep")?.booleanValue
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                self.denied = false
                if let state { self.playing = state == SpotifyEvents.code("kPSP") }
                if let shuffle { self.shuffling = shuffle }
                if let again { self.repeating = again }
                self.onChange?()
            } }
        }
    }
    func run(_ a: SpotifyAction) {
        guard app.running else {
            // Closed: only the actions that start music open it.
            switch a { case .playPause, .play: app.open { [weak self] in self?.run(a) }; default: break }
            return
        }
        queue.async { [weak self, app, events] in
            let allowed = app.permission(ask: true)
            if allowed == noErr {
                switch a {
                case .playPause: events.send("spfy", "PlPs")
                case .next: events.send("spfy", "Next")
                case .previous: events.send("spfy", "Prev")
                case .shuffle: events.toggle("pShu")
                case .repeating: events.toggle("pRep")
                case .play(let link): if let u = Self.uri(link) { events.send("spfy", "PCtx", ["----": NSAppleEventDescriptor(string: u)]) }
                }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.denied = allowed == OSStatus(errAEEventNotPermitted); self?.onChange?() } }
            // Spotify answers before it applies the change, so its state is only right a moment later.
            for t in [0.25, 1.0] { DispatchQueue.main.asyncAfter(deadline: .now() + t) { MainActor.assumeIsolated { self?.refresh() } } }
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
}

/// The orders, as Spotify understands them (its AppleScript dictionary has these codes).
struct SpotifyEvents: Sendable {
    let app: SpotifyApp
    static func code(_ s: String) -> FourCharCode { s.utf8.reduce(0) { $0 << 8 | FourCharCode($1) } }
    @discardableResult
    func send(_ suite: String, _ id: String, _ parameters: [String: NSAppleEventDescriptor] = [:]) -> NSAppleEventDescriptor? {
        let e = NSAppleEventDescriptor(eventClass: Self.code(suite), eventID: Self.code(id), targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: SpotifyControl.bundleID), returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        for (k, v) in parameters { e.setParam(v, forKeyword: Self.code(k)) }
        return app.send(e)
    }
    /// A property of the app itself, such as "shuffling of application".
    private func property(_ name: String) -> NSAppleEventDescriptor {
        let r = NSAppleEventDescriptor.record()
        r.setDescriptor(NSAppleEventDescriptor(typeCode: Self.code("prop")), forKeyword: Self.code("want"))
        r.setDescriptor(NSAppleEventDescriptor(enumCode: Self.code("prop")), forKeyword: Self.code("form"))
        r.setDescriptor(NSAppleEventDescriptor(typeCode: Self.code(name)), forKeyword: Self.code("seld"))
        r.setDescriptor(NSAppleEventDescriptor.null(), forKeyword: Self.code("from"))
        return r.coerce(toDescriptorType: Self.code("obj ")) ?? r
    }
    func get(_ name: String) -> NSAppleEventDescriptor? { send("core", "getd", ["----": property(name)]) }
    /// Reads the value right before changing it: it may have been changed in Spotify.
    func toggle(_ name: String) { if let on = get(name)?.booleanValue { set(name, !on) } }
    private func set(_ name: String, _ on: Bool) { send("core", "setd", ["----": property(name), "data": NSAppleEventDescriptor(boolean: on)]) }
}
