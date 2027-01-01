import AppKit
import CoreAudio
import XCTest
@testable import Stream100App

/// Microphones that exist only here, so nobody's real one is muted by a test.
@MainActor private final class FakeMics: Microphones {
    var mainMic: AudioObjectID = 1, discord: AudioObjectID? = 1, muted: Set<AudioObjectID> = []
    func mic(usedBy id: String) -> AudioObjectID? { id == DiscordMute.bundleID ? discord : nil }
    func isMuted(_ mic: AudioObjectID) -> Bool { muted.contains(mic) }
    func mute(_ on: Bool, _ mic: AudioObjectID) { if on { muted.insert(mic) } else { muted.remove(mic) } }
}

/// The microphone muted in place of Discord's button. A mistake here leaves the user talking alone, or being heard when they think they are muted.
@MainActor final class MicHoldTests: XCTestCase {
    // XCTest makes a new instance for each test, so these always start fresh.
    private let mics = FakeMics()
    private lazy var hold = MicHold(mics)

    func testMutesAndGivesBack() {
        var saved: [AudioObjectID?] = []; hold.onChange = { [unowned self] in saved.append(hold.mic) }
        hold.take(); XCTAssertEqual(mics.muted, [1]); XCTAssertTrue(hold.active)
        hold.release(); XCTAssertEqual(mics.muted, []); XCTAssertFalse(hold.active); XCTAssertEqual(saved, [1, nil])
    }
    func testMutesTheMicrophoneDiscordReallyUses() { mics.discord = 2; hold.take(); XCTAssertEqual(mics.muted, [2]) }
    func testFallsBackToTheMainOne() { mics.discord = nil; hold.take(); XCTAssertEqual(mics.muted, [1]) }
    func testLeavesTheUsersOwnMuteAlone() {
        mics.muted = [1]; hold.take(); XCTAssertNil(hold.mic); hold.release()
        XCTAssertEqual(mics.muted, [1], "the user muted it, so only the user unmutes it")
    }
    func testSurvivesARestart() {
        hold.take(); let id = hold.mic!
        hold = MicHold(mics); hold.resume(id)   // the app was closed and opened again
        XCTAssertTrue(hold.active); hold.release(); XCTAssertEqual(mics.muted, [])
    }
    func testForgetsAMicrophoneUnmutedWhileClosed() { hold.resume(1); XCTAssertNil(hold.mic) }
    func testIsSavedBeforeMuting() {
        hold.onChange = { [unowned self] in XCTAssertEqual(mics.muted, [], "saved first: the app may close right after muting") }
        hold.take(); XCTAssertEqual(mics.muted, [1])
    }
    func testFollowsDiscordToAnotherMicrophone() {
        hold.take(); mics.discord = 2; hold.follow()
        XCTAssertEqual(mics.muted, [2]); XCTAssertEqual(hold.mic, 2)
    }
    func testFollowingToAMutedMicrophoneKeepsThatMute() {
        mics.muted = [2]; hold.take(); mics.discord = 2; hold.follow()
        XCTAssertEqual(mics.muted, [2]); XCTAssertNil(hold.mic); hold.release(); XCTAssertEqual(mics.muted, [2])
    }
    func testStaysWhenDiscordStopsRecording() { hold.take(); mics.discord = nil; hold.follow(); XCTAssertEqual(mics.muted, [1]) }
    func testHandsTheMuteBackToDiscord() {
        hold.take()
        XCTAssertFalse(hold.settle(visible: false, muted: nil)); XCTAssertEqual(mics.muted, [1], "still hidden: keep it muted")
        XCTAssertTrue(hold.settle(visible: true, muted: false), "Discord is not muted yet and has to be asked"); XCTAssertEqual(mics.muted, [1])
        XCTAssertFalse(hold.settle(visible: true, muted: true)); XCTAssertEqual(mics.muted, []); XCTAssertNil(hold.mic)
    }
    func testUnmutingByHandEndsTheHold() {
        hold.take(); mics.muted = []
        XCTAssertFalse(hold.settle(visible: true, muted: false)); XCTAssertNil(hold.mic)
    }
}

