import AVFoundation
import CoreAudio
import XCTest
@testable import Stream100App

/// The path of the sound of an app. What is left behind on the Mac, or silences an app for good, is a bug the user hears.
final class RouteTests: XCTestCase {
    private let audio = FakeAudio(), clock = Clock()
    private func route(global: Bool = false, mix: Bool = true, gain: Float = 1) -> Route? { Route(objects: [7, 8], global: global, mix: mix, outputUID: "speakers", gain: gain, orders: audio, clock: { [clock] in clock.now }) }
    private let loud: [Float] = [0.5, -0.25, 0.5, -0.25]

    func testWhatIsAskedOfMacOS() throws {
        let r = try XCTUnwrap(route()); XCTAssertEqual(audio.log, ["tap", "aggregate", "work on 60"]); XCTAssertFalse(r.running)
        XCTAssertEqual(audio.taps[0].processes, [7, 8]); XCTAssertEqual(audio.taps[0].muteBehavior, .muted, "or the app would be heard twice"); XCTAssertTrue(audio.taps[0].isPrivate); XCTAssertFalse(audio.taps[0].isExclusive)
        let d = audio.aggregates[0]; XCTAssertEqual(d[kAudioAggregateDeviceMainSubDeviceKey] as? String, "speakers"); XCTAssertEqual(d[kAudioAggregateDeviceIsPrivateKey] as? Bool, true, "never in the user's list of devices")
        XCTAssertEqual((d[kAudioAggregateDeviceTapListKey] as? [[String: Any]])?.first?[kAudioSubTapUIDKey] as? String, audio.taps[0].uuid.uuidString)
        _ = try XCTUnwrap(route(mix: false)); XCTAssertEqual(audio.taps[1].muteBehavior, .unmuted, "only measuring silences nothing")
        _ = try XCTUnwrap(route(global: true, mix: false)); XCTAssertTrue(audio.taps[2].isExclusive); XCTAssertEqual(audio.taps[2].processes, [], "the whole Mac, with no one left out")
    }
    func testAFailureLeavesNothingBehind() {
        for (step, left) in [("tap", []), ("aggregate", ["remove tap 50"]), ("work on 60", ["remove aggregate 60", "remove tap 50"])] as [(String, [String])] {
            let a = FakeAudio(); a.fails = step; XCTAssertNil(Route(objects: [7], mix: true, outputUID: "x", gain: 1, orders: a), step)
            XCTAssertEqual(a.log.drop { $0 != step }.dropFirst(), ArraySlice(left), step)
        }
    }
    func testLettingGoGivesTheSoundBack() throws {
        var r = route(); r!.start(); r = nil; XCTAssertEqual(audio.log.suffix(5), ["start 60", "stop 60", "remove work on 60", "remove aggregate 60", "remove tap 50"])
    }
    func testStartingAndStopping() throws {
        let r = try XCTUnwrap(route()); r.start(); r.start(); XCTAssertTrue(r.running); XCTAssertEqual(audio.log.filter { $0 == "start 60" }.count, 1)
        audio.deliver(loud); r.stop(); r.stop(); XCTAssertFalse(r.running); XCTAssertEqual(audio.log.filter { $0 == "stop 60" }.count, 1); XCTAssertEqual(r.takePeaks().0, 0, "the bar falls")
        audio.status = -50; r.start(); XCTAssertFalse(r.running); XCTAssertEqual(r.startError, -50)
    }
    func testTheVolumeIsApplied() throws {
        let r = try XCTUnwrap(route(gain: 0.5)); r.start(); XCTAssertEqual(audio.deliver(loud), [0.25, -0.125, 0.25, -0.125]); let p = r.takePeaks(); XCTAssertEqual(p.0, 0.25); XCTAssertEqual(p.1, 0.125); XCTAssertEqual(r.takePeaks().0, 0, "only since the last reading")
        r.gain = 0; XCTAssertEqual(r.gain, 0); audio.deliver(loud); XCTAssertEqual(audio.deliver(loud), [0, 0, 0, 0], "0% is silence")
        let m = try XCTUnwrap(route(mix: false)); m.start(); XCTAssertEqual(audio.deliver(loud), [0, 0, 0, 0], "measuring plays nothing"); XCTAssertEqual(m.takePeaks().0, 0.5)
    }
    func testNoticesWhenTheSoundStops() throws {
        let r = try XCTUnwrap(route()); r.start(); clock.pass(3); XCTAssertEqual(r.stalledFor(), 3); audio.deliver(loud); XCTAssertEqual(r.stalledFor(), 0); clock.pass(2); XCTAssertEqual(r.stalledFor(), 2)
        r.stop(); clock.pass(9); r.start(); XCTAssertEqual(r.stalledFor(), 0, "starts counting again"); r.breakForTest(); XCTAssertTrue(r.running, "as when macOS stops it without notice"); XCTAssertEqual(audio.log.last, "stop 60")
    }
    @MainActor func testTheMicrophoneMeter() async throws {
        var m = MicMeter(device: 20, orders: audio); XCTAssertEqual(m?.device, 20); await eventually("listening") { self.audio.log == ["work on 20", "start 20"] }
        audio.deliver([0.1, -0.7]); audio.deliver([0.2, 0]); XCTAssertEqual(m?.takePeak(), 0.7); XCTAssertEqual(m?.takePeak(), 0)
        m = nil; await eventually("let go, so a headset leaves call mode") { self.audio.log.suffix(2) == ["stop 20", "remove work on 20"] }
        audio.fails = "work on 21"; XCTAssertNil(MicMeter(device: 21, orders: audio)); await eventually("nothing to let go") { self.audio.log.last == "work on 21" }
    }
}

