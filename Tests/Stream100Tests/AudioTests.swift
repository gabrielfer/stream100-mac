import AVFoundation
import CoreAudio
import XCTest
@testable import Stream100App

/// The volume of the Mac, of the microphone and of each app, on a Mac that exists only here.
@MainActor final class AudioTests: XCTestCase {
    private let mac = FakeSound(), clock = Clock()
    private typealias Mac = FakeSound
    private var changes = 0, kept: [AudioEngine] = []   // an engine nobody keeps stops listening
    private func engine(_ volumes: [String: AppVolume] = [:], standards: [String: Double] = [:], wired: [String] = [], avoid: Bool = false) -> AudioEngine {
        let e = AudioEngine(volumes: volumes, micStandards: standards, wiredMics: wired, avoidBluetoothMic: avoid, mac: mac, clock: { [clock] in clock.now })
        e.onChange = { [unowned self] in changes += 1 }; kept.append(e); return e
    }
    private func control(_ e: AudioEngine, _ apps: Set<String>, meter: Bool = false, mic: Bool = false, solo: Set<String>? = nil) { e.configure(apps: apps, systemMeter: meter, micMeter: mic, solo: solo) }

    // MARK: the Mac's volume
    func testReadsAndChangesTheMacVolume() async {
        let e = engine(); XCTAssertEqual(e.systemVolume, 0.5); XCTAssertTrue(e.systemAdjustable)
        e.setSystem(volume: 0.8); XCTAssertEqual(e.systemVolume, 0.8)
        await eventually("reached the output") { mac.gear[Mac.speakers]!.volume == 0.8 }
        e.setSystem(volume: 7); XCTAssertEqual(e.systemVolume, 1); e.setSystem(volume: -7); XCTAssertEqual(e.systemVolume, 0)
        await eventually("only the last value matters") { mac.gear[Mac.speakers]!.volume == 0 }
    }
    func testTheEchoOfTheSystemDoesNotMoveTheKnobBack() async {
        let e = engine(); e.setSystem(volume: 0.8); await eventually("reached the output") { mac.gear[Mac.speakers]!.volume == 0.8 }
        mac.turn(Mac.speakers, to: 0.75); XCTAssertEqual(e.systemVolume, 0.8, "the output rounds; while turning, what was asked for counts")
        clock.pass(0.5); mac.turn(Mac.speakers, to: 0.3); XCTAssertEqual(e.systemVolume, Double(Float(0.3)), "changed with the Mac's own keys")
    }
    func testOnlyTurningUpUnmutesTheMac() {
        let e = engine(); e.setSystem(muted: true); XCTAssertTrue(e.systemMuted); XCTAssertEqual(mac.gear[Mac.speakers]!.mute, 1)
        e.setSystem(volume: 0.4); XCTAssertTrue(e.systemMuted); e.setSystem(volume: 0.6); XCTAssertFalse(e.systemMuted)
    }
    func testAnOutputWithoutVolume() {
        mac.gear[Mac.speakers]!.volume = nil; let e = engine()
        XCTAssertFalse(e.systemAdjustable); e.setSystem(volume: 0.2); XCTAssertEqual(e.systemVolume, 1)
    }