final class SoundRulesTests: XCTestCase {
    func testCrossfader() {
        for top in [0.3, 1.0] { for i in 0...100 {
            let x = Double(i) / 100, v = Crossfade.volumes(at: x, level: top)
            XCTAssertEqual(Crossfade.position(v.0, v.1), x, accuracy: 1e-9); XCTAssertEqual(max(v.0, v.1), top, accuracy: 1e-9)
        } }
        XCTAssertTrue(Crossfade.volumes(at: 0, level: 1) == (1, 0)); XCTAssertTrue(Crossfade.volumes(at: 0.5, level: 1) == (1, 1)); XCTAssertTrue(Crossfade.volumes(at: 1, level: 1) == (0, 1))
        XCTAssertEqual(Crossfade.position(0, 0), 0.5)
    }
    func testVolumeZeroIsSilence() {
        XCTAssertEqual(AppVolume(volume: 0).gain, 0); XCTAssertEqual(AppVolume(volume: 1).gain, 1); XCTAssertEqual(AppVolume(volume: 0.8, muted: true).gain, 0)
        XCTAssertEqual(AppVolume(volume: 0.5).gain, 0.25)
    }
    func testOnlyTurningUpUnmutes() {
        let v = AppVolume(volume: 0.5, muted: true)
        XCTAssertFalse(v.moved(to: 0.6).muted); XCTAssertTrue(v.moved(to: 0.4).muted); XCTAssertFalse(AppVolume(volume: 0.5).moved(to: 0.4).muted)
    }
    func testKnobSpeed() {
        var s = Settings()
        XCTAssertEqual(s.turned(0.5, by: 6), 0.51, accuracy: 1e-9, "on normal, 6 counts are 1%")
        s.step = 4; XCTAssertEqual(s.turned(0.5, by: -6), 0.48, accuracy: 1e-9)
        XCTAssertEqual(s.turned(0.99, by: 500), 1); XCTAssertEqual(s.turned(0.01, by: -500), 0)
    }
}

final class MicrophoneBarTests: XCTestCase {
    /// `seconds` of the same loudness, 20 readings per second. Returns the last level.
    private func hear(_ m: inout VoiceMeter, _ loudness: Float, _ seconds: Double) -> Double { (0..<Int(seconds * 20)).reduce(0) { _, _ in m.level(loudness, silenced: false) } }

    func testVoiceMovesTheBarAndNoiseDoesNot() {
        var m = VoiceMeter()
        XCTAssertEqual(hear(&m, 0.003, 5), 0, "a quiet room"); XCTAssertGreaterThan(hear(&m, 0.1, 0.2), 0.3, "someone speaking"); XCTAssertEqual(hear(&m, 0.003, 0.5), 0)
    }
    func testLouderVoiceRisesMore() {
        var a = VoiceMeter(), b = VoiceMeter(); _ = hear(&a, 0.003, 2); _ = hear(&b, 0.003, 2)
        XCTAssertLessThan(hear(&a, 0.03, 0.1), hear(&b, 0.3, 0.1)); XCTAssertEqual(hear(&b, 1, 0.1), 1)
    }
    func testALongSpeechDoesNotBecomeNoise() { var m = VoiceMeter(); _ = hear(&m, 0.003, 2); XCTAssertGreaterThan(hear(&m, 0.15, 60), 0.1) }
    func testMutedStaysFlat() { var m = VoiceMeter(); let before = m.noise; XCTAssertEqual(m.level(0.9, silenced: true), 0); XCTAssertEqual(m.noise, before) }
}

final class StrayMicTests: XCTestCase {
    private let t = Date(timeIntervalSince1970: 0)
    func testWarnsOnlyAfterAWhile() {
        var s = StrayMic()
        XCTAssertNil(s.check(used: [2], main: 1, now: t)); XCTAssertNil(s.check(used: [2], main: 1, now: t + 2)); XCTAssertEqual(s.check(used: [2], main: 1, now: t + 4), 2)
    }
    func testNoWarningWhenItIsRightOrSilent() {
        var s = StrayMic()
        for i in 0..<10 { XCTAssertNil(s.check(used: [1], main: 1, now: t + Double(i))); XCTAssertNil(s.check(used: [], main: 1, now: t + Double(i))); XCTAssertNil(s.check(used: [2, 1], main: 1, now: t + Double(i))) }
    }
    func testAQuickChangeStartsTheCountAgain() {
        var s = StrayMic(); _ = s.check(used: [2], main: 1, now: t); _ = s.check(used: [1], main: 1, now: t + 2)
        XCTAssertNil(s.check(used: [2], main: 1, now: t + 4)); XCTAssertEqual(s.check(used: [2], main: 1, now: t + 8), 2)
    }
}

final class ShortcutTests: XCTestCase {
    func testFunctionKeysCarryTheirMark() {
        for f in [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90] as [UInt16] { XCTAssertEqual(SystemActions.implied(f), .maskSecondaryFn, "key \(f)") }
        for arrow in 123...126 as ClosedRange<UInt16> { XCTAssertEqual(SystemActions.implied(arrow), [.maskSecondaryFn, .maskNumericPad]) }
        for letter in [0, 40, 36, 49, 53] as [UInt16] { XCTAssertEqual(SystemActions.implied(letter), []) }
    }
    func testWebsitesOnly() {
        for (link, want) in [("example.com", "https://example.com"), ("http://example.com/a", "http://example.com/a"), ("HTTPS://example.com", "HTTPS://example.com"), ("file:///Applications/Some.app", nil), ("ssh://example.com", nil)] as [(String, String?)] {
            XCTAssertEqual(SystemActions.web(link)?.absoluteString, want, link)
        }
    }
    func testSpotifyLinks() {
        for (link, want) in [("https://open.spotify.com/playlist/37i9dQ?si=abc", "spotify:playlist:37i9dQ"), ("https://open.spotify.com/intl-pt/track/11dF", "spotify:track:11dF"),
                             (" spotify:album:1 ", "spotify:album:1"), ("https://example.com/playlist/1", nil), ("https://open.spotify.com/", nil), ("", nil)] as [(String, String?)] { XCTAssertEqual(SpotifyControl.uri(link), want, link) }
    }
}

