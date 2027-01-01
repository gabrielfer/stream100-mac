import AppKit
import ApplicationServices

// The part that only talks to macOS. What to look for and what to do is decided in Discord.swift, where the tests can check it.

final class RealDiscordWindow: DiscordWindow {
    var allowed: Bool { AXIsProcessTrusted() }
    func pid(current: pid_t) -> pid_t? { DiscordMute.findPID(current: current) }
    func root(_ pid: pid_t) -> AXUIElement {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 1)
        // Discord (Electron) only builds its accessibility tree when an app asks for it.
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return root
    }
    func node(_ e: AXUIElement) -> DiscordMute.Node {
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, "AXDOMClassList", kAXChildrenAttribute] as CFArray
        var out: CFArray?; var n = DiscordMute.Node()
        guard AXUIElementCopyMultipleAttributeValues(e, names, [], &out) == .success, let v = out as? [Any], v.count == 6 else { return n }
        n.role = v[0] as? String ?? ""; n.subrole = v[1] as? String ?? ""
        n.label = [v[2] as? String, v[3] as? String].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        n.classes = v[4] as? [String] ?? []; n.children = v[5] as? [AXUIElement] ?? []
        return n
    }
    func isOn(_ e: AXUIElement) -> Bool? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v) == .success else { return nil }
        return (v as? NSNumber)?.boolValue ?? (v as? String).map { $0 == "1" }
    }
    func press(_ e: AXUIElement) { AXUIElementPerformAction(e, kAXPressAction as CFString) }
    /// ⌘⇧M, Discord's mute shortcut, delivered straight to it, without bringing its window to the front.
    func sendShortcut(to pid: pid_t) {
        guard pid > 0 else { return }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: 46, keyDown: down)
            e?.flags = [.maskCommand, .maskShift]; e?.postToPid(pid); usleep(20_000)
        }
    }
    func pause(_ seconds: TimeInterval) { usleep(UInt32(seconds * 1e6)) }
}

extension DiscordMute {
    static var allowed: Bool { AXIsProcessTrusted() }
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
    /// `--test-discord read|press|shortcut|reopen`: finds the button; "press" and "shortcut" mute and unmute right after.
    static func selfTest(press: Bool) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let d = DiscordMute(), t = Date()
        guard allowed else { return print("no Accessibility permission") }
        guard let b = d.locate(force: true) else { return print("button not found") }
        print(String(format: "found in %.2f s, muted: ", Date().timeIntervalSince(t)) + (d.window.isOn(b).map { "\($0)" } ?? "?"))
        if argument("--test-discord") == "reopen" {
            var result: Bool?; let start = Date()
            Task { result = await SystemActions.reopenDiscord().value }
            while result == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            return print("reopened \(result!) in \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
        }
        if argument("--test-discord") == "shortcut" {
            for _ in 0..<2 { let was = d.window.isOn(b); d.window.sendShortcut(to: d.pid); usleep(700_000); print("shortcut: before \(was.map { "\($0)" } ?? "?"), after \(d.window.isOn(b).map { "\($0)" } ?? "?")") }
            return
        }
        guard press else { return }
        for _ in 0..<2 { print("press:", AXUIElementPerformAction(b, kAXPressAction as CFString) == .success); usleep(600_000); print("muted now:", d.window.isOn(b).map { "\($0)" } ?? "reference lost", "| label:", d.window.node(b).label); let r = d.search(AXUIElementCreateApplication(d.pid)); print("  a new search finds the same button:", r.map { CFEqual($0, b) } ?? false) }
    }
}