    func testAMacWithoutSound() {
        mac.answers = false; let e = engine(); control(e, ["music"], meter: true, mic: true); e.setSystem(volume: 0.3); e.setSystem(muted: true); e.setMic(volume: 0.3); e.watch(); e.checkMic(); e.useCurrentMicAsFull()
        XCTAssertFalse(e.systemAdjustable); XCTAssertEqual(e.systemVolume, 1); XCTAssertEqual(e.micName, ""); XCTAssertEqual(e.micInfo, "macOS level -1.000, 100% = 1.000"); XCTAssertTrue(mac.routes.isEmpty); XCTAssertTrue(e.routeInfo.isEmpty); XCTAssertEqual(e.apps, [])
        mac.answers = true; mac.launch("music", "Music"); mac.use(output: Mac.speakers); e.watch(); XCTAssertTrue(e.systemAdjustable, "and then something is plugged in")
    }
    func testProgramsThatSayLittle() {
        let nameless = mac.launch("?"), lost = mac.launch("alone"), pid = mac.running[lost]!.pid; mac.programs[mac.running[nameless]!.pid] = nil; mac.owners[pid] = 0; mac.programs[pid] = Program(id: "alone", name: nil, regular: true); mac.launch("gone"); mac.running[AudioObjectID(102)]!.pid = -1
        let e = engine(); e.watch(); XCTAssertEqual(e.apps.map(\.id), ["alone"], "without an id there is nothing to remember"); XCTAssertEqual(e.apps.map(\.name), ["alone"])
    }
    func testNoticesThatComeTooLate() async {   // the engine is gone, and macOS still had something to say
        var e: AudioEngine? = AudioEngine(volumes: [:], micStandards: [:], wiredMics: [], avoidBluetoothMic: false, mac: mac, clock: { [clock] in clock.now }); e!.watch(); let late = mac.notices.values.map(\.3); let gone = { [weak e] in e == nil }; e = nil
        late.forEach { $0() }; await eventually("nobody keeps it") { gone() }
    }
    func testWhatHasNoRoute() {
        mac.launch("music", "Music"); mac.launch("other"); mac.refusesRoutes = true; let e = engine(["music": AppVolume(volume: 0.5)]); control(e, ["music"]); XCTAssertEqual(e.routeInfo.count, 1); XCTAssertTrue(e.routeInfo[0].hasSuffix("route NONE"))
        mac.refusesRoutes = false; e.set("music", AppVolume(volume: 0.25)); XCTAssertTrue(e.routeInfo[0].contains("mix true running true gain 0.0625"))
    }