/// The arrow keys on the copy of the device screen: a row of knobs, and a button below each one.
final class SlotTests: XCTestCase {
    func testArrowsStayOnTheDevice() {
        XCTAssertEqual(Slot.dial(1).moved(.right), .dial(2))
        XCTAssertEqual(Slot.dial(3).moved(.right), .dial(3))
        XCTAssertEqual(Slot.dial(0).moved(.left), .dial(0))
        XCTAssertEqual(Slot.dial(2).moved(.down), .button(2))
        XCTAssertEqual(Slot.dial(2).moved(.up), .dial(2))
        XCTAssertEqual(Slot.button(2).moved(.up), .dial(2))
        XCTAssertEqual(Slot.button(2).moved(.down), .button(2))
        XCTAssertEqual(Slot.button(0).moved(.left), .button(0))
        XCTAssertEqual(Slot.button(2).moved(.right), .button(3))
    }
}

/// Where a control picked in the list goes.
final class PlaceTests: XCTestCase {
    func testTheSelectedPlaceIsReplaced() {
        XCTAssertEqual(PaletteItem.dial(.microphone).place(selected: .dial(2), on: Page()), .dial(2))
        XCTAssertEqual(PaletteItem.button(.playPause).place(selected: .button(3), on: Page()), .button(3))
    }
    func testTheOtherKindGoesToTheFirstEmptyPlace() {
        var p = Page()
        for i in 0..<4 { p.dials[i].target = .none; p.buttons[i].action = .none }
        p.dials[0].target = .system; p.buttons[0].action = .playPause; p.buttons[1].action = .nextPage
        XCTAssertEqual(PaletteItem.dial(.microphone).place(selected: .button(0), on: p), .dial(1))
        XCTAssertEqual(PaletteItem.button(.muteAll).place(selected: .dial(0), on: p), .button(2))
    }
    func testNothingIsReplacedWhenThereIsNoEmptyPlace() {
        var p = Page()
        for i in 0..<4 { p.dials[i].target = .system; p.buttons[i].action = .playPause }
        XCTAssertNil(PaletteItem.dial(.microphone).place(selected: .button(0), on: p))
        XCTAssertNil(PaletteItem.button(.muteAll).place(selected: .dial(0), on: p))
    }
}

/// What the device screen does by itself.
final class ScreenTests: XCTestCase {
    func testLockingTheMacKeepsTheScreenOn() {
        let s = Settings()
        XCTAssertEqual(s.screen(turnedOff: false, locked: true, idle: 0), .on)
        XCTAssertEqual(s.screen(turnedOff: false, locked: true, idle: 601), .dim)
    }
    func testItTurnsOffWithTheMacForThoseWhoWantIt() {
        var s = Settings(); s.offWhenLocked = true
        XCTAssertEqual(s.screen(turnedOff: false, locked: true, idle: 0), .off)
        XCTAssertEqual(s.screen(turnedOff: false, locked: false, idle: 0), .on)
    }
    func testTheButtonTurnsItOffAndNeverMeansNoDimming() {
        var s = Settings(); s.dimAfterMinutes = 0
        XCTAssertEqual(s.screen(turnedOff: true, locked: false, idle: 0), .off)
        XCTAssertEqual(s.screen(turnedOff: false, locked: false, idle: 99_999), .on)
    }
}

final class HotkeyTests: XCTestCase {
    private func label(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) -> String {
        Hotkey(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!).label
    }
    private func special(_ c: Int) -> String { String(UnicodeScalar(c)!) }
    func testWrittenAsInTheMenus() {
        XCTAssertEqual(label(40, "k", .command), "⌘K"); XCTAssertEqual(label(40, "k", [.control, .option, .shift, .command, .capsLock]), "⌃⌥⇧⌘K"); XCTAssertEqual(label(49, " ", .option), "⌥Space"); XCTAssertEqual(label(36, "\r"), "↩")
        XCTAssertEqual(label(96, special(NSF5FunctionKey)), "F5"); XCTAssertEqual(label(80, special(NSF19FunctionKey), .shift), "⇧F19"); XCTAssertEqual(label(123, special(NSLeftArrowFunctionKey), [.command, .function]), "⌘←")
    }
    func testEveryKeyCanBeRead() {
        for (code, c, name) in [(115, NSHomeFunctionKey, "↖"), (119, NSEndFunctionKey, "↘"), (116, NSPageUpFunctionKey, "⇞"), (121, NSPageDownFunctionKey, "⇟"), (117, NSDeleteFunctionKey, "⌦")] as [(UInt16, Int, String)] { XCTAssertEqual(label(code, special(c)), name) }
    }
}
