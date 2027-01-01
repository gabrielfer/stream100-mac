import AppKit
import CoreAudio
import XCTest
@testable import Stream100App
@testable import Stream100Kit

/// What each knob and button does, and what the device shows, from the event to the bytes.
@MainActor final class ControllerTests: XCTestCase {
    private let mac = FakeSound(), clock = Clock(), device = FakeSurface(), desk = FakeDesk(), window = FakeDiscord(), player = FakeSpotify()
    private let music = AppRef(bundleID: "music", name: "Music"), game = AppRef(bundleID: "game", name: "Game")
    private typealias Mac = FakeSound
    private var c: Controller!

    override func setUp() async throws {
        try XCTSkipIf(!Config.folder.path.contains("stream100-tests"), "never with the user's layout")
        mac.launch("music", "Music"); mac.launch("game", "Game"); player.running = false   // or it would answer in the middle of a test
    }
    override func tearDown() async throws { c = nil; try? FileManager.default.removeItem(at: Config.folder) }

    /// Knobs: the Mac, the microphone, Music and a crossfader between Music and Game.
    private func start(_ buttons: [ButtonAction] = [], _ edit: (inout Config) -> Void = { _ in }) {
        var page = Page(name: "Main"); for (i, t) in [.system, .microphone, .apps([music]), .crossfade(music, game)].enumerated() as EnumeratedSequence<[DialTarget]> { page.dials[i].target = t }
        for (i, a) in buttons.enumerated() { page.buttons[i].action = a }
        let p = Profile(pages: [page]); var config = Config(profiles: [p], active: p.id); edit(&config); open(config)
    }
    private func open(_ config: Config) {
        let clock = clock, obs = OBSClient(); obs.password = { "secret" }
        c = Controller(config: config, mac: mac, device: device, desk: desk, discord: DiscordMute(window, clock: { clock.now }), spotify: SpotifyControl(player), obs: obs, clock: { clock.now })
    }
    private func press(_ b: Int) { c.handle(.button(b, down: true)); c.handle(.button(b, down: false)) }
    private func volume(_ id: String) -> Double { c.audio.volume(id).volume }