    // MARK: the microphone
    func testTheMacRefusesToLeaveTheHeadsetMicrophone() {
        mac.refusesMicrophone = true; let e = engine(avoid: true); mac.use(input: Mac.wireless); e.checkMic(); XCTAssertEqual(mac.input, Mac.wireless); XCTAssertEqual(e.micName, "Headset mic", "shows what is really in use")
    }
    func testFullVolumeIsThePointWithoutAmplification() async {
        mac.gear[Mac.desk]!.range = AudioValueRange(mMinimum: -12, mMaximum: 12); mac.gear[Mac.desk]!.zero = 0.5; mac.gear[Mac.desk]!.volume = 0.25
        let e = engine(); XCTAssertEqual(e.micVolume, 0.5); XCTAssertTrue(e.micStandards.isEmpty)
        e.setMic(volume: 1); await eventually("0 dB, not the maximum") { mac.gear[Mac.desk]!.volume == 0.5 }
    }
    func testAnAmplifiedMicrophoneComesBackToTheStandard() {
        mac.gear[Mac.desk]!.range = AudioValueRange(mMinimum: -12, mMaximum: 12); mac.gear[Mac.desk]!.zero = 0.5; mac.gear[Mac.desk]!.volume = 0.9
        let e = engine(); XCTAssertEqual(mac.gear[Mac.desk]!.volume, 0.5); XCTAssertEqual(e.micVolume, 1)
    }
    func testAPreampUsesTheLevelItWasAt() {
        mac.gear[Mac.desk]!.range = AudioValueRange(mMinimum: 0, mMaximum: 40); mac.gear[Mac.desk]!.volume = 0.4
        let e = engine(); XCTAssertEqual(e.micVolume, 1); XCTAssertEqual(e.micStandards["uid-20"]!, 0.4, accuracy: 1e-6, "saved, or the next start would take another level")
    }
    func testAPreampThatIsClosedIsNotTheStandard() {
        mac.gear[Mac.desk]!.range = AudioValueRange(mMinimum: 0, mMaximum: 40); mac.gear[Mac.desk]!.volume = 0; XCTAssertTrue(engine().micStandards.isEmpty, "or 100% would be silence from then on")
    }
    func testTheUserCanSetWhatFullMeans() {
        let e = engine(standards: ["uid-20": 0.8]); mac.turn(Mac.desk, to: 0.4); XCTAssertEqual(e.micVolume, 0.5, accuracy: 1e-6)
        e.useCurrentMicAsFull(); XCTAssertEqual(e.micVolume, 1, accuracy: 1e-6); XCTAssertEqual(e.micStandards["uid-20"]!, 0.4, accuracy: 1e-6)
        XCTAssertEqual(e.micInfo, "macOS level 0.400, 100% = 0.400")
    }
    func testMutesTheMicrophone() {
        let e = engine(); e.setMic(muted: true); XCTAssertTrue(e.micMuted); XCTAssertEqual(mac.gear[Mac.desk]!.mute, 1); XCTAssertEqual(mac.gear[Mac.desk]!.volume, 1)
        e.setMic(muted: false); XCTAssertFalse(e.micMuted)
    }
    func testAMicrophoneWithoutAMuteGoesToZeroAndBack() async {
        mac.gear[Mac.desk]!.mute = nil; mac.gear[Mac.desk]!.volume = 0.7; let e = engine()
        e.setMic(muted: true); XCTAssertTrue(e.micMuted); XCTAssertEqual(mac.gear[Mac.desk]!.volume, 0)
        e.setMic(volume: 0.5); e.setSystem(volume: 0.6); await eventually("orders go out one at a time, so the first one is done too") { mac.gear[Mac.speakers]!.volume == 0.6 }
        XCTAssertEqual(mac.gear[Mac.desk]!.volume, 0, "turning the knob while muted must not open the microphone")
        e.setMic(muted: false); XCTAssertFalse(e.micMuted); XCTAssertEqual(mac.gear[Mac.desk]!.volume, 0.5)
    }
    func testQuittingGivesTheMicrophoneBack() {
        mac.gear[Mac.desk]!.mute = nil; mac.gear[Mac.desk]!.volume = 0.7
        let e = engine(); e.setMic(muted: true); e.shutdown(); XCTAssertEqual(mac.gear[Mac.desk]!.volume, 0.7)
    }
    func testMutingAnotherMicrophoneLeavesTheMainOne() {
        mac.gear[Mac.builtIn]!.mute = nil; mac.gear[Mac.builtIn]!.volume = 0.3; let e = engine()
        e.mute(true, Mac.builtIn); XCTAssertTrue(e.isMuted(Mac.builtIn)); XCTAssertFalse(e.micMuted); XCTAssertEqual(e.mainMic, Mac.desk)
        e.mute(false, Mac.builtIn); XCTAssertFalse(e.isMuted(Mac.builtIn)); XCTAssertEqual(mac.gear[Mac.builtIn]!.volume, 0.3)
    }
    func testFollowsTheMainMicrophone() {
        let e = engine(); XCTAssertEqual(e.micName, "Desk mic"); XCTAssertEqual(e.wiredMics, ["uid-20"])
        mac.use(input: Mac.builtIn); XCTAssertEqual(e.micName, "Mac mic"); XCTAssertEqual(e.wiredMics, ["uid-21", "uid-20"])
        mac.use(input: Mac.wireless); XCTAssertTrue(e.micBluetooth); XCTAssertEqual(e.wiredMics, ["uid-21", "uid-20"], "never a wireless one to go back to")
    }

