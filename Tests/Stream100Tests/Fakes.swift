import AppKit
import AVFoundation
import CoreAudio
import UniformTypeIdentifiers
import XCTest
@testable import Stream100App
@testable import Stream100Kit

// A Mac, a device and apps that exist only in the tests. Nothing here touches the real sound, microphone, Discord, Spotify or USB.

/// Time only passes when a test says so.
final class Clock { var now = Date(timeIntervalSinceReferenceDate: 800_000_000); func pass(_ s: Double) { now += s } }

/// To check that something was really let go.
final class Weak<T: AnyObject> { private(set) weak var it: T?; init(_ it: T) { self.it = it } }

/// A value changed by the test and by the queues of the app. Changing a part of it, such as an item of a dictionary, is a single step.
@propertyWrapper final class Shared<T>: @unchecked Sendable {
    private let lock = NSRecursiveLock(); private var value: T
    init(wrappedValue: T) { value = wrappedValue }
    var wrappedValue: T {
        get { lock.lock(); defer { lock.unlock() }; return value }
        _modify { lock.lock(); defer { lock.unlock() }; yield &value }
    }
}

/// For what happens on another queue.
@MainActor func eventually(_ what: String, line: UInt = #line, file: StaticString = #filePath, _ ok: @MainActor () -> Bool) async {
    var tries = 0, done = ok()
    while !done, tries < 500 { tries += 1; try? await Task.sleep(for: .milliseconds(20)); done = ok() }
    XCTAssertTrue(done, what, file: file, line: line)
}

final class FakeRoute: SoundRoute {
    let objects: [AudioObjectID], global: Bool, mix: Bool, output: String
    var running = false, startError: OSStatus = 0, stale = false, gain: Float, silentFor = 0.0, peaks: (Float, Float) = (0, 0), starts = 0, refusesToStart = false
    init(_ objects: [AudioObjectID], _ global: Bool, _ mix: Bool, _ output: String, _ gain: Float) { self.objects = objects; self.global = global; self.mix = mix; self.output = output; self.gain = gain }
    func start() { if refusesToStart { startError = -1 } else if !running { running = true; starts += 1 } }
    func stop() { running = false }
    func stalledFor() -> TimeInterval { silentFor }
    func takePeaks() -> (Float, Float) { defer { peaks = (0, 0) }; return peaks }
    func breakForTest() { silentFor = 100 }
}
final class FakeMeter: MicLevel {
    let device: AudioObjectID; var peak: Float = 0
    init(_ d: AudioObjectID) { device = d }
    func takePeak() -> Float { defer { peak = 0 }; return peak }
}

final class FakeSound: SoundHardware, @unchecked Sendable {
    struct Gear {
        var name: String, transport = kAudioDeviceTransportTypeUSB, input = false
        var volume: Float? = 1, mute: UInt32? = 0          // nil = the device has no such control
        var rate = 48000.0, range: AudioValueRange?, zero: Float?   // microphones: the range in dB, and where 0 dB is
    }
    struct Running { var pid: pid_t, plays = false, records: [AudioObjectID] = [] }
    static let speakers: AudioObjectID = 10, headset: AudioObjectID = 11, desk: AudioObjectID = 20, builtIn: AudioObjectID = 21, wireless: AudioObjectID = 22
    @Shared var gear: [AudioObjectID: Gear] = [
        speakers: Gear(name: "Speakers", volume: 0.5), headset: Gear(name: "Headset", transport: kAudioDeviceTransportTypeBluetooth, volume: 0.5),
        desk: Gear(name: "Desk mic", input: true), builtIn: Gear(name: "Mac mic", transport: kAudioDeviceTransportTypeBuiltIn, input: true),
        wireless: Gear(name: "Headset mic", transport: kAudioDeviceTransportTypeBluetooth, input: true),
    ]
    var output = speakers, input = desk
    var running: [AudioObjectID: Running] = [:], programs: [pid_t: Program] = [:], owners: [pid_t: pid_t] = [:]
    var canRecordApps = true, micAccess = AVAuthorizationStatus.authorized, askedForMic = 0
    var routes: [FakeRoute] = [], meters: [FakeMeter] = [], refusesRoutes = false, refusesMicrophone = false, answers = true, prepare: (FakeRoute) -> Void = { _ in }
    private(set) var notices: [Int: (AudioObjectID, AudioObjectPropertySelector, AudioObjectPropertyScope, () -> Void)] = [:], count = 0