    // MARK: knobs
    func testTurning() {
        start(); c.handle(.turn(knob: 0, steps: 60)); XCTAssertEqual(c.audio.systemVolume, 0.6, accuracy: 1e-9)
        c.handle(.turn(knob: 1, steps: -300)); XCTAssertEqual(c.audio.micVolume, 0.5, accuracy: 1e-9)
        c.handle(.turn(knob: 2, steps: -300)); XCTAssertEqual(volume("music"), 0.5); XCTAssertEqual(volume("game"), 1)
    }
    func testSlowTurningAddsUp() {
        start { $0.appVolumes["music"] = AppVolume(volume: 0.5) }
        for _ in 0..<6 { c.handle(.turn(knob: 2, steps: 1)); clock.pass(0.1) }
        XCTAssertEqual(volume("music"), 0.51, accuracy: 1e-9, "each count is rounded, but the sum is not")
        clock.pass(2); c.audio.set("music", AppVolume(volume: 0.2)); c.handle(.turn(knob: 2, steps: 6)); XCTAssertEqual(volume("music"), 0.21, accuracy: 1e-9, "after a pause it starts from the real volume")
    }
    func testCrossfader() {
        start(); XCTAssertEqual(c.state(3).volume, 0.5); c.handle(.turn(knob: 3, steps: 150)); XCTAssertEqual(volume("music"), 0.5); XCTAssertEqual(volume("game"), 1); XCTAssertEqual(c.volumeText(3), "50 | 100")
        c.handle(.knob(3, down: true)); XCTAssertEqual(c.state(3).volume, 0.5, "pressing goes back to the middle"); XCTAssertEqual(volume("music"), 1)
        c.audio.set("music", AppVolume(muted: true)); XCTAssertFalse(c.state(3).muted); c.audio.set("game", AppVolume(muted: true)); XCTAssertTrue(c.state(3).muted, "only when both are"); c.audio.set("music", AppVolume())
        c.editPage { $0.dials[3].target = .crossfade(music, nil) }; XCTAssertFalse(c.state(3).available); c.setVolume(3, 0); XCTAssertEqual(volume("music"), 1)
    }
    func testPressingMutes() {
        start(); for k in 0..<3 { c.handle(.knob(k, down: true)); c.handle(.knob(k, down: false)); XCTAssertTrue(c.state(k).muted, "knob \(k)") }
        XCTAssertTrue(c.audio.systemMuted); XCTAssertTrue(c.audio.micMuted); XCTAssertTrue(c.audio.volume("music").muted); XCTAssertFalse(c.audio.volume("game").muted)
        for k in 0..<3 { c.handle(.knob(k, down: true)); XCTAssertFalse(c.state(k).muted, "knob \(k)") }
    }
    func testAnEmptyKnobDoesNothing() {
        start { $0.profiles[0].pages[0].dials[0].target = .none; $0.profiles[0].pages[0].dials[1].target = .obs("Mic"); $0.profiles[0].pages[0].dials[2].target = .foreground }
        for k in 0..<3 { XCTAssertFalse(c.state(k).available); c.handle(.turn(knob: k, steps: 90)); c.handle(.knob(k, down: true)); c.setVolume(k, 0.1) }
        XCTAssertEqual(c.audio.systemVolume, 0.5); XCTAssertTrue(c.audio.volumes.isEmpty)
    }
    func testTheAppInFront() {
        start { $0.profiles[0].pages[0].dials[0].target = .foreground }; XCTAssertEqual(c.dialLabel(0), "Focused app")
        desk.front!(game); XCTAssertEqual(c.dialLabel(0), "Game"); c.handle(.turn(knob: 0, steps: -60)); XCTAssertEqual(volume("game"), 0.9, accuracy: 1e-9)
        desk.front!(music); XCTAssertEqual(c.state(0).volume, 1)
    }
    func testAllOtherApps() {
        mac.launch("chat", "Chat"); mac.launch("agent", regular: false)
        start { $0.profiles[0].pages[0].dials[0].target = .others; $0.profiles[0].pages[0].dials[3].target = .none; var p = Page(); p.dials[0].target = .apps([AppRef(bundleID: "game", name: "Game")]); $0.profiles[0].pages.append(p) }
        XCTAssertEqual(c.appIDs(.others), ["chat"], "not Music or Game, which have a knob on some page, nor what has no window")
        c.handle(.turn(knob: 0, steps: -60)); XCTAssertEqual(c.audio.volumes.keys.sorted(), ["chat"])
    }

