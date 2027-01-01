import XCTest
@testable import Stream100App

/// Discord's mute button. Pressing the wrong one, or believing a mute that did not happen, leaves the user being heard.
@MainActor final class DiscordTests: XCTestCase {
    private let window = FakeDiscord(), clock = Clock()
    private lazy var discord = DiscordMute(window, clock: { [clock] in clock.now })
    private var outcomes: [DiscordMute.Outcome] = []
    private func set(_ on: Bool) async { let n = outcomes.count + 1; discord.set(on) { [unowned self] in outcomes.append($0) }; await eventually("answered") { outcomes.count == n } }
    private func refresh(_ what: String, _ ok: @MainActor () -> Bool) async { discord.refresh(); await eventually(what, ok) }

    func testPressesTheButton() async {
        await set(true); XCTAssertEqual(outcomes, [.confirmed]); XCTAssertEqual(window.log, ["press 9001"]); XCTAssertEqual(discord.muted, true); XCTAssertTrue(discord.visible)
        await set(true); XCTAssertEqual(window.log.count, 1, "already muted: pressing again would unmute"); await set(false); XCTAssertEqual(discord.muted, false)
    }
    func testShowsTheRequestRightAway() async {
        discord.set(true) { _ in }; XCTAssertEqual(discord.state, true); discord.set(false) { [unowned self] in outcomes.append($0) }; XCTAssertEqual(discord.state, false)
        await eventually("the last one wins") { outcomes == [.confirmed] }; XCTAssertEqual(window.muted, false); XCTAssertEqual(discord.state, false)
    }
    func testFindsTheButtonByItsName() async {
        for labels in [["Mute", "Deafen"], ["Silenciar", "Ensurdecer"], ["Desativar microfone", "Desativar áudio"], ["Micro", "Casque"]] {   // the last one: another language, so by position
            let w = FakeDiscord(labels: labels), d = DiscordMute(w); XCTAssertNotNil(d.locate(force: true)); d.set(true) { _ in }
            await eventually(labels[0]) { w.log == ["press 9001"] }
        }
        let w = FakeDiscord(labels: ["Soundboard", "Deafen"]); w.items[63] = .init(role: "AXCheckBox", label: "Unmute", on: true); XCTAssertNotNil(DiscordMute(w).locate(force: true)); let d = DiscordMute(w); d.set(false) { _ in }
        await eventually("by name, even out of place") { w.log == ["press 63"] }
    }
    func testTheShortcutIsThePlanB() async {
        window.ignoresPresses = true; await set(true); XCTAssertEqual(window.log, ["press 9001", "shortcut"]); XCTAssertEqual(outcomes, [.confirmed])
        window.shortcutWorks = false; await set(false); XCTAssertEqual(outcomes, [.confirmed, .failed]); XCTAssertEqual(discord.muted, true, "says what Discord shows, not what was asked")
    }
    func testAHiddenButtonIsNotConfirmed() async {
        window.hidePanel(); await set(true); XCTAssertEqual(outcomes, [.blind]); XCTAssertEqual(window.log, ["shortcut"]); XCTAssertFalse(discord.visible); XCTAssertEqual(discord.muted, true)
        await set(true); XCTAssertEqual(window.log.count, 1, "the shortcut toggles, so it is not sent twice")
    }
    func testDiscordClosed() async {
        window.process = nil; await set(true); XCTAssertEqual(outcomes, [.failed]); XCTAssertNil(discord.muted); XCTAssertTrue(window.log.isEmpty)
        window.process = 77; window.allowed = false; XCTAssertFalse(discord.allowed); await set(true); XCTAssertEqual(outcomes, [.failed, .failed]); XCTAssertTrue(window.log.isEmpty)
    }
    func testAWindowStillLoading() async { window.items = [1: .init()]; await set(true); XCTAssertEqual(outcomes, [.failed]); XCTAssertTrue(window.log.isEmpty, "nothing to press yet") }
    func testFollowsWhatHappensInDiscord() async {
        var changes = 0; discord.onChange = { changes += 1 }
        await refresh("read") { discord.muted == false && discord.visible }; window.muted = true; await refresh("muted there") { discord.muted == true }; XCTAssertEqual(changes, 2)
        window.hidePanel(); clock.pass(6); await refresh("hidden") { !discord.visible }; XCTAssertEqual(discord.muted, true, "the last known state")
        window.process = nil; clock.pass(6); await refresh("closed") { discord.muted == nil }
    }
    func testALockedMacDoesNotMakeItSearchInCircles() async {
        await refresh("read") { discord.visible }; window.hidePanel(); window.items[1]!.children.append(1); clock.pass(6); window.reads = 0   // no window, and the app as a child of itself
        await refresh("hidden") { !discord.visible }; XCTAssertLessThan(window.reads, 100); XCTAssertEqual(discord.muted, false, "the last known state")
    }
    func testLooksAgainForAButtonThatIsGone() async {
        await refresh("read") { discord.visible }
        window.items[62]!.children = [70, FakeDiscord.deafen]; window.items[70] = .init(role: "AXCheckBox", label: "Unmute", on: true); window.items[FakeDiscord.mute] = nil   // Discord drew the panel again
        clock.pass(3); await refresh("the new one") { discord.muted == true }
        window.process = 78; window.items[70]!.on = false; clock.pass(3); await refresh("Discord was reopened") { discord.muted == false && discord.pid == 78 }
        discord.pretendHidden = true; await refresh("only for diagnosis") { !discord.visible }
    }
}

