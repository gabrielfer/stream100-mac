import AppKit
import CoreAudio
import SwiftUI
import XCTest
@testable import Stream100App

/// The edge with macOS: how its answers are read, and the notices it sends.
@MainActor final class MacTests: XCTestCase {
    private let apps = NotificationCenter(), mac = NotificationCenter()   // not the real ones: a notice sent there would reach the app in use
    private var finder: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first }

    // MARK: the rest of the Mac
    func testTheAppInFront() throws {
        let desk = RealDesk(apps: apps, mac: mac), finder = try XCTUnwrap(finder); var seen: [String] = []
        desk.followForeground { seen.append($0.bundleID) }; seen = []
        let tell = { [apps] (a: NSRunningApplication?) in apps.post(name: NSWorkspace.didActivateApplicationNotification, object: nil, userInfo: a.map { [NSWorkspace.applicationUserInfoKey: $0] }) }
        tell(finder); tell(.current); tell(nil); XCTAssertEqual(seen, ["com.apple.finder"], "not Stream 100 itself, which comes to the front to be set up")
    }
    func testLockingTheMac() {
        var seen: [Bool] = []; RealDesk(apps: apps, mac: mac).followLock { seen.append($0) }
        for n in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked", "something else"] { mac.post(name: .init(n), object: nil) }; XCTAssertEqual(seen, [true, false])
    }
    func testThePagesOfSystemSettings() {
        XCTAssertEqual([Privacy.recording, .microphone, .automation].map(\.page.absoluteString), ["ScreenCapture", "Microphone", "Automation"].map { "x-apple.systempreferences:com.apple.preference.security?Privacy_" + $0 })
    }
    func testWhatIsOnlyRead() {
        let desk = RealDesk(apps: apps, mac: mac); XCTAssertEqual(desk.canType, AXIsProcessTrusted()); XCTAssertEqual(desk.hasSpotify, NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client") != nil); XCTAssertFalse(desk.opensAtLogin, "the tests are not the app")
        desk.open(link: "file:///etc/hosts"); let p = DiscordMute.findPID(current: 0); XCTAssertTrue(p == nil || p! > 0); _ = RealSpotify(apps: apps, mac: mac).running
    }
    func testWithoutAWindowTheAppLeavesTheDock() async {   // ⌘W keeps it in the menu bar only
        MainWindow.followDock(); let first = Robot(Text("x")), second = Robot(Text("y")); NSApp.setActivationPolicy(.prohibited)
        first.close(); await first.settle(); XCTAssertEqual(NSApp.activationPolicy(), .prohibited, "there is still a window"); second.close(); await eventually("only in the menu bar") { NSApp.activationPolicy() == .accessory }; NSApp.setActivationPolicy(.prohibited)
    }
    func testOpeningAgainAndQuitting() async {
        let app = AppDelegate(), c = Controller(config: .initial(), mac: FakeSound(), device: FakeSurface(), desk: FakeDesk(), discord: DiscordMute(FakeDiscord()), spotify: SpotifyControl(FakeSpotify()), obs: OBSClient()); var shown = 0; app.controller = { c }; app.showWindow = { shown += 1 }
        let icon = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 20, height: 20), styleMask: .borderless, backing: .buffered, defer: false); icon.isReleasedWhenClosed = false; icon.orderBack(nil); defer { icon.close() }; XCTAssertTrue(icon.isVisible && NSApp.windows.contains(icon))
        XCTAssertFalse(app.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared), "it goes on in the menu bar"); XCTAssertFalse(app.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true)); XCTAssertEqual(shown, 1, "the menu bar icon is not a window"); XCTAssertFalse(MainWindow.inUse(NSApp.windows)); XCTAssertFalse(RealDesk(apps: apps, mac: mac).windowOpen)
        let r = Robot(Text("x")); XCTAssertTrue(app.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true)); XCTAssertEqual(shown, 1); XCTAssertTrue(MainWindow.inUse(NSApp.windows)); XCTAssertTrue(RealDesk(apps: apps, mac: mac).windowOpen); r.close()
        let n = Notification(name: .init("x")); c.start(); app.applicationDidBecomeActive(n); XCTAssertTrue(c.audio.permission); try? FileManager.default.removeItem(at: Config.file); app.applicationWillTerminate(n); XCTAssertTrue(FileManager.default.fileExists(atPath: Config.file.path), "saved on the way out"); XCTAssertFalse((c.device as! FakeSurface).running)
        try? FileManager.default.removeItem(at: Config.folder)
    }
    func testAnAppOnTheDisk() throws {
        let a = try XCTUnwrap(AppRef(at: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))); XCTAssertEqual(a.bundleID, "com.apple.finder"); XCTAssertFalse(a.name.isEmpty || a.name.hasSuffix(".app")); XCTAssertNil(AppRef(at: URL(fileURLWithPath: "/tmp")))
    }

    // MARK: Discord
    func testReadingAnItemOfTheWindow() {
        let child = AXUIElementCreateApplication(1), missing = NSNull()
        let n = DiscordMute.node(["AXCheckBox", "AXSwitch", "Mute", "Title", ["a", "b"], [child]]); XCTAssertEqual([n.role, n.subrole, n.label] + n.classes, ["AXCheckBox", "AXSwitch", "Mute", "a", "b"]); XCTAssertEqual(n.children.count, 1)
        XCTAssertEqual(DiscordMute.node(["", "", "", "Title", missing, missing]).label, "Title", "some only have a title"); let none = DiscordMute.node([missing, missing, missing, missing, missing, missing]); XCTAssertEqual(none.role + none.label, ""); XCTAssertTrue(none.children.isEmpty); XCTAssertTrue(DiscordMute.node([]).children.isEmpty)
        XCTAssertEqual([1 as Any, 0, "1", "0"].map(DiscordMute.on), [true, false, true, false]); XCTAssertNil(DiscordMute.on(nil)); XCTAssertNil(DiscordMute.on(missing))
    }
    func testAWindowThatCannotBeRead() {
        let w = RealDiscordWindow(), nobody = AXUIElementCreateApplication(-5); XCTAssertEqual(w.node(nobody).role, ""); XCTAssertNil(w.isOn(nobody)); w.press(nobody); w.sendShortcut(to: 0); w.pause(0); XCTAssertEqual(w.allowed, AXIsProcessTrusted())
    }
    func testFindingTheProcess() {
        let paths: [pid_t: String] = [5: "/Apps/Other.app/x", 6: "/Apps/Chat.app/Contents/MacOS/Chat", 7: "/Apps/Chat.app/Contents/MacOS/Chat"]
        func find(_ reported: pid_t, current: pid_t = 0, folder: String? = "/Apps/Chat.app/Contents/MacOS/") -> pid_t? { DiscordMute.process(reported: reported, current: current, folder: folder, path: { paths[$0] ?? "" }, all: { [0, 5, 6, 7] }) }
        XCTAssertEqual(find(9), 9); XCTAssertEqual(find(-1), 6, "macOS did not say which one"); XCTAssertEqual(find(-1, current: 7), 7, "stays with the one it knows"); XCTAssertEqual(find(-1, current: 5), 6, "that number now belongs to another app"); XCTAssertNil(find(-1, folder: nil)); XCTAssertNil(find(-1, folder: "/Gone/"))
    }
    func testReopening() async {
        var log: [String] = [], pid: pid_t? = 10, left = 3, opensAt = 2
        func run() async -> Bool { await Reopening(pid: { pid }, quit: { log.append("quit \($0)") }, alive: { _ in left -= 1; return left >= 0 }, open: { log.append("open"); opensAt -= 1; if opensAt == 0 { pid = 11 } }, wait: { _ in }).run() }
        var ok = await run(); XCTAssertTrue(ok); XCTAssertEqual(log, ["quit 10", "open", "open"], "insists while macOS refuses")
        log = []; left = 1000; ok = await run(); XCTAssertFalse(ok); XCTAssertEqual(log, ["quit 11"], "still open: a second one is not opened")
        log = []; left = 0; opensAt = -1; ok = await run(); XCTAssertFalse(ok); XCTAssertEqual(log.count, 9, "gives up in the end"); pid = nil; log = []; ok = await run(); XCTAssertFalse(ok); XCTAssertEqual(log, [], "it is not open")
    }
    func testTheCheckByHand() async {
        let w = FakeDiscord(), d = DiscordMute(w); var said: [String] = []; func run(_ mode: String) async { said = []; await d.selfTest(mode, reopen: { true }) { said.append($0) } }
        await run("read"); XCTAssertEqual(said.count, 1); XCTAssertTrue(said[0].hasSuffix("muted: false")); XCTAssertEqual(w.log, [], "reading presses nothing")
        await run("press"); XCTAssertEqual(said.dropFirst(), ["muted now: true | label: Mute | a new search finds the same button: true", "muted now: false | label: Mute | a new search finds the same button: true"]); XCTAssertEqual(w.muted, false, "as it was before")
        await run("shortcut"); XCTAssertEqual(said.dropFirst(), ["shortcut: before false, after true", "shortcut: before true, after false"]); await run("reopen"); XCTAssertTrue(said.last!.hasPrefix("reopened true"))
        w.hidePanel(); w.items[FakeDiscord.mute] = nil; await run("read"); XCTAssertEqual(said, ["button not found"]); w.allowed = false; await run("read"); XCTAssertEqual(said, ["no Accessibility permission"])
    }

    // MARK: Spotify
    func testWhatSpotifyAnnounces() throws {
        let s = RealSpotify(apps: apps, mac: mac); var seen: [String] = []; s.follow(played: { seen.append("\($0)") }, quit: { seen.append("quit") })
        for state in ["Playing", "Paused"] { mac.post(name: .init("com.spotify.client.PlaybackStateChanged"), object: nil, userInfo: ["Player State": state]) }; mac.post(name: .init("com.spotify.client.PlaybackStateChanged"), object: nil)
        apps.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil, userInfo: [NSWorkspace.applicationUserInfoKey: try XCTUnwrap(finder)]); XCTAssertEqual(seen, ["true", "false", "false"], "another app quitting says nothing")
    }
}