    // MARK: buttons
    func testMuteButtons() {
        start([.muteDial(2), .muteMicrophone, .muteSystem, .muteAll])
        let on = { [unowned self] in c.page.buttons.map { c.isActive($0.action) } }
        press(0); XCTAssertEqual(on(), [true, false, false, false]); press(1); press(2); XCTAssertEqual(on(), [true, true, true, true]); press(3); XCTAssertEqual(on(), [true, false, false, false])
        press(1); press(3); XCTAssertTrue(c.audio.systemMuted && c.audio.micMuted, "with only one muted, it mutes the other")
    }
    func testHoldingAButton() {
        start([.pushToTalk, .pushToMute]); c.audio.setMic(muted: true)
        c.handle(.button(0, down: true)); XCTAssertFalse(c.audio.micMuted); c.handle(.button(0, down: false)); XCTAssertTrue(c.audio.micMuted)
        c.audio.setMic(muted: false); c.handle(.button(1, down: true)); XCTAssertTrue(c.audio.micMuted); c.handle(.button(1, down: false)); XCTAssertFalse(c.audio.micMuted)
        c.handle(.button(1, down: false)); XCTAssertFalse(c.audio.micMuted, "a release without a press")
    }
    func testSolo() {
        start([.solo(2), .solo(0)]); press(0); XCTAssertEqual(c.soloDial, 2); XCTAssertTrue(c.isActive(.solo(2)))
        XCTAssertEqual(mac.routes.last { $0.objects == [101] }?.gain, 0); XCTAssertEqual(mac.routes.last { $0.objects == [100] }?.gain, 1)
        press(0); XCTAssertNil(c.soloDial); XCTAssertEqual(mac.routes.last { $0.objects == [101] }?.gain, 1); press(1); XCTAssertNil(c.soloDial, "the Mac's volume is not an app")
    }
    func testPages() {
        let other = Page(name: "Games"), work = Profile(name: "Work")
        start([.nextPage, .previousPage, .goToPage(other.id), .switchProfile(work.id)]) { $0.profiles[0].pages.append(other); $0.profiles.append(work) }
        XCTAssertEqual([2, 3].map(c.buttonLabel), ["Games", "Work"])
        press(0); XCTAssertEqual(c.pageIndex, 1); c.run(.nextPage); XCTAssertEqual(c.pageIndex, 0); press(1); XCTAssertEqual(c.pageIndex, 1); c.run(.previousPage); XCTAssertEqual(c.pageIndex, 0)
        press(2); XCTAssertEqual(c.pageIndex, 1); c.run(.goToPage(UUID())); c.run(.goToPage(nil)); XCTAssertEqual(c.pageIndex, 1); c.pageIndex = 0
        press(3); XCTAssertEqual(c.profile.name, "Work"); c.run(.switchProfile(nil)); c.run(.switchProfile(UUID())); XCTAssertEqual(c.profile.name, "Work")
    }
    func testOrdersToTheMac() {
        start(); for a in [.playPause, .nextTrack, .previousTrack, .hotkey(Hotkey(keyCode: 80)), .launch("/Some.app"), .url("example.com"), .launch(""), .url(""), .none] as [ButtonAction] { c.run(a); c.run(a, down: false) }
        XCTAssertEqual(desk.orders, ["playPause", "next", "previous", "press 80", "open /Some.app", "browse example.com"], "once per press, and nothing for the empty ones")
    }
    func testSpotify() async {
        player.running = true; start([.spotify(.shuffle), .spotify(.repeating)]); press(0); await eventually("shuffling") { c.isActive(.spotify(.shuffle)) }; XCTAssertFalse(c.isActive(.spotify(.repeating))); XCTAssertFalse(c.isActive(.spotify(.next)))
    }
    func testOBS() async throws {
        let server = try FakeOBS(password: "secret"); defer { server.stop() }
        start([.obs(.toggleStream), .obs(.toggleRecord), .obs(.scene("Break")), .obs(.toggleMute("Mic"))]) { $0.profiles[0].pages[0].dials[0].target = .obs("Mic"); $0.settings.obsEnabled = true; $0.settings.obsPort = server.port }
        c.start(); defer { c.shutdown() }
        await eventually("connected") { c.obs.connected && c.state(0).available }; XCTAssertFalse((0..<4).contains { c.isActive(c.page.buttons[$0].action) })
        for b in 0..<4 { press(b) }; await eventually("all on") { (0..<4).allSatisfy { c.isActive(c.page.buttons[$0].action) } }
        c.handle(.knob(0, down: true)); await eventually("the knob mutes too") { !c.state(0).muted }; c.handle(.turn(knob: 0, steps: -300)); await eventually("volume") { server.volume("Mic") == 0.125 }
        c.reconnectOBS(); XCTAssertFalse(c.obs.connected); await eventually("connected again") { c.obs.connected }
    }