    // MARK: Bluetooth microphones
    func testABluetoothMicrophoneIsRefused() {
        let e = engine(avoid: true); mac.use(input: Mac.wireless)
        XCTAssertEqual(mac.input, Mac.desk); XCTAssertEqual(e.micName, "Desk mic")
    }
    func testItIsAcceptedByThoseWhoDidNotAsk() { _ = engine(); mac.use(input: Mac.wireless); XCTAssertEqual(mac.input, Mac.wireless) }
    func testTurningTheOptionOnActsAtOnce() {
        mac.input = Mac.wireless; let e = engine(); XCTAssertEqual(mac.input, Mac.wireless)
        e.avoidBluetoothMic = true; XCTAssertEqual(mac.input, Mac.desk)
    }
    func testGoesBackToTheLastOneUsed() { _ = engine(wired: ["uid-99", "uid-21"], avoid: true); mac.use(input: Mac.builtIn); mac.use(input: Mac.wireless); XCTAssertEqual(mac.input, Mac.builtIn) }
    func testPrefersAnExternalOneAndThenTheMac() {
        mac.input = Mac.wireless; _ = engine(avoid: true); XCTAssertEqual(mac.input, Mac.desk)
        mac.gear[Mac.desk] = nil; mac.input = Mac.wireless; _ = engine(avoid: true); XCTAssertEqual(mac.input, Mac.builtIn)
    }
    func testWithoutAnotherMicrophoneItStays() {
        mac.gear[Mac.desk] = nil; mac.gear[Mac.builtIn] = nil; mac.input = Mac.wireless
        let e = engine(avoid: true); XCTAssertEqual(mac.input, Mac.wireless); XCTAssertEqual(e.micName, "Headset mic")
    }
    func testARepeatedNoticeDoesNotCountTwice() {
        let e = engine(avoid: true); mac.use(input: Mac.wireless)
        for _ in 0..<20 { mac.use(input: Mac.wireless); XCTAssertEqual(e.micName, "Desk mic", "the switch takes a moment, and macOS repeats itself meanwhile") }
        clock.pass(1); mac.use(input: Mac.wireless); XCTAssertEqual(mac.input, Mac.desk)
    }
    func testDoesNotFightForever() {
        _ = engine(avoid: true)
        for _ in 0..<8 { clock.pass(1); mac.use(input: Mac.wireless); XCTAssertEqual(mac.input, Mac.desk) }
        clock.pass(1); mac.use(input: Mac.wireless); XCTAssertEqual(mac.input, Mac.wireless, "another program insists: let it win")
        clock.pass(40); mac.use(input: Mac.wireless); XCTAssertEqual(mac.input, Mac.desk, "tries again later")
    }

    // MARK: who is listening
    func testOnlyListensWhileAnotherAppDoes() {
        let e = engine(); control(e, [], mic: true); XCTAssertFalse(e.micActive); XCTAssertTrue(mac.meters.isEmpty); XCTAssertEqual(e.micPeak(), 0)
        let call = mac.launch("call", records: [Mac.desk]); e.checkMic()
        XCTAssertTrue(e.micActive); XCTAssertEqual(e.micUsers, ["call"]); XCTAssertEqual(mac.meters.map(\.device), [Mac.desk])
        mac.meters[0].peak = 0.5; XCTAssertEqual(e.micPeak(), 0.5); XCTAssertEqual(e.micPeak(), 0)
        mac.running[call]!.records = []; e.checkMic(); XCTAssertFalse(e.micActive); mac.meters[0].peak = 0.5; XCTAssertEqual(e.micPeak(), 0, "let go")
    }
    func testListenersWithoutAName() {
        mac.running[200] = .init(pid: 5000, records: [Mac.desk]); mac.running[201] = .init(pid: getpid(), records: [Mac.desk]); mac.launch("helper", records: [Mac.desk], helperOf: 6000)
        let e = engine(); XCTAssertEqual(e.micUsers, ["pid 5000", "helper"], "this app does not count, and an owner that is gone gives way to its helper")
    }
    func testAMacWithoutMicrophones() {
        for m in [Mac.desk, Mac.builtIn, Mac.wireless] { mac.gear[m] = nil }; mac.input = 0; let e = engine(avoid: true); control(e, [], mic: true); mac.launch("call", records: [77]); e.checkMic()
        XCTAssertEqual(e.micName, ""); XCTAssertTrue(e.wiredMics.isEmpty); XCTAssertTrue(mac.meters.isEmpty); e.useCurrentMicAsFull(); e.setMic(volume: 0.5); XCTAssertTrue(e.micStandards.isEmpty)
    }
    func testNeverOpensAHeadsetBecauseOfAnotherMicrophone() {
        mac.input = Mac.wireless; let e = engine(); control(e, [], mic: true); mac.launch("call", records: [Mac.desk]); e.checkMic()
        XCTAssertFalse(e.micActive); XCTAssertTrue(mac.meters.isEmpty, "opening it would put the headset in call mode")
    }
    func testAsksForTheMicrophoneOnce() {
        mac.micAccess = .notDetermined; let e = engine(); mac.launch("call", records: [Mac.desk]); e.checkMic(); XCTAssertEqual(mac.askedForMic, 0, "nobody wants the level yet")
        control(e, [], mic: true); XCTAssertEqual(mac.askedForMic, 1); XCTAssertEqual(e.micAccess, .authorized); XCTAssertEqual(mac.meters.count, 1)
    }
    func testWithoutPermissionThereIsNoLevel() {
        mac.micAccess = .denied; let e = engine(); mac.launch("call", records: [Mac.desk]); control(e, [], mic: true); e.checkMic()
        XCTAssertEqual(mac.askedForMic, 0); XCTAssertTrue(mac.meters.isEmpty)
    }
    func testWarnsWhenDiscordListensToAnotherMicrophone() {
        let e = engine(); e.watchDiscordMic = true; mac.launch(DiscordMute.bundleID, records: [Mac.builtIn]); e.checkMic(); XCTAssertNil(e.strayMic)
        clock.pass(4); changes = 0; e.checkMic(); XCTAssertEqual(e.strayMic, "Mac mic"); XCTAssertEqual(changes, 1); XCTAssertEqual(e.mic(usedBy: DiscordMute.bundleID), Mac.builtIn)
        e.watchDiscordMic = false; XCTAssertNil(e.strayMic)
    }

