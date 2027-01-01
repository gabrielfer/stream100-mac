import AppKit
import AVFoundation
import CoreAudio

// MARK: What the engine asks of the Mac
struct Program { let id: String?; let name: String?; let regular: Bool }
/// Core Audio, or the devices and apps that exist only in the tests.
protocol SoundHardware: AnyObject, Sendable {
    func get<T: BitwiseCopyable>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ initial: T) -> T?
    @discardableResult func set<T: BitwiseCopyable>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ value: T) -> Bool
    func list(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> [AudioObjectID]
    func string(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> String?
    /// Returns what stops the notices.
    func listen(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ f: @escaping () -> Void) -> () -> Void
    func program(_ pid: pid_t) -> Program?
    /// The app a helper process works for.
    func owner(of pid: pid_t) -> pid_t
    func route(_ objects: [AudioObjectID], global: Bool, mix: Bool, outputUID: String, gain: Float) -> SoundRoute?
    func meter(_ mic: AudioObjectID) -> MicLevel?
    var canRecordApps: Bool { get }
    func askToRecordApps(_ done: @escaping (Bool) -> Void)
    var micAccess: AVAuthorizationStatus { get }
    func askForMic(_ done: @escaping () -> Void)
}
extension SoundHardware {
    var system: AudioObjectID { AudioObjectID(kAudioObjectSystemObject) }
    func get<T: BitwiseCopyable>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ initial: T) -> T? { get(id, s, kAudioObjectPropertyScopeGlobal, initial) }
    func listen(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ f: @escaping () -> Void) -> () -> Void { listen(id, s, kAudioObjectPropertyScopeGlobal, f) }
    func processes() -> [AudioObjectID] { list(system, kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal) }
    func hardware() -> [AudioObjectID] { list(system, kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal) }
    func hasInput(_ device: AudioObjectID) -> Bool { !list(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).isEmpty }
    func devices(_ process: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [AudioObjectID] { list(process, kAudioProcessPropertyDevices, scope) }
    func uid(_ id: AudioObjectID) -> String? { string(id, kAudioDevicePropertyDeviceUID) }
    func device(uid: String) -> AudioObjectID? { hardware().first { self.uid($0) == uid } }
}
/// The path the sound of an app takes through Stream 100. See `Route`.
protocol SoundRoute: AnyObject {
    var objects: [AudioObjectID] { get }
    var mix: Bool { get }
    var running: Bool { get }
    var startError: OSStatus { get }
    var stale: Bool { get set }
    var gain: Float { get set }
    func start()
    func stop()
    func stalledFor() -> TimeInterval
    func takePeaks() -> (Float, Float)
    func breakForTest()
}
protocol MicLevel: AnyObject {
    var device: AudioObjectID { get }
    func takePeak() -> Float
}

/// What happens to each block of sound. It runs on the audio thread, so it allocates nothing.
enum Mixer {
    /// The loudest sample, in any channel.
    static func peak(_ input: UnsafePointer<AudioBufferList>) -> Float {
        var top: Float = 0
        for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
            guard let s = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
            for i in 0..<Int(b.mDataByteSize) / 4 { top = max(top, abs(s[i])) }
        }
        return top
    }
    /// `st`: 0 target gain, 1 current gain, 2 left peak, 3 right peak. Returns false when no sound came.
    static func render(_ st: UnsafeMutablePointer<Float>, _ mix: Bool, _ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) -> Bool {
        let out = UnsafeMutableAudioBufferListPointer(output)
        for b in out { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        // The captured channels come after the device's own inputs, if it has any.
        guard let last = ins.last, let src = last.mData?.assumingMemoryBound(to: Float.self), last.mNumberChannels > 0, last.mDataByteSize > 0 else { return false }
        let ch = Int(last.mNumberChannels), frames = Int(last.mDataByteSize) / 4 / ch, right = ch > 1 ? 1 : 0
        let target = st[0]; var g = st[1]; let step = (target - g) / Float(max(frames, 1))
        var pl: Float = 0, pr: Float = 0
        let first = out.first, stereo = (first?.mNumberChannels ?? 0) >= 2
        let l = first?.mData?.assumingMemoryBound(to: Float.self)
        let r = stereo ? l : out.count > 1 ? out[1].mData?.assumingMemoryBound(to: Float.self) : nil
        let oc = Int(first?.mNumberChannels ?? 1), n = first.map { min(frames, Int($0.mDataByteSize) / 4 / max(oc, 1)) } ?? 0
        for i in 0..<frames {
            g += step
            let a = src[i * ch] * g, b = src[i * ch + right] * g
            pl = max(pl, abs(a)); pr = max(pr, abs(b))
            guard mix, i < n, let l else { continue }
            if stereo { l[i * oc] = a; l[i * oc + 1] = b }
            else if let r { l[i] = a; r[i] = b }
            else { l[i] = (a + b) / 2 }
        }
        st[1] = target; st[2] = max(st[2], pl); st[3] = max(st[3], pr)
        return true
    }
}

/// Notes only sound failures, so it is possible to know later what happened. Kept in the settings folder.
enum SoundLog {
    private static let clock = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()
    static func add(_ s: String) {
        let f = Config.folder.appendingPathComponent("sound.log"), line = clock.string(from: Date()) + "  " + s + "\n"
        if argument("--test-route") != nil { print("   >> " + s) }
        var old = (try? Data(contentsOf: f)) ?? Data(); if old.count > 100_000 { old = Data(old.suffix(50_000)) }
        try? (old + Data(line.utf8)).write(to: f)
    }
}

// MARK: Engine
struct AudioApp: Identifiable, Hashable {
    var id: String, name: String, objects: [AudioObjectID], playing: Bool, regular: Bool
}

@MainActor
final class AudioEngine: ObservableObject, Microphones {
    let mac: SoundHardware
    private let clock: () -> Date
    private var time: Date { clock() }
    @Published private(set) var apps: [AudioApp] = []
    @Published private(set) var permission: Bool
    @Published private(set) var systemVolume = 0.0
    @Published private(set) var systemMuted = false
    @Published private(set) var systemAdjustable = false
    @Published private(set) var micVolume = 0.0
    @Published private(set) var micMuted = false
    /// The microphone the knob controls: always the Mac's main one.
    @Published private(set) var micName = ""
    @Published private(set) var micBluetooth = false
    /// Some program is listening to a microphone, so the voice can be measured (the Mac shows its orange dot anyway).
    @Published private(set) var micActive = false
    /// The microphone Discord really has open, when it is not the main one. Discord's own menu can show another.
    @Published private(set) var strayMic: String?
    private var stray = StrayMic()
    var watchDiscordMic = false { didSet { if watchDiscordMic != oldValue { checkMic() } } }
    @Published private(set) var micUsers: Set<String> = []
    @Published private(set) var micAccess: AVAuthorizationStatus
    var onChange: (() -> Void)?

    private(set) var volumes: [String: AppVolume]
    private var wanted: Set<String> = []        // apps controlled by some knob
    private var solo: Set<String>?
    private var wantSystemMeter = false
    private var routes: [String: SoundRoute] = [:], systemRoute: SoundRoute?
    private var output = AudioObjectID(0), input = AudioObjectID(0), outputUID = ""
    private var removeDevice: [() -> Void] = [], removeProcess: [() -> Void] = []
    private var micRestores: [AudioObjectID: Float] = [:]   // muted by zero volume, per microphone
    private var micRestore: Float? { get { micRestores[input] } set { micRestores[input] = newValue } }
    /// The macOS level (0...1) that counts as 100% on the knob, per microphone. Only holds those that cannot be calculated.
    private(set) var micStandards: [String: Double]
    private var micFull = 1.0
    private var wantMicMeter = false, micMeter: MicLevel?, askedMic = false
    private var refreshPending = false

    /// Microphones without Bluetooth that have been the main one, most recent first.
    private(set) var wiredMics: [String]
    /// Never leaves a Bluetooth microphone as the main one: opening it puts the headset in call mode and makes all sound worse.
    var avoidBluetoothMic = false { didSet { if avoidBluetoothMic != oldValue { refusals = []; checkMic() } } }
    private var refusals: [Date] = [], refused = false
    init(volumes: [String: AppVolume], micStandards: [String: Double], wiredMics: [String] = [], avoidBluetoothMic: Bool = false, mac: SoundHardware = CA, clock: @escaping () -> Date = Date.init) {
        self.mac = mac; self.clock = clock; permission = mac.canRecordApps; micAccess = mac.micAccess
        self.volumes = volumes; self.micStandards = micStandards; self.wiredMics = wiredMics; self.avoidBluetoothMic = avoidBluetoothMic
        for s in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            _ = mac.listen(mac.system, s) { [weak self] in MainActor.assumeIsolated { self?.devicesChanged() } }
        }
        _ = mac.listen(mac.system, kAudioHardwarePropertyProcessObjectList) { [weak self] in MainActor.assumeIsolated { self?.scheduleRefresh() } }
        devicesChanged()
    }
    func requestPermission() {
        mac.askToRecordApps { [weak self] ok in self?.permission = ok; self?.rebuild() }
    }
    func recheckPermission() { let g = mac.canRecordApps; if g != permission { permission = g; rebuild() } }

    // Default devices
    private func devicesChanged() {
        findMic(); watchDevices()
        if output != routedOutput { rebuild() }   // changing only the microphone does not touch the sound that is playing
    }
    private var routedOutput: AudioObjectID?
    private func transport(_ d: AudioObjectID) -> UInt32 { mac.get(d, kAudioDevicePropertyTransportType, UInt32(0)) ?? 0 }
    private func isBluetooth(_ d: AudioObjectID) -> Bool { [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(transport(d)) }
    /// The microphone to go back to: the last one used that is still connected, another external one or the Mac's own.
    private func wiredMic() -> AudioObjectID? {
        let mics = mac.hardware().filter { !isBluetooth($0) && mac.hasInput($0) }
        for uid in wiredMics { if let m = mics.first(where: { mac.uid($0) == uid }) { return m } }
        let outside = [kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypePCI]
        return mics.first { outside.contains(transport($0)) } ?? mics.first { transport($0) == kAudioDeviceTransportTypeBuiltIn }
    }
    /// Returns true if the microphone was refused and macOS has been asked to switch.
    private func refuse(_ device: AudioObjectID) -> Bool {
        guard avoidBluetoothMic, isBluetooth(device) else { return false }
        let now = time; refusals.removeAll { now.timeIntervalSince($0) > 30 }
        if let last = refusals.last, now.timeIntervalSince(last) < 0.5 { return refused }   // the switch takes a moment
        guard refusals.count < 8, let other = wiredMic() else { return false }   // another program keeps insisting: do not fight forever
        refusals.append(now)
        let ok = mac.set(mac.system, kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, other); refused = ok
        SoundLog.add("\(mac.string(device, kAudioObjectPropertyName) ?? "Bluetooth") microphone became the main one, " + (ok ? "back to" : "could not go back to") + " \(mac.string(other, kAudioObjectPropertyName) ?? "?")")
        return ok
    }
    /// Other programs using a microphone right now, and which one.
    private func listeners() -> [(id: String, device: AudioObjectID)] {
        let me = getpid()
        var users: [(id: String, device: AudioObjectID)] = []
        for o in mac.processes() where mac.get(o, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1 {
            guard let pid: pid_t = mac.get(o, kAudioProcessPropertyPID, 0), pid > 0, pid != me else { continue }
            let owner = mac.owner(of: pid)
            guard owner != me else { continue }
            let id = (mac.program(owner) ?? mac.program(pid))?.id ?? "pid \(pid)"
            for d in mac.devices(o, kAudioObjectPropertyScopeInput) { users.append((id, d)) }
        }
        return users
    }
    func mic(usedBy id: String) -> AudioObjectID? { listeners().first { $0.id == id }?.device }
    /// Follows the Mac's main microphone. Returns true if it changed.
    @discardableResult private func findMic() -> Bool {
        let main: AudioObjectID = mac.get(mac.system, kAudioHardwarePropertyDefaultInputDevice, 0) ?? 0
        let device = refuse(main) ? wiredMic() ?? main : main
        let all = listeners(), using = Set(all.filter { $0.device == device }.map(\.id))
        if using != micUsers { micUsers = using }
        let changed = device != input
        if changed {
            input = device; hold[kAudioObjectPropertyScopeInput] = nil; waiting[kAudioObjectPropertyScopeInput] = nil
            micFull = fullLevel(of: device)
            // Never above the standard level: if it is amplifying, go back to it.
            if let v = micRaw, v > micFull + 0.005 { mac.set(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeInput, Float(micFull)) }
        }
        let name = mac.string(device, kAudioObjectPropertyName) ?? ""; if name != micName { micName = name }
        let wireless = isBluetooth(device); if wireless != micBluetooth { micBluetooth = wireless }
        let active = !using.isEmpty || !wireless && !all.isEmpty; if active != micActive { micActive = active }
        if changed, !wireless, let uid = mac.uid(device), wiredMics.first != uid { wiredMics = Array(([uid] + wiredMics.filter { $0 != uid }).prefix(5)) }
        findStrayMic(all.filter { $0.id == DiscordMute.bundleID }.map(\.device), main: device)
        updateMicMeter()
        return changed
    }
    private func findStrayMic(_ used: [AudioObjectID], main: AudioObjectID) {
        let name = stray.check(used: watchDiscordMic ? used : [], main: main, now: time).map { mac.string($0, kAudioObjectPropertyName) ?? "another microphone" }
        guard name != strayMic else { return }
        if let name { SoundLog.add("Discord is listening to \(name), not to \(micName)") }
        strayMic = name; onChange?()
    }
    private var micRaw: Double? { mac.get(input, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeInput, Float(0)).map(Double.init) }
    /// The standard volume of a microphone: the point without amplification (0 dB).
    private func fullLevel(of d: AudioObjectID) -> Double {
        let i = kAudioObjectPropertyScopeInput, uid = mac.uid(d) ?? ""
        if let s = micStandards[uid] { return s }
        guard let r = mac.get(d, kAudioDevicePropertyVolumeRangeDecibels, i, AudioValueRange()), r.mMaximum > 0 else { return 1 }   // the maximum is already 0 dB
        if r.mMinimum < 0, let zero = mac.get(d, kAudioDevicePropertyVolumeDecibelsToScalar, i, Float(0)), zero > 0.05, zero <= 1 { return Double(zero) }
        // A preamp that only adds gain: there is no neutral point, so use the level it was at.
        guard let now = mac.get(d, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, i, Float(0)), now > 0.02 else { return 1 }
        micStandards[uid] = Double(now)
        return Double(now)
    }
    /// Makes the microphone's current level count as 100%.
    func useCurrentMicAsFull() {
        guard let uid = mac.uid(input), let v = micRaw, v > 0.02 else { return }
        micStandards[uid] = v; micFull = v; hold[kAudioObjectPropertyScopeInput] = nil; readDevices()
    }
    var micInfo: String { String(format: "macOS level %.3f, 100%% = %.3f", micRaw ?? -1, micFull) }
    /// Checks from time to time, to let go of the microphone as soon as the other program does.
    func checkMic() {
        let s = mac.micAccess; if s != micAccess { micAccess = s }
        if findMic() { watchDevices() }
    }
    /// Only listens while another program uses a microphone. A Bluetooth headset's only when it is that same one: opening it makes the sound worse.
    private func updateMicMeter() {
        guard wantMicMeter, micActive, input != 0 else { micMeter = nil; return }
        if micAccess == .notDetermined, !askedMic { requestMic() }
        guard micAccess == .authorized else { micMeter = nil; return }
        if micMeter?.device != input { micMeter = nil; micMeter = mac.meter(input) }
    }
    func requestMic() {
        askedMic = true
        mac.askForMic { [weak self] in MainActor.assumeIsolated { self?.checkMic() } }
    }
    func micPeak() -> Float { micMeter?.takePeak() ?? 0 }
    private func watchDevices() {
        removeDevice.forEach { $0() }; removeDevice = []
        output = mac.get(mac.system, kAudioHardwarePropertyDefaultOutputDevice, 0) ?? 0
        outputUID = mac.uid(output) ?? ""
        for (d, sc) in [(output, kAudioObjectPropertyScopeOutput), (input, kAudioObjectPropertyScopeInput)] {
            for p in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute] {
                removeDevice.append(mac.listen(d, p, sc) { [weak self] in MainActor.assumeIsolated { self?.readDevices() } })
            }
        }
        // A Bluetooth headset changes its sample rate when it enters or leaves call mode, and the open routes stop.
        outputRate = mac.get(output, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0
        removeDevice.append(mac.listen(output, kAudioDevicePropertyNominalSampleRate) { [weak self] in MainActor.assumeIsolated { self?.rateChanged() } })
        hold = [:]; waiting = [:]
        readDevices()
    }
    private var outputRate = 0.0, rateChanges = 0
    private func rateChanged() {
        rateChanges += 1; let mine = rateChanges
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in   // several notices arrive per change: wait for the headset to settle
            guard let self, mine == rateChanges else { return }
            let now = mac.get(output, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0
            guard now > 0, now != outputRate else { return }
            SoundLog.add("output changed from \(Int(outputRate)) to \(Int(now)) Hz, reconnecting")
            outputRate = now; failures = [:]; rebuild()
        }
    }
    private func readDevices() {
        let vol = kAudioHardwareServiceDeviceProperty_VirtualMainVolume, o = kAudioObjectPropertyScopeOutput, i = kAudioObjectPropertyScopeInput
        let now = time
        if now > (hold[o] ?? .distantPast) {   // while turning, the requested value counts, not the echo from the system
            let v: Float? = mac.get(output, vol, o, Float(0))
            systemAdjustable = v != nil; systemVolume = Double(v ?? 1)
        }
        systemMuted = mac.get(output, kAudioDevicePropertyMute, o, UInt32(0)) == 1
        if now > (hold[i] ?? .distantPast) { micVolume = min(1, Double(mac.get(input, vol, i, Float(0)) ?? 1) / micFull) }
        micMuted = micRestore != nil || mac.get(input, kAudioDevicePropertyMute, i, UInt32(0)) == 1
        onChange?()
    }
    func setSystem(volume: Double) {
        let v = max(0, min(1, volume))
        if systemMuted && v > systemVolume { setSystem(muted: false) }
        guard systemAdjustable else { return }
        systemVolume = v; push(output, kAudioObjectPropertyScopeOutput, v); onChange?()
    }
    func setSystem(muted: Bool) { mac.set(output, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, UInt32(muted ? 1 : 0)); readDevices() }
    func setMic(volume: Double) {
        if micRestore != nil { micRestore = Float(max(0, min(1, volume)) * micFull); return }
        micVolume = max(0, min(1, volume)); push(input, kAudioObjectPropertyScopeInput, micVolume * micFull); onChange?()
    }
    // Setting the volume of a Bluetooth headset takes several ms. It happens on another queue and, if
    // several values arrive in the meantime, only the last one is applied.
    private let hal = DispatchQueue(label: "stream100.volume", qos: .userInteractive)
    private var waiting: [AudioObjectPropertyScope: (AudioObjectID, Double)] = [:], busy: Set<AudioObjectPropertyScope> = [], hold: [AudioObjectPropertyScope: Date] = [:]
    private func push(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope, _ v: Double) {
        waiting[scope] = (device, v); hold[scope] = time.addingTimeInterval(0.4)
        if !busy.contains(scope) { busy.insert(scope); drain(scope) }
    }
    private func drain(_ scope: AudioObjectPropertyScope) {
        guard let (device, v) = waiting.removeValue(forKey: scope) else {
            busy.remove(scope)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in self?.readDevices() }
            return
        }
        hal.async { [weak self, mac] in
            mac.set(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope, Float(v))
            DispatchQueue.main.async { self?.drain(scope) }
        }
    }
    var mainMic: AudioObjectID { input }
    func setMic(muted: Bool) { mute(muted, input) }
    func isMuted(_ mic: AudioObjectID) -> Bool { micRestores[mic] != nil || mac.get(mic, kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput, UInt32(0)) == 1 }
    func mute(_ muted: Bool, _ mic: AudioObjectID) {
        let sc = kAudioObjectPropertyScopeInput
        if !mac.set(mic, kAudioDevicePropertyMute, sc, UInt32(muted ? 1 : 0)) {
            // No hardware mute: set the gain to zero and restore it later.
            let vol = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
            if muted, micRestores[mic] == nil { micRestores[mic] = mic == input ? Float(micVolume * micFull) : mac.get(mic, vol, sc, Float(0)) ?? 1; mac.set(mic, vol, sc, Float(0)) }
            else if !muted, let r = micRestores[mic] { micRestores[mic] = nil; mac.set(mic, vol, sc, r) }
        }
        readDevices()
    }

    // Apps
    func volume(_ id: String) -> AppVolume { volumes[id] ?? AppVolume() }
    func set(_ id: String, _ v: AppVolume) {
        let new = AppVolume(volume: (max(0, min(1, v.volume)) * 1000).rounded() / 1000, muted: v.muted)
        volumes[id] = new == AppVolume() ? nil : new
        apply(id)
    }
    /// Puts the app back at 100% and stops controlling its sound.
    func reset(_ id: String) { volumes[id] = nil; routes[id] = nil; updateRoutes(); onChange?(); objectWillChange.send() }
    func configure(apps: Set<String>, systemMeter: Bool, micMeter: Bool, solo: Set<String>?) {
        if micMeter != wantMicMeter { wantMicMeter = micMeter; updateMicMeter() }
        guard apps != wanted || systemMeter != wantSystemMeter || solo != self.solo else { return }
        wanted = apps; wantSystemMeter = systemMeter; self.solo = solo
        updateRoutes()
    }
    private func effectiveGain(_ id: String) -> Float {
        let v = volume(id)
        if let solo, !solo.contains(id) { return 0 }
        return v.gain
    }
    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.refreshPending = false; self?.refreshApps() }
    }
    private func refreshApps() {
        if findMic() { watchDevices() }
        removeProcess.forEach { $0() }; removeProcess = []
        var found: [String: AudioApp] = [:]
        let me = getpid()
        for o in mac.processes() {
            guard let pid: pid_t = mac.get(o, kAudioProcessPropertyPID, 0), pid > 0, pid != me else { continue }
            var owner = mac.owner(of: pid); if owner <= 0 { owner = pid }
            guard owner != me, let app = mac.program(owner) ?? mac.program(pid), let id = app.id else { continue }
            let playing = mac.get(o, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1
            var a = found[id] ?? AudioApp(id: id, name: app.name ?? id, objects: [], playing: false, regular: app.regular)
            a.objects.append(o); a.playing = a.playing || playing; found[id] = a
            for s in [kAudioProcessPropertyIsRunningOutput, kAudioProcessPropertyIsRunningInput] {
                removeProcess.append(mac.listen(o, s) { [weak self] in MainActor.assumeIsolated { self?.scheduleRefresh() } })
            }
        }
        let list = found.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if list != apps { apps = list }
        updateRoutes(); onChange?()
    }
    /// The old routes stay until their replacements exist. Dropping them first would let every app play at full volume meanwhile.
    private func rebuild() {
        let start = time, count = routes.count
        routedOutput = output; routes.values.forEach { $0.stale = true }; systemRoute = nil; stopAt = [:]; refreshApps()
        if count > 0 { SoundLog.add("output is \(mac.string(output, kAudioObjectPropertyName) ?? "?") at \(Int(outputRate)) Hz, \(routes.values.filter { !$0.stale }.count) of \(count) apps reconnected in \(Int(time.timeIntervalSince(start) * 1000)) ms") }
    }
    private func updateRoutes() {
        guard permission else { routes = [:]; systemRoute = nil; return }
        guard !outputUID.isEmpty else { return }   // between two outputs: what exists keeps the apps silent
        let byID = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
        for id in routes.keys where byID[id] == nil || !needsRoute(id) { routes[id] = nil }
        for a in apps where needsRoute(a.id) { route(a) }
        let anyPlaying = apps.contains { $0.playing }
        if wantSystemMeter {
            if systemRoute == nil { systemRoute = mac.route([], global: true, mix: false, outputUID: outputUID, gain: 1) }
            if anyPlaying { stopAt[""] = nil; systemRoute?.start() } else { stopSoon("", systemRoute) }
        } else { systemRoute = nil }
    }
    private func needsRoute(_ id: String) -> Bool { wanted.contains(id) || effectiveGain(id) != 1 }
    private func route(_ a: AudioApp) {
        // Only starts controlling the sound when the volume leaves 100%; after that it stays, to avoid clicks.
        let g = effectiveGain(a.id), mix = g != 1 || (routes[a.id]?.mix ?? false)
        if routes[a.id]?.objects != a.objects || routes[a.id]?.mix != mix || routes[a.id]?.stale == true {
            if let new = mac.route(a.objects, global: false, mix: mix, outputUID: outputUID, gain: g) { routes[a.id] = new }
            else if (failures[a.id]?.count ?? 0) >= 3 { routes[a.id] = nil }   // it will not work: better loud than silent for good
            else { routes[a.id]?.stale = true }
        }
        routes[a.id]?.gain = g
        if a.playing { stopAt[a.id] = nil; routes[a.id]?.start() } else { stopSoon(a.id, routes[a.id]) }
    }
    // Turning the output on and off at every pause drops a Bluetooth headset's link: only turn it off after 5 s of silence.
    private var stopAt: [String: Date] = [:]
    private func stopSoon(_ id: String, _ r: SoundRoute?) { if r?.running == true, stopAt[id] == nil { stopAt[id] = time.addingTimeInterval(5) } }
    private func stopIdle() {
        for (id, t) in stopAt where t <= time { stopAt[id] = nil; id.isEmpty ? systemRoute?.stop() : routes[id]?.stop() }
    }
    // MARK: watchdog
    private var failures: [String: (count: Int, next: Date)] = [:]
    /// Every second: checks that the sound of each controlled app is really getting through, and restarts what stopped.
    func watch() {
        guard permission else { return }
        stopIdle()
        let current: AudioObjectID = mac.get(mac.system, kAudioHardwarePropertyDefaultOutputDevice, 0) ?? 0
        if current != output || (mac.uid(current) ?? "") != outputUID { SoundLog.add("output changed without notice"); return devicesChanged() }
        for a in apps where needsRoute(a.id) {
            // A missed notice that the app started or stopped playing.
            let playing = a.objects.contains { mac.get($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1 }
            if playing != a.playing { scheduleRefresh(); continue }
            guard playing else { failures[a.id] = nil; continue }
            let r = routes[a.id], wait = failures[a.id]
            let problem: String? = r == nil ? "no route to the output" : !r!.running ? "did not start (error \(r!.startError))" : r!.stalledFor() > 2.5 ? "stopped passing sound" : nil
            guard let problem else {
                if let w = wait, r!.stalledFor() < 1.5 { SoundLog.add("\(a.name): recovered after \(w.count) attempt(s)"); failures[a.id] = nil }
                continue
            }
            if let w = wait, w.next > time { continue }
            let n = (wait?.count ?? 0) + 1
            failures[a.id] = (n, time.addingTimeInterval([4, 10, 30, 60][min(n, 4) - 1]))   // trying too often disturbs a Bluetooth headset
            if n <= 3 || n % 20 == 0 { SoundLog.add("\(a.name): \(problem), restarting (\(n))") }
            routes[a.id]?.stale = true; route(a)
        }
        if let s = systemRoute, apps.contains(where: \.playing) {
            if s.running, s.stalledFor() < 1.5 { failures[""] = nil }
            else if !s.running || s.stalledFor() > 5, (failures[""]?.next ?? .distantPast) <= time {
                let n = (failures[""]?.count ?? 0) + 1
                failures[""] = (n, time.addingTimeInterval([4, 10, 30, 60][min(n, 4) - 1]))
                systemRoute = nil; updateRoutes()
            }
        }
    }
    func breakForTest(_ id: String, _ how: String) {
        switch how { case "stall": routes[id]?.breakForTest(); case "stop": routes[id]?.stop(); default: routes[id] = nil }
    }
    private func apply(_ id: String) { if permission, !outputUID.isEmpty, let a = apps.first(where: { $0.id == id }) { route(a) }; onChange?() }

    var routeInfo: [String] {
        apps.filter { routes[$0.id] != nil || needsRoute($0.id) }.map { a in
            let r = routes[a.id]
            return "\(a.id) playing \(a.playing) objects \(a.objects) | route \(r.map { "\($0.objects) mix \($0.mix) running \($0.running) gain \($0.gain)" } ?? "NONE")"
        }
    }
    func peaks() -> (system: (Float, Float), apps: [String: (Float, Float)]) {
        (systemRoute?.takePeaks() ?? (0, 0), routes.mapValues { $0.takePeaks() })
    }
    func shutdown() {
        routes = [:]; systemRoute = nil; micMeter = nil
        for (d, v) in micRestores { mac.set(d, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeInput, v) }
        micRestores = [:]
    }
}
