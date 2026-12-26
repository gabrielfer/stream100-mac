import AppKit
import XCTest
@testable import Stream100App

/// The saved settings. Losing the ability to read an old file would erase the user's layout.
final class ConfigTests: XCTestCase {
    /// A file as version 0.1 wrote it, without any of the fields added later.
    private let old = """
    {"active":"11111111-1111-1111-1111-111111111111","appVolumes":{"com.example.player":{"muted":true,"volume":0.4}},
     "profiles":[{"id":"11111111-1111-1111-1111-111111111111","name":"Default","useBackgroundColor":true,"backgroundColor":{"r":0,"g":0,"b":0},
      "pages":[{"id":"22222222-2222-2222-2222-222222222222","name":"Main",
       "dials":[{"target":{"system":{}},"label":"","color":{"r":1,"g":0,"b":0}},{"target":{"apps":{"_0":[{"bundleID":"com.example.player","name":"Player"}]}},"label":"","color":{"r":1,"g":0,"b":0}},
                {"target":{"obs":{"_0":"Mic"}},"label":"","color":{"r":1,"g":0,"b":0}},{"target":{"microphone":{}},"label":"Me","color":{"r":1,"g":0,"b":0}}],
       "buttons":[{"action":{"playPause":{}},"label":""},{"action":{"muteDiscord":{}},"label":""},{"action":{"obs":{"_0":{"scene":{"_0":"Break"}}}},"label":""},{"action":{"goToPage":{}},"label":""}]}]}],
     "settings":{"brightness":10,"step":2,"meterStyle":4,"showMeters":true,"dimAfterMinutes":10,"dimLevel":15,"offWhenLocked":true,"obsEnabled":false,"obsHost":"127.0.0.1","obsPort":4455}}
    """
    func testOldFileStillLoads() throws {
        let c = try XCTUnwrap(Config.decode(Data(old.utf8)))
        XCTAssertEqual(c.settings.brightness, 10)
        XCTAssertEqual(c.appVolumes["com.example.player"], AppVolume(volume: 0.4, muted: true))
        XCTAssertEqual(c.profiles[0].pages[0].dials.map(\.target), [.system, .apps([AppRef(bundleID: "com.example.player", name: "Player")]), .obs("Mic"), .microphone])
        XCTAssertEqual(c.profiles[0].pages[0].buttons.map(\.action), [.playPause, .muteDiscord, .obs(.scene("Break")), .goToPage(nil)])
        XCTAssertFalse(c.settings.avoidBluetoothMic); XCTAssertTrue(c.settings.warnDiscordMic); XCTAssertFalse(c.settings.showButtonLabels); XCTAssertNil(c.heldMic)
    }
    func testUnusableFilesAreRefused() {
        for bad in ["", "{}", "not json", #"{"profiles":[],"active":"11111111-1111-1111-1111-111111111111","settings":{},"appVolumes":{}}"#, String(old.dropLast(40))] { XCTAssertNil(Config.decode(Data(bad.utf8)), bad) }
        var c = Config.initial(); c.profiles[0].pages = []
        XCTAssertNil(try Config.decode(JSONEncoder().encode(c)), "a profile without pages would crash the app")
    }
    func testNewInstallFitsAnyone() {
        let c = Config.initial()
        XCTAssertEqual(c.profiles.count, 1); XCTAssertEqual(c.active, c.profiles[0].id)
        XCTAssertEqual(c.profiles[0].pages[0].dials.map(\.target), [.system, .foreground, .microphone, .none])
        XCTAssertTrue(c.appVolumes.isEmpty); XCTAssertNil(c.wiredMics); XCTAssertFalse(c.settings.avoidBluetoothMic)
    }

    private let app = AppRef(bundleID: "com.example.a", name: "A")
    private var targets: [DialTarget] { [.none, .system, .microphone, .foreground, .others, .apps([]), .apps([app]), .apps([app, app]), .obs(""), .obs("Mic"), .crossfade(nil, nil), .crossfade(app, nil), .crossfade(app, app)] }
    private var actions: [ButtonAction] {
        [.none, .muteDial(2), .muteMicrophone, .muteDiscord, .muteSystem, .muteAll, .pushToMute, .pushToTalk, .solo(1), .playPause, .nextTrack, .previousTrack, .nextPage, .previousPage,
         .goToPage(nil), .goToPage(UUID()), .switchProfile(UUID()), .hotkey(Hotkey(keyCode: 80, flags: 0x1E0000, label: "F19")), .launch("/x.app"), .url("https://example.com"), .screenOff,
         .obs(.scene("a")), .obs(.toggleMute("b")), .obs(.toggleStream), .obs(.toggleRecord), .obs(.toggleVirtualCam), .obs(.saveReplay),
         .spotify(.playPause), .spotify(.next), .spotify(.previous), .spotify(.shuffle), .spotify(.repeating), .spotify(.play("x"))]
    }
    func testEverythingSurvivesSaving() throws {
        var c = Config.initial()
        c.profiles[0].pages = targets.map { t in var p = Page(); p.dials[0].target = t; return p } + actions.map { a in var p = Page(); p.buttons[3].action = a; return p }
        c.heldMic = "mic"; c.wiredMics = ["a", "b"]; c.micStandards = ["a": 0.25]; c.settings.warnDiscordMic = false
        XCTAssertEqual(try Config.decode(JSONEncoder().encode(c)), c)
    }
    func testEveryItemHasANameAndAnIcon() {
        for (name, symbol) in targets.map({ ($0.title, $0.symbol) }) + actions.map({ ($0.title, $0.symbol) }) + palette.flatMap(\.1).map({ ($0.name, $0.symbol) }) {
            XCTAssertFalse(name.isEmpty); XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), "\(name): there is no symbol \"\(symbol)\"")
        }
    }
    func testDraggedItemsArriveWhole() {
        for e in palette.flatMap(\.1) { XCTAssertEqual(PaletteItem(json: e.item.json), e.item, e.name) }
    }
}
