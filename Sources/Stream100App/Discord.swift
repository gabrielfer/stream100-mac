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
    /// What macOS answers about an item: role, subrole, description, title, classes and children. What is missing comes as an error in its place.
    static func node(_ v: [Any]) -> Node {
        guard v.count == 6 else { return Node() }
        let label = [v[2] as? String, v[3] as? String].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        return Node(role: v[0] as? String ?? "", subrole: v[1] as? String ?? "", label: label, classes: v[4] as? [String] ?? [], children: v[5] as? [AXUIElement] ?? [])
    }
    /// The value of a switch, which comes as a number or as text.
    static func on(_ v: Any?) -> Bool? { (v as? NSNumber)?.boolValue ?? (v as? String).map { $0 == "1" } }
    /// Discord restarts itself while opening and macOS sometimes reports pid -1; in that case, look it up by the folder of its program.
    static func process(reported: pid_t, current: pid_t, folder: String?, path: (pid_t) -> String, all: () -> [pid_t]) -> pid_t? {
        if reported > 0 { return reported }
        guard let folder else { return nil }
        if current > 0, path(current).hasPrefix(folder) { return current }
        return all().first { $0 > 0 && path($0).hasPrefix(folder) }
    }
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

/// Quits an app and opens it again. macOS often reports Discord with pid -1, so its process is looked up and followed directly.
@MainActor struct Reopening {
    var pid: () -> pid_t?, quit: (pid_t) -> Void, alive: (pid_t) -> Bool, open: () async -> Void
    var wait: (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    func run() async -> Bool {
        guard let old = pid() else { return false }
        quit(old)
        for _ in 0..<60 where alive(old) { await wait(0.25) }
        guard !alive(old) else { return false }
        for _ in 0..<8 {   // right after quitting, macOS may still refuse to open it
            await wait(1); await open(); await wait(1)
            if let new = pid(), new != old { return true }
        }
        return false
    }
}

extension DiscordMute {
    /// `--test-discord read|press|shortcut|reopen`: finds the button; "press" and "shortcut" mute and unmute right after.
    @MainActor func selfTest(_ mode: String, reopen: () async -> Bool, say: (String) -> Void = { print($0) }) async {
        let start = Date(), seconds = { String(format: "%.2f s", Date().timeIntervalSince(start)) }, text = { (on: Bool?) in on.map { "\($0)" } ?? "?" }
        guard allowed else { return say("no Accessibility permission") }
        guard let b = locate(force: true) else { return say("button not found") }
        say("found in \(seconds()), muted: \(text(window.isOn(b)))")
        switch mode {
        case "reopen": let ok = await reopen(); say("reopened \(ok) after \(seconds())")
        case "shortcut": for _ in 0..<2 { let was = window.isOn(b); window.sendShortcut(to: pid); window.pause(0.7); say("shortcut: before \(text(was)), after \(text(window.isOn(b)))") }
        case "press":
            for _ in 0..<2 {
                window.press(b); window.pause(0.6)
                say("muted now: \(text(window.isOn(b))) | label: \(window.node(b).label) | a new search finds the same button: \(search(window.root(pid)).map { CFEqual($0, b) } ?? false)")
            }
        default: break
        }
    }
}