/// The real Core Audio, only asked. Nothing is changed, played, recorded or asked of the user.
final class CoreAudioTests: XCTestCase {
    private let nobody: AudioObjectID = 4_000_000
    func testReading() {
        XCTAssertNotNil(CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))); XCTAssertNil(CA.get(nobody, kAudioDevicePropertyTransportType, UInt32(0)))
        for d in CA.hardware() { XCTAssertNotEqual(d, 0); XCTAssertFalse((CA.uid(d) ?? "").isEmpty); XCTAssertEqual(CA.device(uid: CA.uid(d)!), d) }
        XCTAssertEqual(CA.devices(nobody, kAudioObjectPropertyScopeInput), []); XCTAssertNil(CA.uid(nobody))
    }
    func testWhatCannotBeChangedIsRefused() { XCTAssertFalse(CA.set(CA.system, kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, UInt32(0))); XCTAssertFalse(CA.set(nobody, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, UInt32(1))) }
    func testADeviceThatIsGone() {   // as when a headset is turned off in the middle of it all
        let a = RealAudioOrders(), p: AudioDeviceIOProcID = { _, _, _, _, _, _, _ in noErr }
        XCTAssertNil(a.work(on: nobody) { _, _, _, _, _ in }); XCTAssertNotEqual(a.start(nobody, p), noErr); a.stop(nobody, p); a.remove(p, from: nobody); a.remove(aggregate: nobody); a.remove(tap: nobody); XCTAssertNil(CA.meter(nobody))
    }
    func testFollowing() { let stop = CA.listen(CA.system, kAudioHardwarePropertyDevices) { }; stop() }
    func testPrograms() {
        let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        if let finder { let p = CA.program(finder.processIdentifier); XCTAssertEqual(p?.id, "com.apple.finder"); XCTAssertEqual(p?.regular, true) }
        XCTAssertNil(CA.program(-5)); XCTAssertGreaterThan(CA.owner(of: getpid()), 0)
    }
    func testPermissionsAreReadWithoutAsking() { XCTAssertEqual(CA.canRecordApps, AudioPermission.granted); XCTAssertEqual(CA.micAccess, AVCaptureDevice.authorizationStatus(for: .audio)) }
}