    // MARK: apps
    func testHelpersCountAsTheirApp() {
        let a = mac.launch("browser", "Browser", plays: false), b = mac.launch("browser.helper", helperOf: 1000), c = mac.launch("alarm", "alarm", regular: false)
        mac.running[200] = .init(pid: getpid(), plays: true); mac.running[201] = .init(pid: 5000, plays: true)   // this app, and a process without an app
        let e = engine(); XCTAssertEqual(e.apps, [AudioApp(id: "alarm", name: "alarm", objects: [c], playing: true, regular: false), AudioApp(id: "browser", name: "Browser", objects: [a, b], playing: true, regular: true)])
    }
    func testNoticesANewApp() async {
        let e = engine(); mac.launch("music"); mac.tell(mac.system, kAudioHardwarePropertyProcessObjectList); mac.tell(mac.system, kAudioHardwarePropertyProcessObjectList)
        await eventually("found") { e.apps.map(\.id) == ["music"] }
    }
    func testTheVolumeOfAnApp() {
        let o = mac.launch("music"), e = engine(); control(e, ["music"])
        XCTAssertEqual(mac.routes.count, 1); XCTAssertFalse(mac.routes[0].mix, "at 100% the sound is only measured, never touched")
        e.set("music", AppVolume(volume: 0.5)); let r = mac.routes.last!
        XCTAssertTrue(r.mix); XCTAssertEqual(r.gain, 0.25); XCTAssertEqual(r.objects, [o]); XCTAssertEqual(r.output, "uid-10"); XCTAssertTrue(r.running); XCTAssertEqual(e.volumes, ["music": AppVolume(volume: 0.5)])
        e.set("music", AppVolume(volume: 0)); XCTAssertEqual(r.gain, 0, "0% is silence")
        e.set("music", AppVolume(volume: 3)); XCTAssertEqual(r.gain, 1); XCTAssertEqual(mac.routes.count, 2, "back at 100% the route stays, to avoid a click"); XCTAssertTrue(e.volumes.isEmpty)
        e.set("music", AppVolume(volume: 1, muted: true)); XCTAssertEqual(r.gain, 0)
    }
    func testResettingLetsTheAppGo() {
        mac.launch("music"); let e = engine(["music": AppVolume(volume: 0.5)]); XCTAssertEqual(mac.routes.map(\.gain), [0.25], "a saved volume holds without a knob")
        let r = Weak(mac.routes[0]); mac.routes = []; e.reset("music"); XCTAssertNil(r.it); XCTAssertEqual(e.volume("music"), AppVolume())
    }
    func testSoloSilencesTheOthers() {
        mac.launch("music"); mac.launch("game"); let e = engine(); control(e, ["music", "game"], solo: ["game"])
        let gains = { [self] in Dictionary(mac.routes.map { ($0.objects[0], $0.gain) }) { $1 } }
        XCTAssertEqual(gains(), [100: 0, 101: 1]); control(e, ["music", "game"]); XCTAssertEqual(gains(), [100: 1, 101: 1])
    }
    func testWithoutPermissionNothingIsTouched() {
        mac.canRecordApps = false; mac.launch("music"); let e = engine(["music": AppVolume(volume: 0.5)]); XCTAssertFalse(e.permission); XCTAssertTrue(mac.routes.isEmpty); e.watch()
        e.requestPermission(); XCTAssertTrue(e.permission); XCTAssertEqual(mac.routes.count, 1)
        mac.canRecordApps = false; e.recheckPermission(); XCTAssertFalse(e.permission); XCTAssertEqual(e.peaks().apps.count, 0)
    }
    func testLevels() {
        mac.launch("music"); let e = engine(); control(e, ["music"], meter: true)
        mac.routes.first { $0.global }!.peaks = (0.1, 0.2); mac.routes.first { !$0.global }!.peaks = (0.3, 0.4)
        let p = e.peaks(); XCTAssertTrue(p.system == (0.1, 0.2)); XCTAssertTrue(p.apps["music"]! == (0.3, 0.4))
        XCTAssertEqual(e.routeInfo, ["music playing true objects [100] | route [100] mix false running true gain 1.0"])
    }
    func testAPauseOnlyStopsTheRouteAfterAWhile() async {
        let o = mac.launch("music"), e = engine(); control(e, ["music"], meter: true); XCTAssertEqual(mac.routes.map(\.running), [true, true])
        let play = { [self] (on: Bool) in mac.running[o]!.plays = on; mac.tell(o, kAudioProcessPropertyIsRunningOutput); await eventually("noticed") { e.apps[0].playing == on } }
        await play(false); clock.pass(4); e.watch(); XCTAssertEqual(mac.routes.map(\.running), [true, true], "turning the output off drops the link of a headset")
        await play(true); clock.pass(4); e.watch(); XCTAssertEqual(mac.routes.map(\.running), [true, true], "it came back in time")
        await play(false); clock.pass(6); e.watch(); XCTAssertEqual(mac.routes.map(\.running), [false, false]); await play(true); XCTAssertEqual(mac.routes.map(\.starts), [2, 2])
    }

