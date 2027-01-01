import ApplicationServices
import Foundation

/// What `DiscordMute` asks of macOS Accessibility. The tests answer with a window that exists only there.
protocol DiscordWindow: AnyObject {
    var allowed: Bool { get }
    /// The process that has the window, or nil when Discord is closed.
    func pid(current: pid_t) -> pid_t?
    func root(_ pid: pid_t) -> AXUIElement
    func node(_ e: AXUIElement) -> DiscordMute.Node
    /// Whether a switch is on, or nil when it is gone.
    func isOn(_ e: AXUIElement) -> Bool?
    func press(_ e: AXUIElement)
    func sendShortcut(to pid: pid_t)
    func pause(_ seconds: TimeInterval)
}

/// Presses Discord's own mute button, in the background, through macOS Accessibility.
/// It does not read messages: it only looks for the user panel and keeps a reference to the button.
final class DiscordMute {
    static let bundleID = "com.hnc.Discord"
    /// nil = unknown (Discord closed, window not found or no permission).
    private(set) var muted: Bool?
    var onChange: (() -> Void)?
    private let queue = DispatchQueue(label: "stream100.discord", qos: .userInitiated)
    private var button: AXUIElement?, lastSearch = Date.distantPast, visited = 0
    let window: DiscordWindow
    var allowed: Bool { window.allowed }
    private(set) var pid: pid_t = 0
    private let clock: () -> Date
    init(_ window: DiscordWindow = RealDiscordWindow(), clock: @escaping () -> Date = Date.init) { self.window = window; self.clock = clock }

    enum Outcome { case confirmed, blind, failed }
    /// true when the state was read from Discord itself; false when it is only the last known one.
    private(set) var visible = false
    private var pending: Bool?, requests = 0
    /// The state to show: the request in progress or the last one read.
    var state: Bool? { pending ?? muted }
    var busy: Bool { pending != nil }
    var pretendHidden = false   // only for tests

    /// Mutes or unmutes in Discord. `blind`: the button was hidden, so the shortcut was sent without being able to check.
    func set(_ want: Bool, _ done: @escaping (Outcome) -> Void) {
        // The icon changes right away; `pending` holds until the last request ends, so two quick presses do not trip over each other.
        let assumed = state ?? false
        pending = want; requests += 1; let mine = requests
        let done = { (o: Outcome) in if mine == self.requests { self.pending = nil }; done(o) }
        onChange?()
        queue.async { [self] in
            if let b = locate(force: true) {
                if window.isOn(b) == want { return finish(want, visible: true) { done(.confirmed) } }
                window.press(b)
                if settled(want) { return finish(want, visible: true) { done(.confirmed) } }
                window.sendShortcut(to: pid)   // the button did not react
                if settled(want) { return finish(want, visible: true) { done(.confirmed) } }
                return finish(button.flatMap(window.isOn), visible: true) { done(.failed) }
            }
            // The window answers, but something open on top hides the button.
            guard pid > 0, visited > 50 else { return finish(nil, visible: false) { done(.failed) } }
            if assumed != want { window.sendShortcut(to: pid) }
            finish(want, visible: false) { done(.blind) }
        }
    }
    /// Waits up to 0.6 s for Discord to show the requested state, looking for the button again if needed.
    private func settled(_ want: Bool) -> Bool {
        for k in 0..<6 {
            window.pause(0.1)
            if k == 3 { button = nil }   // the reference may be stale
            if let b = locate(force: true), window.isOn(b) == want { return true }
        }
        return false
    }
    func refresh() {
        queue.async { [self] in
            if let b = locate(force: false) { return finish(window.isOn(b), visible: true) {} }
            // Hidden: the last known state counts. No window: unknown.
            let hidden = pid > 0 && visited > 50
            DispatchQueue.main.async { let old = (self.muted, self.visible); self.visible = false; if !hidden { self.muted = nil }; if old != (self.muted, false) { self.onChange?() } }
        }
    }
    private func finish(_ state: Bool?, visible v: Bool, _ then: @escaping () -> Void) {
        DispatchQueue.main.async { let new = state != self.muted || v != self.visible; self.muted = state; self.visible = v; then(); if new { self.onChange?() } }
    }

    func locate(force: Bool) -> AXUIElement? {
        guard allowed, let now = window.pid(current: pid) else { button = nil; pid = 0; return nil }
        if now != pid { pid = now; button = nil }
        if pretendHidden { button = nil; visited = 100; return nil }
        // Look again every 5 s even if the reference still answers: it may belong to a screen that is gone.
        let age = clock().timeIntervalSince(lastSearch)
        if let b = button, window.isOn(b) != nil, force || age < 5 { return b }
        button = nil
        guard force || age > 2 else { return nil }
        lastSearch = clock()
        let root = window.root(pid)
        for attempt in 0..<(force ? 6 : 1) {
            if attempt > 0 { window.pause(0.3) }
            if let b = search(root) { button = b; return b }
            // The window is built and the button is not in it (a Discord panel open on top hides the rest): do not insist.
            if visited > 50 { break }
        }
        return nil
    }
    struct Node { var role = "", subrole = "", label = "", classes: [String] = [], children: [AXUIElement] = [] }
    /// Breadth-first down to the user panel (class "panels…"); inside it, the last two switches are mute and deafen.
    func search(_ root: AXUIElement) -> AXUIElement? {
        var queue = [root], i = 0
        defer { visited = i }
        while i < queue.count, i < 8000 {
            let n = window.node(queue[i]); i += 1
            if n.classes.contains(where: { $0.hasPrefix("panels") }) {
                var stack = Array(n.children.reversed()), switches: [(AXUIElement, String)] = [], seen = 0
                while let e = stack.popLast(), seen < 500 {
                    let c = window.node(e); seen += 1
                    if c.role == kAXCheckBoxRole || c.subrole == "AXSwitch" { switches.append((e, c.label)) }
                    stack += c.children.reversed()
                }
                if argument("--simulate") != nil || argument("--test-discord") != nil { print("  Discord panel: \(switches.map(\.1)) in \(i) nodes") }
                // How Discord labels the button in English and in Portuguese.
                let names = ["mute", "unmute", "silenciar", "mudo", "desativar microfone", "ativar microfone"]
                return switches.first { s in names.contains { s.1.lowercased().hasPrefix($0) } }?.0 ?? (switches.count >= 2 ? switches[switches.count - 2].0 : nil)
            }
            queue += n.children.filter { !CFEqual($0, root) }   // with the Mac locked, macOS lists the app as its own child, and the search would go around in circles
        }
        if argument("--simulate") != nil || argument("--test-discord") != nil { print("  Discord panel not found in \(i) nodes") }
        return nil
    }
}