    // MARK: Discord
    func testDiscordConfirmsTheMute() async {
        start([.muteDiscord]); press(0); XCTAssertTrue(c.isActive(.muteDiscord), "the light answers right away")
        await eventually("muted there") { c.discord.muted == true }; XCTAssertNil(c.hold.mic); XCTAssertFalse(c.audio.micMuted, "other apps still hear the user")
        press(0); await eventually("unmuted") { c.discord.muted == false }; XCTAssertFalse(c.isActive(.muteDiscord))
    }
    func testAHiddenDiscordMutesTheMicrophoneInstead() async {
        window.hidePanel(); start([.muteDiscord]); press(0); await eventually("microphone muted") { c.hold.active }; XCTAssertTrue(c.audio.micMuted); XCTAssertEqual(desk.orders, [])
        XCTAssertEqual(Config.load().heldMic, "uid-20", "already saved, in case the app closes")
        window.showPanel(); clock.pass(6); c.tick(); await eventually("handed over to Discord") { c.hold.mic == nil }; XCTAssertFalse(c.audio.micMuted); XCTAssertTrue(c.isActive(.muteDiscord))
    }
    func testDiscordComesBackUnmuted() async {
        window.hidePanel(); window.shortcutWorks = false; start([.muteDiscord]); press(0); await eventually("microphone muted") { c.hold.active }
        window.showPanel(); clock.pass(6); c.tick(); await eventually("asked again, now for sure") { window.muted == true && c.hold.mic == nil }
    }
    func testUnmutingGivesTheMicrophoneBack() async {
        window.hidePanel(); start([.muteDiscord]); press(0); await eventually("microphone muted") { c.hold.active }; press(0); await eventually("released") { c.hold.mic == nil }; XCTAssertFalse(c.audio.micMuted)
    }
    func testWithoutAccessibility() async { window.allowed = false; start([.muteDiscord]); press(0); await eventually("asked") { desk.orders == ["ask for Accessibility"] }; XCTAssertTrue(c.hold.active) }
    func testAMuteSurvivesARestart() async {
        window.hidePanel(); start([.muteDiscord]); press(0); await eventually("microphone muted") { c.hold.active }; c.shutdown(); c = nil
        open(Config.load()); XCTAssertTrue(c.isActive(.muteDiscord)); press(0); await eventually("released") { c.hold.mic == nil }; XCTAssertFalse(c.audio.micMuted)
    }

    // MARK: layout
    func testEditingPagesAndProfiles() {
        start(); c.addPage(); XCTAssertEqual(c.pageIndex, 1); XCTAssertEqual(c.page.name, "Page 2"); c.deletePage(); XCTAssertEqual(c.pageIndex, 0); c.deletePage(); XCTAssertEqual(c.profile.pages.count, 1, "never without a page")
        c.addProfile(copying: true); XCTAssertEqual(c.profile.name, "Default copy"); XCTAssertEqual(c.page.dials[0].target, .system); c.addProfile(copying: false); XCTAssertEqual(c.profile.name, "Profile 3"); XCTAssertEqual(c.page.dials[0].target, .none)
        XCTAssertEqual(Set(c.config.profiles.map(\.id)).count, 3); c.deleteProfile(); c.deleteProfile(); c.deleteProfile(); XCTAssertEqual(c.config.profiles.count, 1, "never without a profile"); XCTAssertEqual(c.config.active, c.config.profiles[0].id)
        c.editProfile { $0.pages = [Page(), Page()] }; c.pageIndex = 1; c.editProfile { $0.pages.removeLast() }; XCTAssertEqual(c.pageIndex, 0)
    }
    func testIsSavedByItself() async {
        start(); c.editPage { $0.dials[0].label = "Speakers" }; await eventually("layout saved") { Config.load().profiles[0].pages[0].dials[0].label == "Speakers" }
        c.handle(.turn(knob: 2, steps: -300)); await eventually("volumes saved") { Config.load().appVolumes == ["music": AppVolume(volume: 0.5)] }; XCTAssertEqual(Config.load().wiredMics, ["uid-20"])
    }
    func testNames() {
        start([.muteMicrophone, .goToPage(nil), .switchProfile(nil)]); XCTAssertEqual((0..<4).map(c.dialLabel), ["System", "Microphone", "Music", "Music | Game"]); XCTAssertEqual((0..<4).map(c.buttonLabel), ["Mute mic", "Go to page", "Profile", "Empty"])
        c.editPage { $0.dials[0].label = "Out"; $0.buttons[0].label = "Me" }; XCTAssertEqual(c.dialLabel(0), "Out"); XCTAssertEqual(c.buttonLabel(0), "Me"); XCTAssertEqual(c.volumeText(0), "50%")
    }
    func testSettingsReachTheSound() {
        start(); c.start(); defer { c.shutdown() }; XCTAssertTrue(device.running); XCTAssertTrue(c.audio.watchDiscordMic)
        c.config.settings.avoidBluetoothMic = true; c.config.settings.warnDiscordMic = false; XCTAssertTrue(c.audio.avoidBluetoothMic); XCTAssertFalse(c.audio.watchDiscordMic)
    }