@MainActor final class SpotifyTests: XCTestCase {
    private let app = FakeSpotify()
    private lazy var spotify = SpotifyControl(app)

    func testReadsTheState() async {
        app.playing = true; app.state["pRep"] = true; spotify.refresh(); await eventually("read") { spotify.playing && spotify.repeating }
        XCTAssertFalse(spotify.shuffling); XCTAssertEqual(app.log, [], "reading never makes macOS ask for permission")
    }
    func testActions() async {
        for (a, order) in [(.playPause, "PlPs"), (.next, "Next"), (.previous, "Prev"), (.shuffle, "pShu true"), (.repeating, "pRep true"), (.play("https://open.spotify.com/track/1"), "play spotify:track:1")] as [(SpotifyAction, String)] {
            spotify.run(a); await eventually(order) { app.log.last == order }
        }
        await eventually("shown") { spotify.shuffling && spotify.repeating }
        spotify.run(.shuffle); await eventually("off again") { app.log.last == "pShu false" }
        app.state["pShu"] = true; spotify.run(.shuffle); await eventually("turned on in Spotify itself: reads before changing") { app.log.suffix(3) == ["pShu false", "ask", "pShu false"] }
        let n = app.log.count; spotify.run(.play("not a link")); await eventually("only asked") { app.log.count == n + 1 }; XCTAssertEqual(app.log.last, "ask")
    }
    func testOnlyMusicOpensIt() async {
        app.running = false; spotify.refresh(); for a in [.next, .previous, .shuffle, .repeating] as [SpotifyAction] { spotify.run(a) }; XCTAssertEqual(app.log, [])
        spotify.run(.play("spotify:album:1")); await eventually("opened") { app.log == ["open", "ask", "play spotify:album:1"] }
    }
    func testARefusalIsShown() async {
        app.answer = OSStatus(errAEEventNotPermitted); spotify.run(.next); await eventually("refused") { spotify.denied }; XCTAssertEqual(app.log, ["ask"])
        app.answer = noErr; spotify.refresh(); await eventually("allowed later") { !spotify.denied }
    }
    func testFollowsTheApp() async {
        var changes = 0; spotify.onChange = { changes += 1 }
        app.playing = true; app.state["pShu"] = true; app.played!(true); XCTAssertTrue(spotify.playing); await eventually("the rest too") { spotify.shuffling }
        app.quit!(); XCTAssertFalse(spotify.playing || spotify.shuffling || spotify.repeating); XCTAssertEqual(changes, 3)
    }
}
