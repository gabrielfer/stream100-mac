import AppKit

// The part that only talks to macOS. Which orders to give is decided in Spotify.swift, where the tests can check it.

/// The app on this Mac, through Apple Events.
final class RealSpotify: SpotifyApp, Sendable {
    var running: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: SpotifyControl.bundleID).isEmpty }
    func open(_ then: @escaping @MainActor () -> Void) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: SpotifyControl.bundleID) else { return }
        let c = NSWorkspace.OpenConfiguration(); c.activates = false
        NSWorkspace.shared.openApplication(at: app, configuration: c) { running, _ in
            guard running != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MainActor.assumeIsolated { if self.running { then() } } }   // it ignores commands while it loads
        }
    }
    func permission(ask: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: SpotifyControl.bundleID)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask)
    }
    func send(_ e: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        try? e.sendEvent(options: [.waitForReply, .neverInteract], timeout: 3).paramDescriptor(forKeyword: keyDirectObject)
    }
    func follow(played: @escaping @MainActor (Bool) -> Void, quit: @escaping @MainActor () -> Void) {
        // Spotify announces every play and pause to the whole Mac, so there is no need to ask from time to time.
        DistributedNotificationCenter.default().addObserver(forName: .init("com.spotify.client.PlaybackStateChanged"), object: nil, queue: .main) { n in
            let state = n.userInfo?["Player State"] as? String
            MainActor.assumeIsolated { played(state == "Playing") }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { n in
            guard (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == SpotifyControl.bundleID else { return }
            MainActor.assumeIsolated { quit() }
        }
    }
}

extension SpotifyControl {
    static var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil }
    static var running: Bool { RealSpotify().running }
    static func permission(ask: Bool) -> OSStatus { RealSpotify().permission(ask: ask) }
}
