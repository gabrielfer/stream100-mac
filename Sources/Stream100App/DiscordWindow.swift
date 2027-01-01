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
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, names, [], &out) == .success else { return .init() }
        return DiscordMute.node(out as? [Any] ?? [])
    }
    func isOn(_ e: AXUIElement) -> Bool? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v) == .success else { return nil }
        return DiscordMute.on(v)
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
    private static func path(_ pid: pid_t) -> String {
        var b = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &b, 4096) > 0 ? String(cString: b) : ""
    }
    static func findPID(current: pid_t) -> pid_t? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated }) else { return nil }
        return process(reported: app.processIdentifier, current: current, folder: app.bundleURL?.appendingPathComponent("Contents/MacOS/").path, path: path) {
            var pids = [pid_t](repeating: 0, count: 8192)
            let n = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
            return Array(pids.prefix(max(0, n)))
        }
    }
}
