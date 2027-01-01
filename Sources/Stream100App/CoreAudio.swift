import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio

// The part that only passes orders to macOS. What to do with them is decided in Audio.swift, where the tests can check it.

// MARK: Core Audio basics
/// The real Core Audio and the permissions around it.
final class CoreAudio: SoundHardware, @unchecked Sendable {
    private let responsible: (@convention(c) (pid_t) -> pid_t)? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: (@convention(c) (pid_t) -> pid_t).self) }
    private func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    func get<T: BitwiseCopyable>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ initial: T) -> T? {
        var a = address(s, scope), v = initial, n = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v) == noErr ? v : nil
    }
    func set<T: BitwiseCopyable>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ value: T) -> Bool {
        var a = address(s, scope), v = value, can: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(id, &a, &can) == noErr, can.boolValue else { return false }
        return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v) == noErr
    }
    func list(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> [AudioObjectID] {
        var a = address(s, scope), n: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &n) == noErr, n > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(n) / 4)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &n, &ids) == noErr ? ids.filter { $0 != 0 } : []
    }
    func string(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> String? {
        var a = address(s), n = UInt32(MemoryLayout<CFString?>.size), v: Unmanaged<CFString>?
        return AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v) == noErr ? v?.takeRetainedValue() as String? : nil
    }
    func listen(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ f: @escaping () -> Void) -> () -> Void {
        var a = address(s, scope)
        let block: AudioObjectPropertyListenerBlock = { _, _ in f() }
        AudioObjectAddPropertyListenerBlock(id, &a, .main, block)
        return { [self] in var a = address(s, scope); AudioObjectRemovePropertyListenerBlock(id, &a, .main, block) }
    }
    func program(_ pid: pid_t) -> Program? { NSRunningApplication(processIdentifier: pid).map { Program(id: $0.bundleIdentifier, name: $0.localizedName, regular: $0.activationPolicy == .regular) } }
    func owner(of pid: pid_t) -> pid_t { responsible?(pid) ?? pid }
    func route(_ objects: [AudioObjectID], global: Bool, mix: Bool, outputUID: String, gain: Float) -> SoundRoute? { Route(objects: objects, global: global, mix: mix, outputUID: outputUID, gain: gain) }
    func meter(_ mic: AudioObjectID) -> MicLevel? { MicMeter(device: mic) }
    var canRecordApps: Bool { AudioPermission.granted }
    func askToRecordApps(_ done: @escaping (Bool) -> Void) { AudioPermission.request(done) }
    var micAccess: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }
    func askForMic(_ done: @escaping () -> Void) { AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async(execute: done) } }
}
let CA = CoreAudio()

/// The "System Audio Recording" permission, needed for the volume of each app.
enum AudioPermission {
    private static let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW)
    private static let service = "kTCCServiceAudioCapture" as CFString
    static var granted: Bool {
        typealias F = @convention(c) (CFString, CFDictionary?) -> Int
        guard let p = dlsym(tcc, "TCCAccessPreflight") else { return false }
        return unsafeBitCast(p, to: F.self)(service, nil) == 0
    }
    static func request(_ done: @escaping (Bool) -> Void) {
        typealias F = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
        guard let p = dlsym(tcc, "TCCAccessRequest") else { return done(false) }
        unsafeBitCast(p, to: F.self)(service, nil) { ok in DispatchQueue.main.async { done(ok) } }
    }
}

// MARK: Audio route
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
    private var lastBlocks: UInt64 = 0, movedAt = Date()

    init?(objects: [AudioObjectID], global: Bool = false, mix: Bool, outputUID: String, gain: Float) {
        self.objects = objects; self.mix = mix
        shared.initialize(repeating: 0, count: 4); shared[0] = gain; shared[1] = gain; blocks.initialize(to: 0)
        let d = global ? CATapDescription(stereoGlobalTapButExcludeProcesses: []) : CATapDescription(stereoMixdownOfProcesses: objects)
        d.uuid = UUID(); d.isPrivate = true; d.name = "Stream100"
        d.muteBehavior = mix ? .muted : .unmuted
        guard AudioHardwareCreateProcessTap(d, &tap) == noErr else { return nil }
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Stream100", kAudioAggregateDeviceUIDKey: "stream100." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID, kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: d.uuid.uuidString]],
        ]
        guard AudioHardwareCreateAggregateDevice(desc as CFDictionary, &aggregate) == noErr else { return nil }
        let st = shared, mixing = mix, count = blocks
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, input, _, output, _ in
            if Mixer.render(st, mixing, input, output) { count.pointee &+= 1 }
        }
        guard status == noErr, proc != nil else { return nil }
    }
    deinit {
        stop()
        if let proc { AudioDeviceDestroyIOProcID(aggregate, proc) }
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        shared.deallocate(); blocks.deallocate()
    }
    func start() {
        guard !running, let proc else { return }
        startError = AudioDeviceStart(aggregate, proc)
        if startError == noErr { running = true; lastBlocks = blocks.pointee; movedAt = Date() }
    }
    /// Seconds since the last block of sound (call it from time to time).
    func stalledFor() -> TimeInterval {
        let n = blocks.pointee
        if n != lastBlocks { lastBlocks = n; movedAt = Date() }
        return Date().timeIntervalSince(movedAt)
    }
    func breakForTest() { if let proc { AudioDeviceStop(aggregate, proc) } }   // stops without notice, as in a macOS failure
    func stop() { if running, let proc { AudioDeviceStop(aggregate, proc); running = false; shared[2] = 0; shared[3] = 0 } }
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

    init?(device: AudioObjectID) {
        self.device = device; peak.initialize(to: 0)
        let p = peak
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, _, _, _ in
            var top: Float = 0
            for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
                guard let s = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for i in 0..<Int(b.mDataByteSize) / 4 { top = max(top, abs(s[i])) }
            }
            p[0] = max(p[0], top)
        }
        guard status == noErr, let proc else { return nil }
        Self.queue.async { AudioDeviceStart(device, proc) }
    }
    func takePeak() -> Float { let v = peak[0]; peak[0] = 0; return v }
    deinit {
        let d = device, p = peak, proc = proc
        Self.queue.async { if let proc { AudioDeviceStop(d, proc); AudioDeviceDestroyIOProcID(d, proc) }; p.deallocate() }
    }
}