    // MARK: changing the output
    func testAnotherOutputNeverLetsTheAppPlayLoud() {
        mac.launch("music"); _ = engine(["music": AppVolume(volume: 0.5)]); let old = Weak(mac.routes[0]); mac.routes = []
        mac.prepare = { _ in XCTAssertNotNil(old.it, "the old route goes only when the new one exists") }
        mac.use(output: Mac.headset); XCTAssertEqual(mac.routes.map(\.output), ["uid-11"]); XCTAssertEqual(mac.routes[0].gain, 0.25); XCTAssertNil(old.it)
        mac.prepare = { _ in }; mac.use(input: Mac.builtIn); XCTAssertEqual(mac.routes.count, 1, "another microphone does not cut the sound")
    }
    func testAMomentWithoutAnyOutputKeepsTheAppSilent() {
        mac.launch("music"); let e = engine(["music": AppVolume(volume: 0.5)]); let old = Weak(mac.routes[0]); mac.routes = []
        mac.use(output: 0); XCTAssertNotNil(old.it, "the headset is gone and the speakers did not come yet"); XCTAssertTrue(mac.routes.isEmpty); XCTAssertFalse(e.systemAdjustable)
        e.set("music", AppVolume(volume: 0.2)); mac.use(output: Mac.speakers); XCTAssertNil(old.it); XCTAssertEqual(mac.routes.map(\.gain), [Float(0.2 * 0.2)])
    }
    func testAnOutputThatIsNotReadyKeepsTheAppSilent() {
        mac.launch("music"); let e = engine(["music": AppVolume(volume: 0.5)]); let old = Weak(mac.routes[0]); mac.routes = []
        mac.refusesRoutes = true; mac.use(output: Mac.headset); XCTAssertEqual(old.it?.stale, true); old.it?.silentFor = 9
        for pause in [0.0, 5] { clock.pass(pause); e.watch(); XCTAssertNotNil(old.it) }
        clock.pass(11); e.watch(); XCTAssertNil(old.it, "it will not work: better loud than silent for good")
        mac.refusesRoutes = false; clock.pass(31); e.watch(); XCTAssertEqual(mac.routes.map(\.output), ["uid-11"])
    }
    func testAHeadsetInCallModeReconnects() async {
        mac.launch("music"); mac.output = Mac.headset; _ = engine(["music": AppVolume(volume: 0.5)]); XCTAssertEqual(mac.routes.count, 1)
        mac.tell(Mac.headset, kAudioDevicePropertyNominalSampleRate); mac.gear[Mac.headset]!.rate = 16000; mac.tell(Mac.headset, kAudioDevicePropertyNominalSampleRate)
        await eventually("one new route for several notices") { mac.routes.count == 2 }
    }

