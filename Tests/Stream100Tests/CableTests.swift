import CStream100
import FakeUSB
import XCTest
@testable import Stream100Kit

/// The cable: what reaches the device, in which frame, and what happens when something fails.
final class CableTests: XCTestCase {
    private var device: Device!
    private let lock = NSLock()
    private var heard: [String] = []
    private var news: [String] { lock.lock(); defer { lock.unlock() }; return heard }
    private func note(_ s: String) { lock.lock(); heard.append(s); lock.unlock() }

    override func setUp() {
        fake_usb_reset(); heard = []; device = Device { fake_usb_open($0) }
        device.onConnection = { [unowned self] in note($0 ? "connected" : "disconnected") }; device.onRepaint = { [unowned self] in note("repaint") }; device.onSlot = { [unowned self] in note("slot") }
        device.onEvent = { [unowned self] in note("\($0)") }
    }
    override func tearDown() { device.stop(); XCTAssertEqual(fake_usb_opened(), 0, "nothing stays open") }

    private func wait(_ what: String, _ seconds: Double = 60, line: UInt = #line, _ ok: () -> Bool) {
        let end = Date() + seconds; var done = ok()
        while !done, Date() < end { usleep(2000); done = ok() }
        XCTAssertTrue(done, what, line: line)
    }
    private func start() { device.start(); wait("connected") { news == ["connected"] } }
    private struct Message { let frame: UInt64, packets: Int, number: Int, ops: [UInt8] }
    /// The next message on the cable, checked as the device does.
    private func next(line: UInt = #line) -> Message? {
        var b = [UInt8](repeating: 0, count: 20_000), frame: UInt64 = 0, n = 0
        wait("a message", line: line) { n = Int(fake_usb_take(&b, 20_000, &frame)); return n > 0 }
        guard n > 952 else { return nil }
        XCTAssertEqual(n % 952, 0, line: line); XCTAssertEqual(Array(b[0..<8]), Array("HERCULES".utf8), line: line); XCTAssertTrue(b[8..<952].allSatisfy { $0 == 0 }, line: line)
        let m = Array(b[952..<n]), size = Int(m[2]) | Int(m[3]) << 8
        XCTAssertEqual(Array(m[0..<2]), Array("SM".utf8), line: line); XCTAssertEqual(s100_crc(m, UInt32(size)), UInt16(m[4]) | UInt16(m[5]) << 8, line: line)
        XCTAssertEqual(n / 952, 1 + (size + 951) / 952, "no more packets than needed", line: line); XCTAssertTrue(m[(size - 1)...].allSatisfy { $0 == 0 }, "ends with a zero", line: line)
        return Message(frame: frame, packets: n / 952, number: Int(m[6]) | Int(m[7]) << 8, ops: Array(m[8..<(size - 1)]))
    }
    /// The next one that carries something.
    private func nextFull(line: UInt = #line) -> Message? { for _ in 0..<200 { guard let m = next(line: line) else { return nil }; if !m.ops.isEmpty { return m } }; XCTFail("nothing was sent", line: line); return nil }
    private func report(_ buttons: UInt8 = 0, _ knobs: [Int16] = [0, 0, 0, 0], tail: UInt8 = 0) {
        var r: [UInt8] = [1, buttons, 0]; for k in knobs { r += [UInt8(truncatingIfNeeded: k), UInt8(truncatingIfNeeded: k >> 8)] }; r.append(tail); fake_usb_report(r, UInt32(r.count))
    }

    // MARK: sending
    func testThePanelIsNeverLeftWithoutMessages() {
        start(); let all = (0..<8).compactMap { _ in next() }
        XCTAssertEqual(all.map(\.number), Array(1...8)); XCTAssertTrue(all.allSatisfy { $0.ops.isEmpty && $0.packets == 2 })
        for (a, b) in zip(all, all.dropFirst()) { XCTAssertGreaterThanOrEqual(b.frame, a.frame + 20, "never on top of the previous one") }
        XCTAssertEqual(device.stats.gaps, 0); XCTAssertEqual(device.stats.failed, 0); wait("the Mac said they left") { device.stats.completed >= 8 }
    }
    func testMessagesLeaveInOrderAndWhole() {
        let long = (0..<3000).map { UInt8($0 % 251 + 1) }
        start(); device.send([[1, 2, 3], long, [4]]); let all = (0..<3).compactMap { _ in nextFull() }
        XCTAssertEqual(all.map(\.ops), [[1, 2, 3], long, [4]]); XCTAssertEqual(all.map(\.packets), [2, 5, 2]); wait("sent") { device.pending == 0 }
    }
    func testAMessageThatDoesNotFitIsNotSent() {
        start(); device.send([]); device.send([UInt8](repeating: 7, count: 0x2c9f - 8)); XCTAssertEqual(device.pending, 0)
        device.send([UInt8](repeating: 7, count: 0x2c9f - 9)); XCTAssertEqual(nextFull()?.ops.count, 0x2c9f - 9, "the longest one")
    }
    func testAsksForTheNextFrameOnlyWithNothingLeftToSend() {
        start(); for _ in 0..<5 { device.send([9]) }; device.requestSlot(); wait("asked") { news.contains("slot") }; XCTAssertEqual(device.pending, 0)
        usleep(80_000); XCTAssertEqual(news.filter { $0 == "slot" }.count, 1, "once per request")
    }
    func testClearing() { start(); for _ in 0..<50 { device.send([5]) }; device.clearQueue(); XCTAssertEqual(device.pending, 0) }
    func testMeasuresTheDelay() {
        start(); XCTAssertEqual(device.takeLatency().count, 0); device.send([1]); _ = nextFull(); XCTAssertEqual(device.takeLatency().count, 0, "only what asks for it")
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); device.send([1], since: now - 50_000_000); device.send([2], since: now); _ = nextFull(); _ = nextFull(); _ = next()   // by the next one, those two were counted
        let l = device.takeLatency(); XCTAssertEqual(l.count, 2); XCTAssertGreaterThan(l.worst, 50); XCTAssertLessThan(l.average, l.worst); XCTAssertGreaterThan(l.average, 25); XCTAssertEqual(device.takeLatency().count, 0, "starts over")
    }

