import AppKit
import SwiftUI
import XCTest
@testable import Stream100App

/// The windows, used through the `Robot`: each control changes what it says, and only that.
@MainActor final class WindowTests: XCTestCase {
    private let mac = FakeSound(), desk = FakeDesk(), chat = FakeDiscord(), player = FakeSpotify(), clock = Clock()
    private let music = AppRef(bundleID: "music", name: "Music"), game = AppRef(bundleID: "game", name: "Game")
    private var c: Controller!, r: Robot!

    override func setUp() async throws { mac.launch("music", "Music"); mac.launch("game", "Game", plays: false); player.running = false }
    override func tearDown() async throws { r?.close(); r = nil; c = nil; try? FileManager.default.removeItem(at: Config.folder) }

    private func make(_ edit: (inout Config) -> Void = { _ in }) {
        let p = Profile(name: "Home", pages: [Page(name: "Main")]); var config = Config(profiles: [p], active: p.id); edit(&config)
        let clock = clock, obs = OBSClient(); obs.password = { "" }
        c = Controller(config: config, mac: mac, device: FakeSurface(), desk: desk, discord: DiscordMute(chat, clock: { clock.now }), spotify: SpotifyControl(player), obs: obs, clock: { clock.now })
    }
    private func open(_ v: some View, width: Double = 1120, height: Double = 1000, toolbar: Bool = false) async { r?.close(); r = Robot(v.environmentObject(c), width: width, height: height, toolbar: toolbar); await r.settle(); await r.settle() }
    private func inspect(_ target: DialTarget) async { make { $0.profiles[0].pages[0].dials[0].target = target }; await open(Inspector(slot: .dial(0)), width: 320, height: 1400) }
    private func inspect(_ action: ButtonAction, _ edit: (inout Config) -> Void = { _ in }) async { make { $0.profiles[0].pages[0].buttons[0].action = action; edit(&$0) }; await open(Inspector(slot: .button(0)), width: 320, height: 1400) }
    private var dial: Dial { c.page.dials[0] }
    private var action: ButtonAction { c.page.buttons[0].action }