    // MARK: watchdog
    private func controlled(_ e: AudioEngine) -> FakeRoute { mac.routes.last { !$0.global }! }
    func testRestartsASoundThatStopped() {
        mac.launch("music"); let e = engine(["music": AppVolume(volume: 0.5)]); e.watch(); XCTAssertEqual(mac.routes.count, 1, "nothing is wrong")
        controlled(e).silentFor = 3; e.watch(); XCTAssertEqual(mac.routes.count, 2); XCTAssertTrue(controlled(e).running)
        controlled(e).silentFor = 3; clock.pass(3); e.watch(); XCTAssertEqual(mac.routes.count, 2, "waits 4 s after the first attempt")
        clock.pass(2); e.watch(); XCTAssertEqual(mac.routes.count, 3)
        controlled(e).silentFor = 3; clock.pass(9); e.watch(); XCTAssertEqual(mac.routes.count, 3, "and 10 s after the second"); clock.pass(2); e.watch(); XCTAssertEqual(mac.routes.count, 4)
        e.watch(); controlled(e).silentFor = 3; e.watch(); XCTAssertEqual(mac.routes.count, 5, "after recovering, a new failure is fixed at once")
    }
    func testRestartsWhatDidNotStartOrVanished() {
        mac.launch("music"); mac.prepare = { $0.refusesToStart = true }; let e = engine(["music": AppVolume(volume: 0.5)]); XCTAssertFalse(controlled(e).running)
        mac.prepare = { _ in }; e.watch(); XCTAssertTrue(controlled(e).running); e.watch()
        e.breakForTest("music", "lose"); e.watch(); XCTAssertEqual(mac.routes.count, 3)
        e.watch(); e.breakForTest("music", "stop"); e.watch(); XCTAssertEqual(mac.routes.count, 4); e.watch(); e.breakForTest("music", "stall"); e.watch(); XCTAssertEqual(mac.routes.count, 5)
    }
    func testNoticesAMissedNotice() async {
        let o = mac.launch("music", plays: false), e = engine(["music": AppVolume(volume: 0.5)]); XCTAssertFalse(controlled(e).running)
        mac.running[o]!.plays = true; e.watch(); await eventually("started") { controlled(e).running }
        mac.running[o]!.plays = false; e.watch(); await eventually("paused") { !e.apps[0].playing }; XCTAssertTrue(controlled(e).running, "a short pause keeps the headset's link")
        clock.pass(6); e.watch(); XCTAssertFalse(controlled(e).running)
        mac.output = Mac.headset; e.watch(); XCTAssertEqual(controlled(e).output, "uid-11", "the output changed without notice")
    }
    func testRestartsTheLevelOfTheMac() {
        mac.launch("music"); let e = engine(); control(e, [], meter: true); XCTAssertEqual(mac.routes.count, 1)
        mac.routes[0].silentFor = 6; e.watch(); XCTAssertEqual(mac.routes.count, 2); mac.routes[1].silentFor = 6; e.watch(); XCTAssertEqual(mac.routes.count, 2, "waits before trying again")
        clock.pass(5); e.watch(); XCTAssertEqual(mac.routes.count, 3); e.watch(); control(e, []); XCTAssertTrue(e.peaks().system == (0, 0))
    }
}