    // MARK: the device's screen
    private func flush() async { await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { k.resume() } } }
    /// Gives the frames it asks for, and returns what was sent.
    @discardableResult private func frames() async -> [[UInt8]] {
        device.sent = []; var before = -1
        while device.asked != before { before = device.asked; device.onSlot!(); await flush() }
        return device.sent
    }
    private func connect() async { device.onConnection!(true); await flush() }
    private func sent(_ ops: [UInt8]) -> Bool { device.sent.contains { Data($0).range(of: Data(ops)) != nil } }
    private func shows(_ row: Int, _ slot: Int, _ text: String, _ color: NSColor = .white) -> Bool { sent(Panel.label(row: row, slot: slot, text, color: color)) }

    func testDrawsEverythingWhenConnected() async {
        start([.playPause, .muteMicrophone]) { $0.settings.showButtonLabels = true }; await frames(); XCTAssertTrue(device.sent.isEmpty, "there is no device yet"); XCTAssertFalse(c.connected)
        await connect(); XCTAssertTrue(c.connected); XCTAssertEqual(device.sent.count, Panel.wake(brightness: 0, meterStyle: 4).count + 1, "the wake-up, and the colors of the four bars in a single message")
        await frames(); for (i, t) in ["System", "Microphone", "Music", "Music | Game"].enumerated() { XCTAssertTrue(shows(0, i, t), t) }
        XCTAssertTrue(shows(1, 0, "Play/Pause")); XCTAssertTrue(shows(1, 2, "")); XCTAssertTrue(sent(Panel.volume(0, 0.5, muted: false))); XCTAssertTrue(sent(Panel.volume(1, 1, muted: false)))
        for (i, l) in [1, 1, 0, 0].enumerated() { XCTAssertTrue(sent(Panel.led(i, l)), "light \(i)") }
        XCTAssertTrue(sent(Panel.brightness(80)))
    }
    func testAFrameNeverPassesWhatTheDeviceTakes() async throws {
        start([.playPause, .playPause, .playPause, .playPause]) { $0.settings.showButtonLabels = true }
        let noise = Panel.draw(32, 32, .black) { g in for i in 0..<1024 { g.setFillColor(CGColor(red: Double(i * 7 % 32) / 31, green: Double(i * 13 % 64) / 63, blue: Double(i * 5 % 32) / 31, alpha: 1)); g.fill(CGRect(x: i % 32, y: i / 32, width: 1, height: 1)) } }
        let f = try picture(noise); c.editPage { p in for i in 0..<4 { p.dials[i].iconPath = f.path; p.buttons[i].iconPath = f.path } }
        await connect(); await frames(); XCTAssertGreaterThan(device.sent.joined().count, 20_000, "much more than fits in one"); XCTAssertLessThan(device.sent.map(\.count).max()!, 0x2c9f - 9, "the USB side refuses a longer message, and that part would never be drawn")
        for i in 0..<4 { XCTAssertTrue(sent(Panel.icon(row: 1, slot: i, c.buttonIcon(i, active: false))), "button \(i)") }; XCTAssertTrue(shows(1, 3, "Play/Pause"), "the rest went in the next ones")
    }
    func testSendsOnlyWhatChanged() async {
        start([.muteMicrophone]); await connect(); await frames(); await frames(); XCTAssertEqual(device.sent, [])
        c.audio.setMic(muted: true); await frames(); XCTAssertTrue(shows(0, 1, "Muted", .systemRed)); XCTAssertTrue(sent(Panel.volume(1, 1, muted: true))); XCTAssertTrue(sent(Panel.led(0, 2))); XCTAssertFalse(shows(0, 0, "System")); XCTAssertFalse(sent(Panel.volume(0, 0.5, muted: false)))
        device.onRepaint!(); await flush(); await frames(); XCTAssertTrue(shows(0, 0, "System"), "the panel went blank")
    }
    func testWaitsForTheQueue() async {
        start(); await connect(); device.pending = 1; device.sent = []; let asked = device.asked; device.onSlot!(); await flush(); XCTAssertEqual(device.sent, []); XCTAssertEqual(device.asked, asked + 1); device.pending = 0; await frames(); XCTAssertTrue(shows(0, 0, "System"))
    }
    func testShowsThePercentageWhileTurning() async {
        start(); await connect(); await frames(); device.onEvent!(.turn(knob: 0, steps: 6)); await flush(); await frames(); XCTAssertTrue(shows(0, 0, "51%"))
        clock.pass(1); c.tick(); await frames(); XCTAssertFalse(shows(0, 0, "System")); clock.pass(0.3); c.tick(); await frames(); XCTAssertTrue(shows(0, 0, "System"))
    }
    func testChangingThePage() async {
        start { var p = Page(); p.dials[0].target = .microphone; $0.profiles[0].pages.append(p) }; await connect(); await frames()
        c.pageIndex = 1; await frames(); XCTAssertTrue(shows(0, 0, "Microphone")); XCTAssertTrue(shows(0, 1, ""), "an empty knob"); XCTAssertTrue(sent(Panel.volume(1, 0, muted: false)))
    }
    func testBackground() async throws {
        start(); await connect(); let plain = device.sent.count; device.sent = []
        c.editProfile { $0.useBackgroundColor = true }; XCTAssertEqual(device.sent.count, plain + 32); device.sent = []
        let f = try picture(); c.editProfile { $0.backgroundImage = f.path }; XCTAssertEqual(device.sent.count, plain + 32); device.sent = []
        c.config.settings.meterStyle = 2; XCTAssertEqual(device.sent.count, plain + 32, "the style of the bars redraws everything"); device.sent = []; c.config.settings.step = 4; XCTAssertEqual(device.sent, [])
    }
    private func picture(_ image: CGImage? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: Config.folder, withIntermediateDirectories: true); let f = Config.folder.appendingPathComponent("picture.png")
        let img = image ?? Panel.draw(64, 32, .black) { $0.setFillColor(NSColor.green.cgColor); $0.fill(CGRect(x: 0, y: 0, width: 64, height: 32)) }!
        try NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])!.write(to: f); return f
    }
    func testIcons() throws {
        start([.none, .launch("/System/Library/CoreServices/Finder.app"), .playPause, .playPause]); let f = try picture()
        c.editPage { $0.dials[0].iconPath = f.path; $0.dials[1].iconPath = "/not/there.png"; $0.dials[2].target = .apps([AppRef(bundleID: "com.apple.finder", name: "Finder")]); $0.dials[3].target = .none; $0.buttons[3].iconPath = f.path }
        XCTAssertNotNil(c.dialImage(0)); XCTAssertNil(c.dialImage(1)); XCTAssertNotNil(c.dialImage(2), "the app's own icon"); XCTAssertNil(c.buttonImage(0)); XCTAssertNotNil(c.buttonImage(1)); XCTAssertNil(c.buttonImage(2)); XCTAssertNotNil(c.buttonImage(3))
        let middle = { (i: CGImage?) in Panel.decode(Panel.icon(row: 0, slot: 0, i), width: 32)[16 * 32 + 16] }
        XCTAssertGreaterThan(middle(c.dialIcon(0, muted: false, talking: false)) >> 16, middle(c.dialIcon(0, muted: true, talking: false)) >> 16, "faded when muted")
        XCTAssertNil(c.dialIcon(3, muted: false, talking: false))
        c.editPage { $0.dials[3].target = .foreground; $0.dials[1].iconPath = nil }; XCTAssertNil(c.dialImage(3)); desk.front!(AppRef(bundleID: "com.apple.finder", name: "Finder")); XCTAssertNotNil(c.dialImage(3), "the icon of the app in front")
        XCTAssertNotEqual(middle(c.dialIcon(1, muted: false, talking: true)), middle(c.dialIcon(1, muted: false, talking: false)), "green while talking")
        XCTAssertNil(c.buttonIcon(0, active: false)); XCTAssertNotNil(c.buttonIcon(3, active: true)); XCTAssertNotNil(c.dialIcon(1, muted: true, talking: false)); XCTAssertNotNil(c.buttonIcon(2, active: true))
    }
    func testWarnsAboutDiscordsMicrophone() async {
        mac.launch(DiscordMute.bundleID, "Discord", records: [Mac.builtIn]); start(); c.start(); defer { c.shutdown() }; await connect(); await frames()
        clock.pass(1); c.tick(); clock.pass(4); c.tick(); XCTAssertTrue(c.stray(1)); XCTAssertFalse(c.stray(0)); await frames(); XCTAssertTrue(shows(0, 1, "Not on Discord", .systemOrange)); XCTAssertNotNil(c.dialIcon(1, muted: false, talking: false))
    }

    // MARK: light
    func testDimsAndWakesUp() async {
        start([.playPause]); await connect(); await frames(); clock.pass(599); c.tick(); XCTAssertEqual(c.screen, .on); clock.pass(2); c.tick(); XCTAssertEqual(c.screen, .dim); await frames(); XCTAssertTrue(sent(Panel.brightness(15)))
        c.handle(.button(0, down: false)); XCTAssertEqual(c.screen, .dim, "letting go is not using it"); c.handle(.knob(0, down: true)); XCTAssertEqual(c.screen, .on); await frames(); XCTAssertTrue(sent(Panel.brightness(80)))
    }
    func testTurningTheScreenOff() async {
        start([.screenOff]); await connect(); await frames(); press(0); XCTAssertEqual(c.screen, .off, "releasing the button does not light it up again"); await frames(); XCTAssertTrue(sent(Panel.brightness(0)))
        c.config.settings.brightness = 40; XCTAssertEqual(c.screen, .on, "so the change can be seen"); await frames(); XCTAssertTrue(sent(Panel.brightness(40)))
    }
    func testLockingTheMac() {
        start { $0.settings.offWhenLocked = true }; desk.lock!(true); XCTAssertEqual(c.screen, .off); clock.pass(3600); desk.lock!(false); XCTAssertEqual(c.screen, .on, "unlocking counts as use")
        c.config.settings.offWhenLocked = false; desk.lock!(true); XCTAssertEqual(c.screen, .on)
    }

    // MARK: level bars
    private func route(_ object: AudioObjectID) -> FakeRoute { mac.routes.last { $0.objects == [object] }! }
    func testLevels() async {
        start(); c.start(); defer { c.shutdown() }; await connect(); await frames(); XCTAssertEqual(c.meters.levels, [0, 0, 0, 0])
        route(100).peaks = (1, 0.0001); mac.routes.last { $0.global }!.peaks = (0.5, 0.5); c.tick()
        XCTAssertEqual(c.peaks[2].0, 1); XCTAssertEqual(c.peaks[2].1, 0, "too quiet to show"); XCTAssertEqual(c.peaks[0].0, 0.888, accuracy: 0.001); XCTAssertEqual(c.peaks[3].0, 1); XCTAssertEqual(c.peaks[3].1, 0, "Game is on the other side"); XCTAssertEqual(c.meters.levels[2], 1)
        await frames(); XCTAssertTrue(sent(Panel.level(2, 1, 0, 1, 0))); c.tick(); XCTAssertEqual(c.peaks[2].0, 0.93, accuracy: 1e-9, "falls slowly")
        desk.windowOpen = false; for _ in 0..<5 { c.tick() }; XCTAssertEqual(c.meters.levels[2], 0.93, accuracy: 1e-9, "nobody is looking at the window"); desk.windowOpen = true
        c.config.settings.showMeters = false; c.tick(); XCTAssertEqual(c.meters.levels, [0, 0, 0, 0]); XCTAssertEqual(c.peaks[2].0, 0)
    }
    func testTheMicrophoneBarFollowsTheVoice() async {
        mac.launch("call", records: [Mac.desk]); start(); c.start(); defer { c.shutdown() }; c.tick(); let m = mac.meters[0]
        m.peak = 0.3; c.tick(); XCTAssertTrue(c.meters.speaking); XCTAssertGreaterThan(c.peaks[1].0, 0.5); clock.pass(0.4); c.tick(); XCTAssertTrue(c.meters.speaking, "a breath between words"); clock.pass(0.2); c.tick(); XCTAssertFalse(c.meters.speaking)
        m.peak = 0.3; c.tick(); c.audio.setMic(muted: true); m.peak = 0.3; c.tick(); XCTAssertFalse(c.meters.speaking, "muted")
    }
    func testWatchesTheSound() { start(); c.start(); defer { c.shutdown() }; mac.output = Mac.headset; clock.pass(4); c.tick(); XCTAssertEqual(mac.routes.last?.output, "uid-11", "macOS sometimes does not tell") }

    // MARK: diagnosis (`--simulate`)
    func testSimulating() async throws {
        var said: [String] = []; start([.playPause, .pushToTalk, .muteDiscord]); c.config.save(); c.start(); device.onConnection?(true); await eventually("connected") { c.connected }; c.audio.setMic(muted: true); device.latency = Latency(count: 4, average: 12, worst: 30)
        await c.simulate("turn 1 60;press 3;button 1;hold 2;wait 1;discord;release 2;spin 1 6 6;latency now;mic 1;routes;hide yes;state here;preview;what", after: 0) { said.append($0) }.value; c.shutdown()
        XCTAssertEqual(c.audio.systemVolume, 0.62, accuracy: 1e-9); XCTAssertTrue(c.state(2).muted); XCTAssertEqual(desk.orders, ["playPause"]); XCTAssertTrue(c.discord.pretendHidden)
        XCTAssertTrue(said.contains { $0.contains("discord muted") && $0.contains("Mac mic muted false") }, "while the button is held"); XCTAssertTrue(c.audio.micMuted, "after it is released")
        XCTAssertTrue(said.contains { $0.hasPrefix("[now] to the cable: average 12 ms, worst 30 ms over 4 frames") }); XCTAssertTrue(said.contains { $0.hasPrefix("microphone: Desk mic") }); XCTAssertTrue(said.contains { $0.contains("music playing true") }); XCTAssertTrue(said.contains { $0.hasPrefix("[here] page 1") && $0.contains("System=62%") && $0.contains("Music=100% muted") })
        XCTAssertEqual(said.suffix(2), ["? what", "done"]); let img = try XCTUnwrap(NSImage(contentsOf: Config.folder.appendingPathComponent("preview.png"))); XCTAssertEqual(img.representations.first?.pixelsWide, 480)
    }
}