/// The checks by hand (`--test-…`) on a Mac that exists only here. They end up changing nothing.
@MainActor final class SelfTestTests: XCTestCase {
    private let mac = FakeSound()
    private var said: [String] = [], waited = 0.0, onWait: () -> Void = {}
    private func test(tone: @escaping () -> Tone? = { nil }) -> SelfTest { SelfTest(mac: mac, say: { [unowned self] in said.append($0) }, wait: { [unowned self] in waited += $0; onWait() }, tone: tone) }
    /// Stream 100 itself, which is what the checks listen to.
    private func launchMe() { let o = mac.launch("me"); mac.running[o]!.pid = getpid() }

    func testTheTone() {
        let d = [UInt8](Tone.wave(seconds: 1, rate: 1000)); XCTAssertEqual(d.count, 44 + 2000); XCTAssertEqual(String(decoding: d[0..<4] + d[8..<16] + d[36..<40], as: UTF8.self), "RIFFWAVEfmt data"); XCTAssertEqual(Int(d[40]) | Int(d[41]) << 8, 2000)
        let samples = stride(from: 44, to: d.count, by: 2).map { Int16(bitPattern: UInt16(d[$0]) | UInt16(d[$0 + 1]) << 8) }; XCTAssertLessThanOrEqual(samples.map { abs(Int($0)) }.max()!, 1000, "quiet"); XCTAssertGreaterThan(samples.max()!, 900)
    }
    func testAudio() {
        launchMe(); var stopped = false
        mac.prepare = { r in r.peaks = (0.5, 0) }
        test { [mac] in let o = mac.launch("tone"); return Tone(pid: mac.running[o]!.pid) { stopped = true } }.audio()
        XCTAssertEqual(said.first, "permission: true"); XCTAssertEqual(said.dropFirst().map { $0.prefix(9) }, ["gain 1.00", "gain 0.25", "gain 0.00", "gain 1.00"]); XCTAssertTrue(stopped)
        XCTAssertEqual(mac.routes.map(\.mix), [true, false]); XCTAssertEqual(mac.routes.map(\.objects), [[101], [100]], "the tone goes through a route, and what comes out is measured"); XCTAssertEqual(mac.routes.map(\.output), ["uid-10", "uid-10"])
    }
    func testAudioThatCannotBeTested() {
        test().audio(); XCTAssertEqual(said.last, "could not play the tone"); var stopped = 0; let tone = { Tone(pid: 1000) { stopped += 1 } }
        test(tone: tone).audio(); XCTAssertEqual(said.last, "could not create the route"); XCTAssertGreaterThan(waited, 2.9, "gives the tone time to start")
        mac.launch("tone"); test(tone: tone).audio(); XCTAssertEqual(said.last, "could not create the meter"); XCTAssertEqual(stopped, 2, "the tone never stays playing"); mac.canRecordApps = false; test(tone: tone).audio(); XCTAssertEqual(said.last, "permission: false")
    }
    func testMeasuring() {
        launchMe(); let music = mac.launch("music", "Music"); mac.launch("quiet", plays: false); mac.launch("helper", "Helper", helperOf: mac.running[music]!.pid)
        onWait = { [mac] in mac.routes.first?.peaks = (0.25, 0.5) }; test().measure(1, series: true)
        XCTAssertEqual(mac.routes.map(\.objects), [[101], [103]], "only what plays, without Stream 100"); XCTAssertTrue(mac.routes.allSatisfy { !$0.mix && $0.running }, "measuring changes nothing"); XCTAssertEqual(said.first, "output: 48000.0 Hz")
        XCTAssertTrue(said.contains { $0.hasPrefix("peak 0.5000  average 0.5000") && $0.hasSuffix("(owner: Music)") }); XCTAssertTrue(said.contains { $0.hasPrefix("peak 0.0000") }); XCTAssertEqual(said.filter { $0.hasPrefix("   ") }.map { $0.split(separator: " ").count }, [10, 10])
        said = []; mac.refusesRoutes = true; test().measure(1, series: false); XCTAssertEqual(said.filter { $0.hasPrefix("not measured") }.count, 2); said = []; mac.canRecordApps = false; test().measure(1, series: false); XCTAssertEqual(said, ["no permission or no output"])
    }
    func testCallMode() {
        test().call(3); XCTAssertEqual(said, ["open: true", "closed"]); XCTAssertEqual(mac.meters.map(\.device), [FakeSound.wireless]); XCTAssertEqual(waited, 4)
        mac.gear[FakeSound.wireless] = nil; test().call(3); XCTAssertEqual(said.last, "no Bluetooth microphone", "headphones without one do not count")
    }
    func testMuting() {
        test().mute("Mac"); XCTAssertEqual(said.count, 3); XCTAssertTrue(said[0].contains("main: Desk mic")); XCTAssertEqual(said.suffix(2), ["asked for mute true: Mac true | main false", "asked for mute false: Mac false | main false"]); XCTAssertEqual(mac.gear[FakeSound.builtIn]?.mute, 0)
        test().mute("Desk"); XCTAssertEqual(said.last, "no other microphone with that name", "never the one in use")
    }
    func testTheWatchdog() {
        launchMe(); mac.launch("music", "Music"); test().route("music"); XCTAssertEqual(said.map { $0.prefix { $0 != ":" } }, ["normal 50%", "stall", "stop", "lose", "100%", "0%", "50% without failures", "done"])
        XCTAssertGreaterThan(mac.routes.filter { $0.objects == [101] && $0.mix }.count, 1, "a stuck route was replaced")
        mac.running[100] = nil; test().route("music"); XCTAssertEqual(said.last, "could not create the meter")
    }
    func testSpotify() {
        let player = FakeSpotify(); player.playing = true; let s = SpotifyControl(player); onWait = { RunLoop.main.run(until: Date() + 0.03) }
        test().spotify(s); XCTAssertEqual(said.first, "running true"); XCTAssertEqual(said.last, "done"); XCTAssertEqual(player.log.filter { $0 != "ask" }, ["pShu true", "pShu false", "pRep true", "pRep false", "PlPs", "PlPs"], "each one is put back")
        said = []; player.answer = OSStatus(errAEEventNotPermitted); test().spotify(s); XCTAssertEqual(said.last, "stopped")
    }
    func testWhatTheAppWasOpenedFor() {
        for (a, job) in [("", .app), ("--config x", .app), ("--test-hotkey", .hotkey), ("--test-spotify", .spotify), ("--test-audio", .audio), ("--test-route music", .route("music")), ("--test-call-mode 7", .callMode(7)), ("--test-call-mode x", .callMode(3)),
                         ("--test-mute Desk", .mute("Desk")), ("--measure", .measure(5, series: false)), ("--measure 9 --series", .measure(9, series: true)), ("--test-discord read", .discord("read")), ("--test-discord", .app)] as [(String, Job)] {
            XCTAssertEqual(Job(["Stream100"] + a.split(separator: " ").map(String.init)), job, a)
        }
    }
}