/// The arithmetic on the audio thread.
final class MixerTests: XCTestCase {
    /// Runs one block. `outputs`: channels in each output buffer.
    private func mix(_ samples: [Float], channels: Int, outputs: [Int], gain: (target: Float, now: Float), mix: Bool = true) -> (ok: Bool, out: [[Float]], state: [Float]) {
        let frames = samples.count / channels, state = UnsafeMutablePointer<Float>.allocate(capacity: 4), input = AudioBufferList.allocate(maximumBuffers: 1), output = AudioBufferList.allocate(maximumBuffers: max(outputs.count, 1))
        output.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(outputs.count)
        state.update(repeating: 0, count: 4); state[0] = gain.target; state[1] = gain.now
        let src = UnsafeMutablePointer<Float>.allocate(capacity: samples.count + 1); src.update(from: samples, count: samples.count)
        input[0] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(samples.count * 4), mData: src)
        let dst = outputs.map { c in let p = UnsafeMutablePointer<Float>.allocate(capacity: frames * c + 1); p.update(repeating: 9, count: frames * c + 1); return p }   // leftovers that must be cleared
        for (i, c) in outputs.enumerated() { output[i] = AudioBuffer(mNumberChannels: UInt32(c), mDataByteSize: UInt32(frames * c * 4), mData: dst[i]) }
        defer { state.deallocate(); src.deallocate(); dst.forEach { $0.deallocate() }; free(input.unsafeMutablePointer); free(output.unsafeMutablePointer) }
        let ok = Mixer.render(state, mix, input.unsafePointer, output.unsafeMutablePointer)
        return (ok, zip(dst, outputs).map { p, c in (0..<frames * c).map { p[$0] } }, (0..<4).map { state[$0] })
    }
    func testAppliesTheGain() {
        let r = mix([0.4, -0.8, 0.2, 0.4], channels: 2, outputs: [2], gain: (0.5, 0.5))
        XCTAssertTrue(r.ok); XCTAssertEqual(r.out, [[0.2, -0.4, 0.1, 0.2]]); XCTAssertEqual(r.state, [0.5, 0.5, 0.2, 0.4])
    }
    func testAChangeOfGainIsGradual() {
        let r = mix([1, 1, 1, 1], channels: 1, outputs: [2], gain: (1, 0)); XCTAssertEqual(r.out, [[0.25, 0.25, 0.5, 0.5, 0.75, 0.75, 1, 1]], "a jump would click"); XCTAssertEqual(r.state[1], 1)
    }
    func testOtherKindsOfOutput() {
        XCTAssertEqual(mix([0.2, 0.6], channels: 2, outputs: [1, 1], gain: (1, 1)).out, [[0.2], [0.6]], "one buffer per channel")
        XCTAssertEqual(mix([0.2, 0.6], channels: 2, outputs: [1], gain: (1, 1)).out[0][0], 0.4, accuracy: 1e-6, "a single speaker gets both sides")
        XCTAssertEqual(mix([0.2, 0.6], channels: 2, outputs: [4], gain: (1, 1)).out, [[0.2, 0.6, 0, 0]], "only the first two channels")
    }
    func testMeasuringOnlyStaysSilent() {
        let r = mix([0.4, -0.8], channels: 2, outputs: [2], gain: (1, 1), mix: false); XCTAssertEqual(r.out, [[0, 0]], "the app is already playing by itself"); XCTAssertEqual(r.state[2...], [0.4, 0.8])
    }
    func testNoSound() { let r = mix([], channels: 2, outputs: [2], gain: (1, 1)); XCTAssertFalse(r.ok) }
}