    /// An app with one process. Objects are numbered 100, 101...
    @discardableResult func launch(_ id: String, _ name: String? = nil, plays: Bool = true, records: [AudioObjectID] = [], regular: Bool = true, helperOf owner: pid_t? = nil) -> AudioObjectID {
        let o = AudioObjectID(100 + running.count), pid = pid_t(1000 + running.count)
        running[o] = Running(pid: pid, plays: plays, records: records); programs[pid] = Program(id: id, name: name ?? id, regular: regular); owners[pid] = owner
        return o
    }
    func tell(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) { for n in notices.values where n.0 == id && n.1 == s { n.3() } }
    func use(output d: AudioObjectID) { output = d; tell(system, kAudioHardwarePropertyDefaultOutputDevice) }
    func use(input d: AudioObjectID) { input = d; tell(system, kAudioHardwarePropertyDefaultInputDevice) }
    func turn(_ d: AudioObjectID, to v: Float) { gear[d]!.volume = v; tell(d, kAudioHardwareServiceDeviceProperty_VirtualMainVolume) }

    private func value(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> Any? {
        guard answers else { return nil }
        switch s {
        case kAudioHardwarePropertyDefaultOutputDevice: return output
        case kAudioHardwarePropertyDefaultInputDevice: return input
        case kAudioProcessPropertyPID: return running[id]?.pid
        case kAudioProcessPropertyIsRunningOutput: return running[id].map { UInt32($0.plays ? 1 : 0) }
        case kAudioProcessPropertyIsRunningInput: return running[id].map { UInt32($0.records.isEmpty ? 0 : 1) }
        default: break
        }
        let g = gear[id]
        switch s {
        case kAudioDevicePropertyTransportType: return g?.transport
        case kAudioHardwareServiceDeviceProperty_VirtualMainVolume: return g?.volume
        case kAudioDevicePropertyMute: return g?.mute
        case kAudioDevicePropertyNominalSampleRate: return g?.rate
        case kAudioDevicePropertyVolumeRangeDecibels: return g?.range
        case kAudioDevicePropertyVolumeDecibelsToScalar: return g?.zero
        default: return nil
        }
    }
    func get<T: BitwiseCopyable>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ initial: T) -> T? { value(id, s) as? T }
    func set<T: BitwiseCopyable>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ v: T) -> Bool {
        switch s {
        case kAudioHardwarePropertyDefaultInputDevice: guard !refusesMicrophone else { return false }; input = v as! AudioObjectID; return true
        case kAudioHardwareServiceDeviceProperty_VirtualMainVolume: guard gear[id]?.volume != nil else { return false }; gear[id]!.volume = (v as! Float); return true
        case kAudioDevicePropertyMute: guard gear[id]?.mute != nil else { return false }; gear[id]!.mute = (v as! UInt32); return true
        default: XCTFail("nothing else should be changed on the Mac"); return false
        }
    }
    func list(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> [AudioObjectID] {
        guard answers else { return [] }
        return switch s {
        case kAudioHardwarePropertyProcessObjectList: running.keys.sorted()
        case kAudioHardwarePropertyDevices: gear.keys.sorted()
        case kAudioDevicePropertyStreams: gear[id]?.input == true ? [1] : []
        case kAudioProcessPropertyDevices: running[id]?.records ?? []
        default: []
        }
    }
    func string(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> String? { !answers ? nil : gear[id].map { s == kAudioDevicePropertyDeviceUID ? "uid-\(id)" : $0.name } }
    func listen(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ f: @escaping () -> Void) -> () -> Void {
        count += 1; let n = count; notices[n] = (id, s, scope, f)
        return { [weak self] in self?.notices[n] = nil }
    }
    func program(_ pid: pid_t) -> Program? { programs[pid] }
    func owner(of pid: pid_t) -> pid_t { owners[pid] ?? pid }
    func route(_ objects: [AudioObjectID], global: Bool, mix: Bool, outputUID: String, gain: Float) -> SoundRoute? {
        guard !refusesRoutes else { return nil }
        let r = FakeRoute(objects, global, mix, outputUID, gain); prepare(r); routes.append(r); return r
    }
    func meter(_ mic: AudioObjectID) -> MicLevel? { let m = FakeMeter(mic); meters.append(m); return m }
    func askToRecordApps(_ done: @escaping (Bool) -> Void) { canRecordApps = true; done(true) }
    func askForMic(_ done: @escaping () -> Void) { askedForMic += 1; micAccess = .authorized; done() }
}

/// The device: keeps what was sent to its screen.
final class FakeSurface: Surface {
    var onEvent: ((ControlEvent) -> Void)?, onConnection: ((Bool) -> Void)?, onRepaint: (() -> Void)?, onSlot: (() -> Void)?
    var pending = 0, sent: [[UInt8]] = [], asked = 0, running = false
    func start() { running = true }
    func stop() { running = false }
    func send(_ ops: [UInt8], since: UInt64) { sent.append(ops) }
    func requestSlot() { asked += 1 }
    func clearQueue() {}
    var stats = Stats(), latency = Latency()
    func takeLatency() -> Latency { defer { latency = Latency() }; return latency }
}

/// Everything else on the Mac: writes down the orders instead of carrying them out.
@MainActor final class FakeDesk: Desk {
    var orders: [String] = [], windowOpen = true, front: ((AppRef) -> Void)?, lock: ((Bool) -> Void)?
    func media(_ m: SystemActions.Media) { orders.append("\(m)") }
    func press(_ h: Hotkey) { orders.append("press \(h.keyCode)") }
    func askToType() { orders.append("ask for Accessibility") }
    func open(path: String) { orders.append("open \(path)") }
    func open(link: String) { orders.append("browse \(link)") }
    func followForeground(_ f: @escaping @MainActor (AppRef) -> Void) { front = f }
    func followLock(_ f: @escaping @MainActor (Bool) -> Void) { lock = f }
    // Not the real icons: on a virtual Mac, the part of macOS that draws them may never answer.
    func icon(app id: String) -> NSImage? { id == "com.apple.finder" ? icon(file: id) : nil }
    func icon(file path: String) -> NSImage { NSImage(size: NSSize(width: 64, height: 64), flipped: false) { NSColor.systemBlue.setFill(); $0.fill(); return true } }
    var canType = false, hasSpotify = true, opensAtLogin = false, password = "", picks: [URL] = [], refusal: Error?
    func openAtLogin(_ on: Bool) throws { if let refusal { throw refusal }; opensAtLogin = on }
    func choose(_ types: [UTType], in folder: URL?) -> URL? { orders.append("choose \(types.map(\.identifier).joined(separator: " "))"); return picks.isEmpty ? nil : picks.removeFirst() }
    func open(_ p: Privacy) { orders.append("settings \(p)") }
    func reopenDiscord() { orders.append("reopen Discord") }
    func beep() { orders.append("beep") }
    func showWindow() { orders.append("show the window") }
    func quit() { orders.append("quit") }
}

/// A Discord window: a tree whose items are told apart by a made-up process number, which is never contacted.
final class FakeDiscord: DiscordWindow, @unchecked Sendable {
    struct Item { var role = "", label = "", classes: [String] = [], children: [Int] = [], on: Bool? }
    static let mute = 9001, deafen = 9002
    @Shared var items: [Int: Item] = [:]
    @Shared var log: [String] = []
    @Shared var allowed = true
    @Shared var process: pid_t? = 77
    @Shared var ignoresPresses = false
    @Shared var shortcutWorks = true
    @Shared var reads = 0
    var muted: Bool? { get { items[Self.mute]?.on } set { items[Self.mute]?.on = newValue } }

    init(labels: [String] = ["Mute", "Deafen"]) {
        items[1] = Item(children: Array(2...60)); for i in 2...60 { items[i] = Item(label: "message") }   // a window with something in it
        items[60] = Item(classes: ["panels_abc"], children: [61, 62]); items[61] = Item(role: "AXButton", label: "Name"); items[62] = Item(children: [Self.mute, Self.deafen, 63]); items[63] = Item(role: "AXButton", label: "Settings")
        items[Self.mute] = Item(role: kAXCheckBoxRole, label: labels[0], on: false); items[Self.deafen] = Item(role: kAXCheckBoxRole, label: labels[1], on: false)
    }
    /// Something opened on top: the window answers, without the user panel.
    func hidePanel() { items[60]?.classes = [] }
    func showPanel() { items[60]?.classes = ["panels_abc"] }
    private func number(_ e: AXUIElement) -> Int { var p: pid_t = 0; AXUIElementGetPid(e, &p); return Int(p) }
    func pid(current: pid_t) -> pid_t? { process }
    func root(_ pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(1) }
    func node(_ e: AXUIElement) -> DiscordMute.Node {
        reads += 1; guard let i = items[number(e)] else { return .init() }
        return .init(role: i.role, label: i.label, classes: i.classes, children: i.children.map { AXUIElementCreateApplication(pid_t($0)) })
    }
    func isOn(_ e: AXUIElement) -> Bool? { items[number(e)]?.on }
    func press(_ e: AXUIElement) { log.append("press \(number(e))"); if !ignoresPresses { items[number(e)]?.on?.toggle() } }
    func sendShortcut(to pid: pid_t) { log.append("shortcut"); if shortcutWorks { items[Self.mute]?.on?.toggle() } }
    func pause(_ seconds: TimeInterval) {}
}

final class FakeSpotify: SpotifyApp, @unchecked Sendable {
    @Shared var state: [String: Bool] = ["pShu": false, "pRep": false]
    @Shared private(set) var log: [String] = []
    @Shared var playing = false
    @Shared var answer = noErr
    var running = true, played: (@MainActor (Bool) -> Void)?, quit: (@MainActor () -> Void)?
    private func note(_ s: String) { log.append(s) }
    private func text(_ c: FourCharCode) -> String { String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: c >> $0) }, as: UTF8.self) }

    @MainActor func open(_ then: @escaping @MainActor () -> Void) { if !running { note("open"); running = true }; then() }
    func permission(ask: Bool) -> OSStatus { if ask { note("ask") }; return answer }
    func send(_ e: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        let order = text(e.eventID), object = e.paramDescriptor(forKeyword: keyDirectObject)
        // A property arrives as an object specifier; its name is under "seld".
        let name = object?.forKeyword(SpotifyEvents.code("seld")).map { text($0.typeCodeValue) } ?? ""
        switch order {
        case "getd": return name == "pPlS" ? NSAppleEventDescriptor(enumCode: SpotifyEvents.code(playing ? "kPSP" : "kPSp")) : state[name].map { NSAppleEventDescriptor(boolean: $0) }
        case "setd": let on = e.paramDescriptor(forKeyword: SpotifyEvents.code("data"))?.booleanValue; state[name] = on; note("\(name) \(on == true)")
        case "PCtx": note("play \(object?.stringValue ?? "?")")
        default: note(order)
        }
        return nil
    }
    func follow(played: @escaping @MainActor (Bool) -> Void, quit: @escaping @MainActor () -> Void) { self.played = played; self.quit = quit }
}