    // MARK: knobs and buttons
    func testTheControls() {
        start(); report(0, [100, 0, 0, 0]); report(0, [103, 0, 0, 0]); report(0, [103, 0, 0, -2]); report(0b0010_0001, [103, 0, 0, -2]); report(0b0010_0001, [103, 0, 0, -2]); report(0, [103, 0, 0, -2])
        wait("read") { news.count == 7 }
        XCTAssertEqual(news.dropFirst(), ["turn(knob: 0, steps: 3)", "turn(knob: 3, steps: -2)", "knob(0, down: true)", "button(1, down: true)", "knob(0, down: false)", "button(1, down: false)"], "the first report only says where they are")
    }
    func testReportsThatSayNothing() {
        start(); report(0); fake_usb_report([1, 0xff, 0], 3); report(0, tail: 9); report(1); wait("read") { news.count == 2 }; XCTAssertEqual(news, ["connected", "knob(0, down: true)"])
    }

    // MARK: failures
    func testTheCableIsPulledAndPutBack() {
        start(); report(0, [100, 0, 0, 0]); for _ in 0..<50 { device.send([5]) }
        fake_usb_set(FakeUSBMissing, 1); fake_usb_break(Int32(bitPattern: 0xe00002c0)); wait("noticed") { news.last == "disconnected" }; XCTAssertEqual(device.pending, 0); XCTAssertEqual(fake_usb_opened(), 0)
        fake_usb_set(FakeUSBMissing, 0); wait("came back") { news == ["connected", "disconnected", "connected"] }
        report(0, [500, 0, 0, 0]); report(0, [501, 0, 0, 0]); wait("read") { news.count == 4 }; XCTAssertEqual(news.last, "turn(knob: 0, steps: 1)", "the knob did not turn 400 counts while it was away")
    }
    func testAnAbortedReadingIsNotAFailure() { start(); fake_usb_break(Int32(bitPattern: 0xe00002eb)); usleep(50_000); XCTAssertEqual(news, ["connected"]) }
    func testWaitsForADeviceThatIsNotReady() {
        for (fault, value) in [(FakeUSBMissing, 1), (FakeUSBMissing, 2), (FakeUSBNoAlternate, 1), (FakeUSBNoPipe, 1), (FakeUSBNoPipe, 2), (FakeUSBNoSource, 1), (FakeUSBNoSource, 2)] as [(FakeUSBFault, Int32)] {
            fake_usb_reset(); fake_usb_set(fault, value); let d = Device { fake_usb_open($0) }; d.onConnection = { [unowned self] in note("\($0)") }; d.start(); usleep(60_000)
            XCTAssertEqual(news, [], "\(fault) \(value)"); XCTAssertEqual(fake_usb_opened(), 0, "what opened is closed again"); d.stop()
        }
        fake_usb_reset(); fake_usb_set(FakeUSBMissing, 2); device.start(); usleep(60_000); fake_usb_set(FakeUSBMissing, 0); wait("connected later") { news == ["connected"] }
    }
    func testADeviceThatStopsAnswering() {
        fake_usb_set(FakeUSBNoReading, 1); device.start(); wait("gave up") { news == ["disconnected"] }; fake_usb_set(FakeUSBNoReading, 0); wait("tried again") { news.last == "connected" }
        fake_usb_set(FakeUSBNoClock, 1); wait("no clock") { news.last == "disconnected" }
    }
    func testABusyMacRepaintsTheScreen() {
        start(); _ = next(); for _ in 0..<50 { device.send([5]) }; fake_usb_skip(200); wait("repainted") { news.contains("repaint") }
        XCTAssertEqual(device.stats.gaps, 1); XCTAssertEqual(device.pending, 0, "what was waiting is out of date"); XCTAssertEqual(news, ["connected", "repaint"])
    }
    func testAShortDelayOnlyMakesItScheduleFurtherAhead() {
        start(); for _ in 0..<5 { _ = next() }; XCTAssertLessThan(fake_usb_ahead(), 20); fake_usb_skip(45); wait("noticed") { device.stats.late == 1 }; XCTAssertEqual(device.stats.gaps, 0); XCTAssertEqual(news, ["connected"])
        wait("further ahead") { fake_usb_ahead() >= 40 }
    }
    func testAWriteTooLateIsScheduledAgain() {
        start(); fake_usb_set(FakeUSBTooOld, 1); device.send([1, 2]); XCTAssertEqual(nextFull()?.ops, [1, 2]); XCTAssertEqual(device.stats.failed, 0)
    }
    func testFailuresAreCountedAndTooManyOpenItAgain() {
        start(); fake_usb_set(FakeUSBBadPacket, 77); wait("counted") { device.stats.failed > 0 }; XCTAssertEqual(device.stats.last_error, 77); fake_usb_set(FakeUSBBadPacket, 0)
        let ok = device.stats.completed; wait("goes on") { device.stats.completed > ok + 2 }; XCTAssertEqual(news, ["connected"])
        fake_usb_set(FakeUSBRefusal, 88); wait("opened again") { news.last == "disconnected" }; XCTAssertEqual(device.stats.last_error, 88); XCTAssertGreaterThan(device.stats.failed, 100)
    }

    // MARK: starting and stopping
    func testNothingHappensWithoutStarting() {
        device.send([1]); device.requestSlot(); device.clearQueue(); XCTAssertEqual(device.pending, 0); XCTAssertEqual(device.stats.sent, 0); XCTAssertEqual(device.takeLatency().count, 0); device.stop(); XCTAssertEqual(news, [])
    }
    func testStartingTwiceAndStopping() {
        start(); device.start(); usleep(30_000); XCTAssertEqual(news, ["connected"]); device.stop(); let n = news; usleep(30_000); XCTAssertEqual(news, n, "silent after stopping")
        device.start(); wait("starts again") { news == ["connected", "connected"] }
    }
}