    private let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"), picture = URL(fileURLWithPath: "/tmp/icon.png")
    private func toggles(_ name: String, line: UInt = #line, _ value: () -> Bool) async { let was = value(); await r.press(name, line: line); XCTAssertNotEqual(value(), was, name, line: line); await r.press(name, line: line); XCTAssertEqual(value(), was, name, line: line) }

    // MARK: a knob
    func testAKnob() async {
        await inspect(.system); XCTAssertEqual(r.value("Controls"), "System"); await r.slide("Volume", to: 0.25); XCTAssertEqual(mac.gear[FakeSound.speakers]?.volume, 0.25)
        await toggles("Mute") { mac.gear[FakeSound.speakers]?.mute == 1 }
        await r.write("Speakers", in: "Name on screen"); XCTAssertEqual(c.dialLabel(0), "Speakers"); await r.paint("Bar color", NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); XCTAssertEqual(dial.color, RGB(1, 0, 0))
        desk.picks = [picture]; await r.press("Icon: Choose…"); XCTAssertEqual(dial.iconPath, "/tmp/icon.png"); XCTAssertTrue(r.has("Icon: icon")); await r.press("Remove Icon"); XCTAssertNil(dial.iconPath)
        await r.press("Icon: Choose…"); XCTAssertNil(dial.iconPath, "gave up choosing"); await r.press("Clear Knob"); XCTAssertEqual(dial.target, .none); XCTAssertEqual(dial.label, ""); XCTAssertFalse(r.has("Volume"), "nothing to control")
    }
    func testAnOutputWithoutVolume() async { mac.gear[FakeSound.speakers]!.volume = nil; await inspect(.system); XCTAssertTrue(r.shows("can’t change the volume of the current output")) }
    func testTheAppsOfAKnob() async {
        await inspect(.apps([music])); var offers = await r.offers("Add App"); XCTAssertEqual(offers, ["Game", "", "Choose from Applications…"], "not the one it already has")
        await r.choose("Game", in: "Add App"); XCTAssertEqual(dial.target, .apps([music, game])); await r.press("Remove Music"); XCTAssertEqual(dial.target, .apps([game])); offers = await r.offers("Add App"); XCTAssertEqual(offers?.first, "Music (playing)")
        desk.picks = [finder, finder, URL(fileURLWithPath: "/tmp")]; for _ in 0..<3 { await r.choose("Choose from Applications…", in: "Add App") }
        guard case .apps(let all) = dial.target else { return XCTFail() }; XCTAssertEqual(all.map(\.bundleID), ["game", "com.apple.finder"], "once, and only apps"); await r.slide("Volume", to: 0.5); XCTAssertEqual(c.audio.volume("game").volume, 0.5)
    }
    func testTheCrossfader() async {
        await inspect(.crossfade(nil, nil)); await r.choose("Music (playing)", in: "Left: Choose…"); XCTAssertEqual(dial.target, .crossfade(music, nil)); let offers = await r.offers("Right: Choose…"); XCTAssertEqual(offers, ["Game", "", "Choose from Applications…"], "not the one on the other side")
        await r.choose("Game", in: "Right: Choose…"); XCTAssertEqual(dial.target, .crossfade(music, game)); await r.slide("Balance", to: 1); XCTAssertEqual(c.audio.volume("music").volume, 0); await r.press("Back to the Middle"); XCTAssertEqual(c.audio.volume("music").volume, 1); XCTAssertFalse(r.has("Mute"), "it mutes nothing")
        desk.picks = [finder, finder]; await r.choose("Choose from Applications…", in: "Left: Music"); await r.choose("Choose from Applications…", in: "Right: Game"); guard case .crossfade(let a, let b) = dial.target else { return XCTFail() }; XCTAssertEqual(a?.bundleID, "com.apple.finder"); XCTAssertEqual(b, game, "never the same on both sides")
    }
    func testTheMicrophone() async {
        mac.gear[FakeSound.desk]!.volume = 0.6; await inspect(.microphone); XCTAssertEqual(r.value("Microphone"), "Desk mic"); XCTAssertTrue(r.shows("while an app is using a microphone")); await r.press("Use Current Level as 100%"); XCTAssertEqual(c.state(0).volume, 1); XCTAssertEqual(mac.gear[FakeSound.desk]?.volume, 0.6)
        mac.launch("call", records: [FakeSound.desk]); c.audio.checkMic(); await open(Inspector(slot: .dial(0)), width: 320); XCTAssertTrue(r.shows("When you speak, the bar rises")); XCTAssertFalse(r.shows("Bluetooth"))
        mac.use(input: FakeSound.wireless); c.audio.checkMic(); await open(Inspector(slot: .dial(0)), width: 320); XCTAssertTrue(r.shows("This is a Bluetooth microphone"))
        mac.micAccess = .denied; await inspect(.microphone); await r.press("Open Settings"); XCTAssertEqual(desk.orders, ["settings microphone"])
    }
    func testASourceOfOBS() async throws {
        let server = try FakeOBS(password: ""); defer { server.stop() }; await inspect(.obs("Old mic")); XCTAssertTrue(r.shows("Connect OBS in Settings")); c.obs.configure(enabled: true, host: "127.0.0.1", port: server.port); await eventually("connected") { c.obs.inputs.count == 2 && c.obs.scenes.count == 2 }
        await open(Inspector(slot: .dial(0)), width: 320); XCTAssertFalse(r.shows("Connect OBS")); let offers = await r.offers("Source"); XCTAssertEqual(offers, ["Choose…", "Desktop", "Mic", "Old mic"], "the chosen one stays, even if OBS no longer has it"); await r.choose("Mic", in: "Source"); XCTAssertEqual(dial.target, .obs("Mic"))
        c.editPage { $0.buttons[0].action = .obs(.scene("")) }; await open(Inspector(slot: .button(0)), width: 320); await r.choose("Break", in: "Scene"); XCTAssertEqual(action, .obs(.scene("Break")))
        c.editPage { $0.buttons[0].action = .obs(.toggleMute("")) }; await open(Inspector(slot: .button(0)), width: 320); await r.choose("Desktop", in: "Source"); XCTAssertEqual(action, .obs(.toggleMute("Desktop")))
        c.obs.configure(enabled: false, host: "", port: 0); c.editPage { $0.buttons[0].action = .obs(.toggleStream) }; await open(Inspector(slot: .button(0)), width: 320); XCTAssertTrue(r.shows("Connect OBS"))
    }

    // MARK: a button
    func testAButton() async {
        await inspect(.playPause) { $0.settings.showButtonLabels = true }; XCTAssertEqual(r.value("Action"), "Play/Pause"); await r.write("Music", in: "Name on screen"); XCTAssertEqual(c.buttonLabel(0), "Music")
        desk.picks = [picture]; await r.press("Icon: Choose…"); XCTAssertEqual(c.page.buttons[0].iconPath, "/tmp/icon.png"); await r.press("Remove Icon"); await r.press("Clear Button"); XCTAssertEqual(c.page.buttons[0], PadButton()); XCTAssertFalse(r.has("Clear Button"))
    }
    func testButtonsThatActOnAKnob() async {
        for (from, to) in [(.muteDial(0), .muteDial(2)), (.solo(0), .solo(2))] as [(ButtonAction, ButtonAction)] {
            await inspect(from) { $0.profiles[0].pages[0].dials[2].target = .apps([AppRef(bundleID: "music", name: "Music")]) }; let offers = await r.offers("Channel"); XCTAssertEqual(offers, ["1: Empty", "2: Empty", "3: Music", "4: Empty"]); await r.choose("3: Music", in: "Channel"); XCTAssertEqual(action, to)
        }
    }
    func testButtonsThatGoSomewhere() async {
        let other = Page(name: "Games"), work = Profile(name: "Work")
        await inspect(.goToPage(nil)) { $0.profiles[0].pages.append(other) }; await r.choose("Games", in: "Page"); XCTAssertEqual(action, .goToPage(other.id)); await inspect(.switchProfile(nil)) { $0.profiles.append(work) }; await r.choose("Work", in: "Profile"); XCTAssertEqual(action, .switchProfile(work.id))
        await inspect(.url("")); await r.write("example.com", in: "Address"); XCTAssertEqual(action, .url("example.com")); desk.picks = [finder]; await inspect(.launch("")); await r.press("Open: Choose…"); XCTAssertEqual(action, .launch(finder.path)); XCTAssertTrue(r.has("Open: Finder")); await r.press("Remove Open"); XCTAssertEqual(action, .launch(""))
    }
    func testTheDiscordButtonSaysWhatItDoes() async {
        await inspect(.muteDiscord); XCTAssertTrue(r.shows("Presses Discord’s own mute button")); chat.allowed = false; await inspect(.muteDiscord); XCTAssertTrue(r.shows("mutes the microphone for the whole Mac")); await r.press("Allow in Accessibility…"); XCTAssertEqual(desk.orders, ["ask for Accessibility"])
    }
    func testSpotifyButtons() async {
        await inspect(.spotify(.play(""))); await r.write("https://open.spotify.com/playlist/1", in: "Link"); XCTAssertEqual(action, .spotify(.play("https://open.spotify.com/playlist/1"))); XCTAssertTrue(r.shows("Works in the background")); let red = { [unowned self] in r.points { $0 > $1 + 0.3 && $0 > $2 + 0.3 } }, before = red(); await r.write("not a link", in: "Link"); XCTAssertGreaterThan(red(), before + 20, "the hint turns red")
        desk.hasSpotify = false; await inspect(.spotify(.next)); XCTAssertTrue(r.shows("not installed")); desk.hasSpotify = true
        await inspect(.spotify(.next)); player.running = true; player.answer = OSStatus(errAEEventNotPermitted); c.spotify.run(.next); await eventually("refused") { c.spotify.denied }; await r.press("Open Settings"); XCTAssertEqual(desk.orders, ["settings automation"])
    }
    func testRecordingAShortcut() async {
        await inspect(.hotkey(Hotkey())); await r.press("Allow in Accessibility…"); XCTAssertEqual(desk.orders, ["ask for Accessibility"]); await r.press("Record Shortcut"); XCTAssertTrue(r.has("Press the keys…")); await r.key(40, "k"); XCTAssertEqual(action, .hotkey(Hotkey(keyCode: 40, flags: 0, label: "K")))
        await r.key(41, "l"); XCTAssertEqual(action, .hotkey(Hotkey(keyCode: 40, flags: 0, label: "K")), "only while recording"); await r.press("K"); await r.press("Press the keys…"); await r.key(41, "l"); XCTAssertEqual(action, .hotkey(Hotkey(keyCode: 40, flags: 0, label: "K")), "gave up"); desk.canType = true; await inspect(.hotkey(Hotkey())); XCTAssertFalse(r.has("Allow in Accessibility…"))
    }

    // MARK: page and profile
    func testThePageAndTheProfile() async {
        await inspect(.none); XCTAssertFalse(r.has("Clear Button")); await r.write("Games", in: "Page name"); XCTAssertEqual(c.page.name, "Games"); await r.write("Work", in: "Profile name"); XCTAssertEqual(c.profile.name, "Work"); XCTAssertFalse(r.has("Color"))
        await r.press("Background color"); XCTAssertTrue(c.profile.useBackgroundColor); await r.paint("Color", NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); XCTAssertEqual(c.profile.backgroundColor, RGB(0, 0, 1))
        desk.picks = [picture]; await r.press("Background image: Choose…"); XCTAssertEqual(c.profile.backgroundImage, "/tmp/icon.png"); await r.press("Remove Background image"); XCTAssertNil(c.profile.backgroundImage)
    }

    // MARK: the whole window
    func testThePalette() async {
        make(); await open(ContentView(), toolbar: true); await r.press("System volume"); XCTAssertEqual(c.page.dials[0].target, .system); XCTAssertEqual(r.value("Knob 1: System"), "50%"); await eventually("the panel on the right follows") { r.value("Controls") == "System" }
        await r.press("Mute all"); XCTAssertEqual(c.page.buttons[0].action, .muteAll, "a button goes to the first empty place"); await r.press("Knob 3: Empty"); await r.press("Microphone"); XCTAssertEqual(c.page.dials[2].target, .microphone)
        await r.press("Button 3: Empty"); await r.press("Play/Pause"); XCTAssertEqual(c.page.buttons[2].action, .playPause); for i in 0..<4 { c.editPage { $0.dials[i].target = .system } }; await r.press("Focused app"); XCTAssertEqual(desk.orders, ["beep"], "no empty knob, and a button is selected"); XCTAssertTrue(c.page.dials.allSatisfy { $0.target == .system })
    }
    func testTheMouse() async {
        make(); await open(ContentView(), toolbar: true); await r.press("Button 2: Empty"); await r.tap("Mute all"); XCTAssertEqual(c.page.buttons[1].action, .muteAll); await r.drop(PaletteItem.dial(.system).json, on: "Knob 4: Empty"); await eventually("dropped") { c.page.dials[3].target == .system }
        await r.drop(PaletteItem.button(.playPause).json, on: "Knob 1: Empty"); await eventually("a button does not fit in a knob") { desk.orders == ["beep"] }; await r.drop("some text", on: "Knob 1: Empty"); XCTAssertEqual(c.page.dials[0].target, .none)
    }
    func testTheMicrophoneTurnsGreen() async {
        mac.launch("call", records: [FakeSound.desk]); make { $0.profiles[0].pages[0].dials[0].target = .microphone }; await open(ContentView(), toolbar: true); c.audio.configure(apps: [], systemMeter: false, micMeter: true, solo: nil); c.audio.checkMic(); let green = { [unowned self] in r.points { $1 > $0 + 0.25 && $1 > $2 + 0.25 } }, before = green()
        for _ in 0..<40 { mac.meters.last?.peak = 0.4; clock.pass(0.05); c.tick() }; XCTAssertTrue(c.meters.speaking); await r.settle(); XCTAssertGreaterThan(green(), before + 20, "the icon, when you speak")
    }
    func testThePages() async {
        make(); await open(ContentView(), toolbar: true); XCTAssertFalse(r.has("Delete page"), "the last one stays"); await r.press("New page"); XCTAssertEqual(c.profile.pages.map(\.name), ["Main", "Page 2"]); XCTAssertEqual(c.pageIndex, 1); await r.press("Main"); XCTAssertEqual(c.pageIndex, 0)
        await r.press("Delete page"); XCTAssertEqual(c.profile.pages.count, 2, "asks first"); await r.press("Delete"); await eventually("deleted") { c.profile.pages.map(\.name) == ["Page 2"] }; await r.slide("Screen brightness", to: 30, in: 1...100); XCTAssertEqual(c.config.settings.brightness, 30); XCTAssertTrue(r.shows("30%"))
    }
    func testTheProfiles() async {
        make(); await open(ContentView(), toolbar: true); await r.choose("New Profile", in: "Home"); XCTAssertEqual(c.profile.name, "Profile 2"); await r.choose("Duplicate Profile", in: "Profile 2"); XCTAssertEqual(c.profile.name, "Profile 2 copy"); await r.choose("Home", in: "Profile 2 copy"); XCTAssertEqual(c.profile.name, "Home")
        await r.choose("Delete Profile…", in: "Home"); XCTAssertEqual(c.config.profiles.count, 3, "asks first"); await r.press("Delete"); await eventually("deleted") { c.config.profiles.map(\.name) == ["Profile 2", "Profile 2 copy"] }
    }
    func testTheWarnings() async {
        mac.canRecordApps = false; make { $0.settings.warnDiscordMic = true; $0.profiles[0].pages[0].dials[0].target = .apps([AppRef(bundleID: "music", name: "Music")]) }; await open(ContentView(), toolbar: true); XCTAssertEqual(r.value("Knob 1: Music"), "unavailable"); await r.press("System Settings"); XCTAssertEqual(desk.orders, ["settings recording"]); await r.press("Allow"); XCTAssertFalse(r.has("Allow")); XCTAssertEqual(r.value("Knob 1: Music"), "100%")
        mac.launch(DiscordMute.bundleID, records: [FakeSound.builtIn]); c.audio.watchDiscordMic = true; c.audio.checkMic(); clock.pass(4); c.audio.checkMic(); await open(ContentView(), toolbar: true); XCTAssertTrue(r.shows("Discord is listening to Mac mic, not to Desk mic")); await r.press("Reopen Discord"); XCTAssertEqual(desk.orders.last, "reopen Discord"); await r.press("Don’t Warn"); XCTAssertFalse(c.config.settings.warnDiscordMic); XCTAssertFalse(r.has("Reopen Discord"))
    }
    func testTheReplicaOfTheScreen() async {
        make { $0.settings.showButtonLabels = true; $0.profiles[0].useBackgroundColor = true; $0.profiles[0].pages[0].dials[0].target = .microphone; $0.profiles[0].pages[0].dials[1].target = .system; $0.profiles[0].pages[0].buttons[0].action = .muteMicrophone; $0.profiles[0].pages[0].buttons[1].action = .launch("/System/Library/CoreServices/Finder.app") }
        await open(ContentView(), toolbar: true); XCTAssertEqual(r.value("Button 1: Mute mic"), ""); c.audio.setMic(muted: true); c.audio.setSystem(muted: true); await eventually("red") { r.value("Button 1: Mute mic") == "On" }; XCTAssertEqual(r.value("Knob 1: Microphone"), "Muted"); XCTAssertEqual(r.value("Knob 2: System"), "Muted"); XCTAssertTrue(r.shows("Disconnected"))
        (c.device as! FakeSurface).onConnection?(true); await eventually("connected") { r.shows("Connected") }; c.editProfile { $0.backgroundImage = "/System/Library/CoreServices/DefaultDesktop.heic" }; await r.settle(); XCTAssertTrue(r.has("Knob 1: Microphone"))
    }
    func testTheKeyboard() async throws {
        make(); await open(ContentView().environment(\.controlActiveState, .key)); let selected = { [unowned self] in r.items.first { $0.role == "AXHeading" && ($0.name.hasPrefix("Knob") || $0.name.hasPrefix("Button")) }?.name }
        for (a, there) in [(.right, "Knob 2"), (.down, "Button 2"), (.right, "Button 3"), (.left, "Button 2"), (.up, "Knob 2"), (.left, "Knob 1"), (.left, "Knob 1")] as [(Robot.Arrow, String)] { await r.arrow(a); await eventually("\(a) goes to \(there)") { selected() == there } }
        let list = try XCTUnwrap(r.items.first { $0.role == "AXOutline" }?.it as? NSView); await r.key(48, "\t"); r.window.makeFirstResponder(list); await r.settle(); for _ in 0..<2 { await r.arrow(.down) }; await r.key(36, "\r"); XCTAssertEqual(c.page.dials[0].target, .apps([]), "Return uses the third of the list")
        c.editPage { $0.dials[0].target = .none }; await r.click(); await r.key(36, "\r"); XCTAssertEqual(c.page.dials[0].target, .none, "after a click nothing is picked any more")
    }

    func testTheColorsFollowTheMac() {
        func red(_ c: NSColor, _ n: NSAppearance.Name) -> Double { var v = 0.0; NSAppearance(named: n)!.performAsCurrentDrawingAppearance { v = c.usingColorSpace(.sRGB)!.redComponent }; return v }
        XCTAssertEqual(red(Theme.window, .aqua), 1); XCTAssertLessThan(red(Theme.window, .darkAqua), 0.2); XCTAssertLessThan(red(Theme.ink, .aqua), 0.2); XCTAssertGreaterThan(red(Theme.ink, .darkAqua), 0.9)
    }

    // MARK: settings and menu bar
    func testTheSettings() async {
        make { $0.appVolumes = ["com.apple.finder": AppVolume(volume: 0.5), "gone": AppVolume(muted: true), "same": AppVolume()] }; await open(SettingsView(), width: 480, height: 1400); let s = { [unowned self] in c.config.settings }
        await r.slide("Brightness", to: 40, in: 1...100); XCTAssertEqual(s().brightness, 40); await r.slide("Dimmed brightness", to: 5, in: 0...60); XCTAssertEqual(s().dimLevel, 5); await r.choose("Style 2", in: "Bar style"); XCTAssertEqual(s().meterStyle, 2); await r.choose("Never", in: "Dim when idle"); XCTAssertEqual(s().dimAfterMinutes, 0); await r.choose("Fast", in: "Sensitivity"); XCTAssertEqual(s().step, 4)
        await toggles("Show sound level on the bars") { s().showMeters }; await toggles("Show text below the buttons") { s().showButtonLabels }; await toggles("Turn off when the Mac is locked") { s().offWhenLocked }; await toggles("Warn when Discord uses another microphone") { s().warnDiscordMic }; await toggles("Never use a Bluetooth microphone") { s().avoidBluetoothMic }
        XCTAssertTrue(r.shows("50%")); XCTAssertTrue(r.has("Reset gone to 100%"), "an app that is gone keeps its identifier"); XCTAssertFalse(r.has("Reset same to 100%")); await r.press("Reset gone to 100%"); await r.press("Reset Finder to 100%"); XCTAssertTrue(c.audio.volumes.values.allSatisfy { $0 == AppVolume() }); await eventually("gone") { !r.shows("Changed volumes") }
        await toggles("Open at login") { desk.opensAtLogin }; desk.refusal = NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "not allowed here"]); await r.press("Open at login"); XCTAssertTrue(r.shows("not allowed here")); XCTAssertEqual(r.value("Open at login"), "0", "shows how it really is")
    }
    func testTheOBSSettings() async throws {
        make(); await open(SettingsView(), width: 480, height: 700); await r.press("OBS"); XCTAssertTrue(r.shows("Disconnected")); await r.press("Connect to OBS"); XCTAssertTrue(c.config.settings.obsEnabled)
        await r.write("10.0.0.2", in: "Address"); XCTAssertEqual(c.config.settings.obsHost, "10.0.0.2"); await r.write("5000", in: "Port"); XCTAssertEqual(c.config.settings.obsPort, 5000); await r.write("secret", in: "Password"); await r.press("Save and Reconnect"); XCTAssertEqual(desk.password, "secret"); await r.press("Save and Reconnect"); XCTAssertEqual(desk.password, "secret", "an empty field does not erase it")
        let server = try FakeOBS(password: ""); defer { server.stop() }; c.obs.configure(enabled: true, host: "127.0.0.1", port: server.port, force: true); await open(SettingsView(), width: 480, height: 700); await r.press("OBS"); await eventually("connected") { r.shows("Connected") }
    }
    func testTheMenuBar() async {
        let work = Profile(name: "Work"); make { $0.profiles.append(work) }; await open(MenuContent(), width: 300, height: 400); XCTAssertTrue(r.shows("Stream 100 disconnected")); await r.choose("Work", in: "Profile"); XCTAssertEqual(c.profile.name, "Work"); await r.press("Open Window…"); await r.press("Quit"); XCTAssertEqual(desk.orders, ["show the window", "quit"])
        mac.launch(DiscordMute.bundleID, records: [FakeSound.builtIn]); c.audio.watchDiscordMic = true; c.audio.checkMic(); clock.pass(4); c.audio.checkMic(); await open(MenuContent(), width: 300, height: 400); XCTAssertTrue(r.shows("Discord is listening to Mac mic")); await r.press("Reopen Discord"); XCTAssertEqual(desk.orders.last, "reopen Discord")
        await open(BarIcon(), width: 100, height: 100); XCTAssertTrue(r.shows("Stream 100"))
        (c.device as! FakeSurface).onConnection?(true); await eventually("connected") { c.connected }; await open(BarIcon(), width: 100, height: 100); await open(MenuContent(), width: 300, height: 400); XCTAssertTrue(r.shows("Stream 100 connected"))
    }
}