/// Core Audio seen from a route: writes down the orders and hands out made-up numbers. Nothing is captured or played.
final class FakeAudio: AudioOrders, @unchecked Sendable {
    @Shared private(set) var log: [String] = []
    @Shared private(set) var block: AudioDeviceIOBlock?
    private(set) var taps: [CATapDescription] = [], aggregates: [[String: Any]] = []
    var fails = "", status = noErr
    private func note(_ s: String) -> Bool { log.append(s); return s != fails }
    func tap(_ d: CATapDescription) -> AudioObjectID? { taps.append(d); return note("tap") ? 50 : nil }
    func aggregate(_ d: [String: Any]) -> AudioObjectID? { aggregates.append(d); return note("aggregate") ? 60 : nil }
    func work(on device: AudioObjectID, _ f: @escaping AudioDeviceIOBlock) -> AudioDeviceIOProcID? { guard note("work on \(device)") else { return nil }; block = f; return { _, _, _, _, _, _, _ in noErr } }
    func start(_ device: AudioObjectID, _ p: AudioDeviceIOProcID) -> OSStatus { _ = note("start \(device)"); return status }
    func stop(_ device: AudioObjectID, _ p: AudioDeviceIOProcID) { _ = note("stop \(device)") }
    func remove(_ p: AudioDeviceIOProcID, from device: AudioObjectID) { block = nil; _ = note("remove work on \(device)") }
    func remove(aggregate: AudioObjectID) { _ = note("remove aggregate \(aggregate)") }
    func remove(tap: AudioObjectID) { _ = note("remove tap \(tap)") }

    /// A block of sound, left and right in turns, as macOS delivers it. Returns what was played.
    @discardableResult func deliver(_ sound: [Float]) -> [Float] {
        var heard = sound, played = [Float](repeating: 9, count: sound.count), t = AudioTimeStamp()
        let size = UInt32(sound.count * 4)
        heard.withUnsafeMutableBytes { h in played.withUnsafeMutableBytes { p in
            var a = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: size, mData: h.baseAddress)), b = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: size, mData: p.baseAddress))
            block?(&t, &a, &t, &b, &t)
        } }
        return played
    }
}
