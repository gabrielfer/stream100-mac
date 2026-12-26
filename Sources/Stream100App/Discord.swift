import AppKit
import ApplicationServices

/// Presses Discord's own mute button, in the background, through macOS Accessibility.
/// It does not read messages: it only looks for the user panel and keeps a reference to the button.
final class DiscordMute {
    static let bundleID = "com.hnc.Discord"
    /// nil = unknown (Discord closed, window not found or no permission).
    private(set) var muted: Bool?
    var onChange: (() -> Void)?
    private let queue = DispatchQueue(label: "stream100.discord", qos: .userInitiated)
    private var button: AXUIElement?, pid: pid_t = 0, lastSearch = Date.distantPast, visited = 0
    static var allowed: Bool { AXIsProcessTrusted() }

    enum Outcome { case confirmed, blind, failed }
    /// true when the state was read from Discord itself; false when it is only the last known one.
    private(set) var visible = false
    private var pending: Bool?, requests = 0
    /// The state to show: the request in progress or the last one read.
    var state: Bool? { pending ?? muted }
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
                if read(b) == want { return finish(want, visible: true) { done(.confirmed) } }
                AXUIElementPerformAction(b, kAXPressAction as CFString)
                if settled(want) { return finish(want, visible: true) { done(.confirmed) } }
                sendShortcut()   // the button did not react
                if settled(want) { return finish(want, visible: true) { done(.confirmed) } }
                return finish(button.flatMap(read), visible: true) { done(.failed) }
            }
            // The window answers, but something open on top hides the button.
            guard pid > 0, visited > 50 else { return finish(nil, visible: false) { done(.failed) } }
            if assumed != want { sendShortcut() }
            finish(want, visible: false) { done(.blind) }
        }
    }
    /// Waits up to 0.6 s for Discord to show the requested state, looking for the button again if needed.
    private func settled(_ want: Bool) -> Bool {
        for k in 0..<6 {
            usleep(100_000)
            if k == 3 { button = nil }   // the reference may be stale
            if let b = locate(force: true), read(b) == want { return true }
        }
        return false
    }
    func refresh() {
        queue.async { [self] in
            if let b = locate(force: false) { return finish(read(b), visible: true) {} }
            // Hidden: the last known state counts. No window: unknown.
            let hidden = pid > 0 && visited > 50
            DispatchQueue.main.async { let old = (self.muted, self.visible); self.visible = false; if !hidden { self.muted = nil }; if old != (self.muted, false) { self.onChange?() } }
        }
    }
    private func finish(_ state: Bool?, visible v: Bool, _ then: @escaping () -> Void) {
        DispatchQueue.main.async { let new = state != self.muted || v != self.visible; self.muted = state; self.visible = v; then(); if new { self.onChange?() } }
    }

    /// `--test-discord read|press|shortcut|reopen`: finds the button; "press" and "shortcut" mute and unmute right after.
    static func selfTest(press: Bool) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let d = DiscordMute(), t = Date()
        guard allowed else { return print("no Accessibility permission") }
        guard let b = d.locate(force: true) else { return print("button not found") }
        print(String(format: "found in %.2f s, muted: ", Date().timeIntervalSince(t)) + (d.read(b).map { "\($0)" } ?? "?"))
        if argument("--test-discord") == "reopen" {
            var result: Bool?; let start = Date()
            Task { result = await SystemActions.reopenDiscord().value }
            while result == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            return print("reopened \(result!) in \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
        }
        if argument("--test-discord") == "shortcut" {
            for _ in 0..<2 { let was = d.read(b); d.sendShortcut(); usleep(700_000); print("shortcut: before \(was.map { "\($0)" } ?? "?"), after \(d.read(b).map { "\($0)" } ?? "?")") }
            return
        }
        guard press else { return }
        for _ in 0..<2 { print("press:", AXUIElementPerformAction(b, kAXPressAction as CFString) == .success); usleep(600_000); print("muted now:", d.read(b).map { "\($0)" } ?? "reference lost", "| label:", d.node(b).label); let r = d.search(AXUIElementCreateApplication(d.pid)); print("  a new search finds the same button:", r.map { CFEqual($0, b) } ?? false) }
    }

    /// ⌘⇧M, Discord's mute shortcut, delivered straight to it, without bringing its window to the front.
    private func sendShortcut() {
        guard pid > 0 else { return }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: 46, keyDown: down)
            e?.flags = [.maskCommand, .maskShift]; e?.postToPid(pid); usleep(20_000)
        }
    }

    private static func path(_ pid: pid_t) -> String {
        var b = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &b, 4096) > 0 ? String(cString: b) : ""
    }
    /// Discord restarts itself while opening and macOS sometimes reports pid -1; in that case, look it up by path.
    static func findPID(current: pid_t) -> pid_t? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated }) else { return nil }
        if app.processIdentifier > 0 { return app.processIdentifier }
        guard let dir = app.bundleURL?.appendingPathComponent("Contents/MacOS/").path else { return nil }
        if current > 0, path(current).hasPrefix(dir) { return current }
        var pids = [pid_t](repeating: 0, count: 8192)
        let n = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        return pids.prefix(max(0, n)).first { $0 > 0 && path($0).hasPrefix(dir) }
    }

    private func locate(force: Bool) -> AXUIElement? {
        guard Self.allowed, let now = Self.findPID(current: pid) else { button = nil; pid = 0; return nil }
        if now != pid { pid = now; button = nil }
        if pretendHidden { button = nil; visited = 100; return nil }
        // Look again every 5 s even if the reference still answers: it may belong to a screen that is gone.
        let age = Date().timeIntervalSince(lastSearch)
        if let b = button, read(b) != nil, force || age < 5 { return b }
        button = nil
        guard force || age > 2 else { return nil }
        lastSearch = Date()
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 1)
        // Discord (Electron) only builds its accessibility tree when an app asks for it.
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        for attempt in 0..<(force ? 6 : 1) {
            if attempt > 0 { usleep(300_000) }
            if let b = search(root) { button = b; return b }
            // The window is built and the button is not in it (a Discord panel open on top hides the rest): do not insist.
            if visited > 50 { break }
        }
        return nil
    }
    private struct Node { var role = "", subrole = "", label = "", classes: [String] = [], children: [AXUIElement] = [] }
    private func node(_ e: AXUIElement) -> Node {
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, "AXDOMClassList", kAXChildrenAttribute] as CFArray
        var out: CFArray?; var n = Node()
        guard AXUIElementCopyMultipleAttributeValues(e, names, [], &out) == .success, let v = out as? [Any], v.count == 6 else { return n }
        n.role = v[0] as? String ?? ""; n.subrole = v[1] as? String ?? ""
        n.label = [v[2] as? String, v[3] as? String].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        n.classes = v[4] as? [String] ?? []; n.children = v[5] as? [AXUIElement] ?? []
        return n
    }
    /// Breadth-first down to the user panel (class "panels…"); inside it, the last two switches are mute and deafen.
    private func search(_ root: AXUIElement) -> AXUIElement? {
        var queue = [root], i = 0
        defer { visited = i }
        while i < queue.count, i < 8000 {
            let n = node(queue[i]); i += 1
            if n.classes.contains(where: { $0.hasPrefix("panels") }) {
                var stack = Array(n.children.reversed()), switches: [(AXUIElement, String)] = [], seen = 0
                while let e = stack.popLast(), seen < 500 {
                    let c = node(e); seen += 1
                    if c.role == kAXCheckBoxRole || c.subrole == "AXSwitch" { switches.append((e, c.label)) }
                    stack += c.children.reversed()
                }
                if argument("--simulate") != nil || argument("--test-discord") != nil { print("  Discord panel: \(switches.map(\.1)) in \(i) nodes") }
                // How Discord labels the button in English and in Portuguese.
                let names = ["mute", "unmute", "silenciar", "mudo", "desativar microfone", "ativar microfone"]
                return switches.first { s in names.contains { s.1.lowercased().hasPrefix($0) } }?.0 ?? (switches.count >= 2 ? switches[switches.count - 2].0 : nil)
            }
            queue += n.children
        }
        if argument("--simulate") != nil || argument("--test-discord") != nil { print("  Discord panel not found in \(i) nodes") }
        return nil
    }
    private func read(_ e: AXUIElement) -> Bool? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v) == .success else { return nil }
        return (v as? NSNumber)?.boolValue ?? (v as? String).map { $0 == "1" }
    }
}
