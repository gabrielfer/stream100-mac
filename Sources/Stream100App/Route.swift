import AudioToolbox
import CoreAudio
import Foundation

/// What a route and a meter ask of Core Audio. The tests answer with sound that exists only there.
protocol AudioOrders: AnyObject, Sendable {
    func tap(_ d: CATapDescription) -> AudioObjectID?
    func aggregate(_ d: [String: Any]) -> AudioObjectID?
    /// `f` is called at each block of sound, on the audio thread.
    func work(on device: AudioObjectID, _ f: @escaping AudioDeviceIOBlock) -> AudioDeviceIOProcID?
    func start(_ device: AudioObjectID, _ p: AudioDeviceIOProcID) -> OSStatus
    func stop(_ device: AudioObjectID, _ p: AudioDeviceIOProcID)
    func remove(_ p: AudioDeviceIOProcID, from device: AudioObjectID)
    func remove(aggregate: AudioObjectID)
    func remove(tap: AudioObjectID)
}

/// Captures a group of processes. With `mix`, the original sound is silenced and played back with the gain applied;
/// without `mix`, it only measures the level and changes nothing.
final class Route: SoundRoute {
    let objects: [AudioObjectID], mix: Bool
    // 0 target gain, 1 current gain, 2 left peak, 3 right peak (read and written by the audio thread)
    private let shared = UnsafeMutablePointer<Float>.allocate(capacity: 4)
    private var tap = AudioObjectID(0), aggregate = AudioObjectID(0), proc: AudioDeviceIOProcID?
    private(set) var running = false, startError: OSStatus = 0
    /// Made for an output that changed: it only keeps the app silent until the new route takes over.
    var stale = false
    // Blocks of sound delivered: if this stops growing while the app plays, the route is stuck.
    private let blocks = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
    private var lastBlocks: UInt64 = 0, movedAt: Date
    private let orders: AudioOrders, clock: () -> Date

    init?(objects: [AudioObjectID], global: Bool = false, mix: Bool, outputUID: String, gain: Float, orders: AudioOrders = RealAudioOrders(), clock: @escaping () -> Date = Date.init) {
        self.objects = objects; self.mix = mix; self.orders = orders; self.clock = clock; movedAt = clock()
        shared.initialize(repeating: 0, count: 4); shared[0] = gain; shared[1] = gain; blocks.initialize(to: 0)
        let d = global ? CATapDescription(stereoGlobalTapButExcludeProcesses: []) : CATapDescription(stereoMixdownOfProcesses: objects)
        d.uuid = UUID(); d.isPrivate = true; d.name = "Stream100"
        d.muteBehavior = mix ? .muted : .unmuted
        // When one of these fails, `deinit` takes away what the ones before it left on the Mac.
        guard let t = orders.tap(d) else { return nil }
        tap = t
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Stream100", kAudioAggregateDeviceUIDKey: "stream100." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID, kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: d.uuid.uuidString]],
        ]
        guard let a = orders.aggregate(desc) else { return nil }
        aggregate = a
        let st = shared, mixing = mix, count = blocks
        proc = orders.work(on: aggregate) { _, input, _, output, _ in
            if Mixer.render(st, mixing, input, output) { count.pointee &+= 1 }
        }
        if proc == nil { return nil }
    }
    deinit {
        stop()
        if let proc { orders.remove(proc, from: aggregate) }
        if aggregate != 0 { orders.remove(aggregate: aggregate) }
        if tap != 0 { orders.remove(tap: tap) }
        shared.deallocate(); blocks.deallocate()
    }
    func start() {
        guard !running, let proc else { return }
        startError = orders.start(aggregate, proc)
        if startError == noErr { running = true; lastBlocks = blocks.pointee; movedAt = clock() }
    }
    /// Seconds since the last block of sound (call it from time to time).
    func stalledFor() -> TimeInterval {
        let n = blocks.pointee
        if n != lastBlocks { lastBlocks = n; movedAt = clock() }
        return clock().timeIntervalSince(movedAt)
    }
    func breakForTest() { if let proc { orders.stop(aggregate, proc) } }   // stops without notice, as in a macOS failure
    func stop() { if running, let proc { orders.stop(aggregate, proc); running = false; shared[2] = 0; shared[3] = 0 } }
    var gain: Float { get { shared[0] } set { shared[0] = newValue } }
    /// Peaks since the last reading.
    func takePeaks() -> (Float, Float) { let p = (shared[2], shared[3]); shared[2] = 0; shared[3] = 0; return p }
}

/// Measures the level of a microphone. The sound is not stored or passed on.
final class MicMeter: MicLevel {
    let device: AudioObjectID
    private static let queue = DispatchQueue(label: "stream100.mic", qos: .userInitiated)  // turning on a headset can take a while
    private let peak = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private var proc: AudioDeviceIOProcID?
    private let orders: AudioOrders

    init?(device: AudioObjectID, orders: AudioOrders = RealAudioOrders()) {
        self.device = device; self.orders = orders; peak.initialize(to: 0)
        let p = peak
        proc = orders.work(on: device) { _, input, _, _, _ in p[0] = max(p[0], Mixer.peak(input)) }
        guard let proc else { return nil }
        Self.queue.async { _ = orders.start(device, proc) }
    }
    func takePeak() -> Float { let v = peak[0]; peak[0] = 0; return v }
    deinit {
        let d = device, p = peak, proc = proc, orders = orders
        Self.queue.async { if let proc { orders.stop(d, proc); orders.remove(proc, from: d) }; p.deallocate() }
    }
}
