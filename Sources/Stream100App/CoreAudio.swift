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

/// The orders to Core Audio behind a `Route` and a `MicMeter`, one by one.
final class RealAudioOrders: AudioOrders {
    func tap(_ d: CATapDescription) -> AudioObjectID? { var id = AudioObjectID(0); return AudioHardwareCreateProcessTap(d, &id) == noErr ? id : nil }
    func aggregate(_ d: [String: Any]) -> AudioObjectID? { var id = AudioObjectID(0); return AudioHardwareCreateAggregateDevice(d as CFDictionary, &id) == noErr ? id : nil }
    func work(on device: AudioObjectID, _ f: @escaping AudioDeviceIOBlock) -> AudioDeviceIOProcID? { var p: AudioDeviceIOProcID?; return AudioDeviceCreateIOProcIDWithBlock(&p, device, nil, f) == noErr ? p : nil }
    func start(_ device: AudioObjectID, _ p: AudioDeviceIOProcID) -> OSStatus { AudioDeviceStart(device, p) }
    func stop(_ device: AudioObjectID, _ p: AudioDeviceIOProcID) { AudioDeviceStop(device, p) }
    func remove(_ p: AudioDeviceIOProcID, from device: AudioObjectID) { AudioDeviceDestroyIOProcID(device, p) }
    func remove(aggregate: AudioObjectID) { AudioHardwareDestroyAggregateDevice(aggregate) }
    func remove(tap: AudioObjectID) { AudioHardwareDestroyProcessTap(tap) }
}
