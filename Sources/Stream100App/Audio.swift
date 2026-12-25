import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio

// MARK: Core Audio básico
enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func get<T>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ initial: T) -> T? { get(id, s, kAudioObjectPropertyScopeGlobal, initial) }
    static func get<T>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ initial: T) -> T? {
        var a = address(s, scope), v = initial, n = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v) == noErr ? v : nil
    }
    @discardableResult
    static func set<T>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ value: T) -> Bool {
        var a = address(s, scope), v = value, can: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(id, &a, &can) == noErr, can.boolValue else { return false }
        return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v) == noErr
    }
    private static func list(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = address(s, scope), n: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &n) == noErr, n > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(n) / 4)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &n, &ids) == noErr ? ids.filter { $0 != 0 } : []
    }
    static func processes() -> [AudioObjectID] { list(system, kAudioHardwarePropertyProcessObjectList) }
    static func hardware() -> [AudioObjectID] { list(system, kAudioHardwarePropertyDevices) }
    static func hasInput(_ device: AudioObjectID) -> Bool { !list(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).isEmpty }
    static func devices(_ process: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [AudioObjectID] { list(process, kAudioProcessPropertyDevices, scope) }
    static func uid(_ id: AudioObjectID) -> String? { string(id, kAudioDevicePropertyDeviceUID) }
    static func string(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> String? {
        var a = address(s), n = UInt32(MemoryLayout<CFString?>.size), v: Unmanaged<CFString>?
        return AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v) == noErr ? v?.takeRetainedValue() as String? : nil
    }
    static func listen(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ f: @escaping () -> Void) -> () -> Void {
        var a = address(s, scope)
        let block: AudioObjectPropertyListenerBlock = { _, _ in f() }
        AudioObjectAddPropertyListenerBlock(id, &a, .main, block)
        return { var a = address(s, scope); AudioObjectRemovePropertyListenerBlock(id, &a, .main, block) }
    }
}

/// Permissão "Gravação de Áudio do Sistema", necessária para o volume por app.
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

// MARK: Rota de áudio
/// Captura um grupo de processos. Em `mix`, o som original é silenciado e devolvido com o ganho aplicado;
/// sem `mix`, só mede o nível e não altera nada.
final class Route {
    let objects: [AudioObjectID], mix: Bool
    // 0 ganho alvo, 1 ganho atual, 2 pico esq., 3 pico dir. (lido e escrito pela thread de áudio)
    private let shared = UnsafeMutablePointer<Float>.allocate(capacity: 4)
    private var tap = AudioObjectID(0), aggregate = AudioObjectID(0), proc: AudioDeviceIOProcID?
    private(set) var running = false, startError: OSStatus = 0
    // Blocos de som entregues: se parar de subir com o app tocando, a rota travou.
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
            if Route.render(st, mixing, input, output) { count.pointee &+= 1 }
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
    /// Segundos desde o último bloco de som (chamar de tempos em tempos).
    func stalledFor() -> TimeInterval {
        let n = blocks.pointee
        if n != lastBlocks { lastBlocks = n; movedAt = Date() }
        return Date().timeIntervalSince(movedAt)
    }
    func breakForTest() { if let proc { AudioDeviceStop(aggregate, proc) } }   // para sem avisar, como numa falha do macOS
    func stop() { if running, let proc { AudioDeviceStop(aggregate, proc); running = false; shared[2] = 0; shared[3] = 0 } }
    var gain: Float { get { shared[0] } set { shared[0] = newValue } }
    /// Picos desde a última leitura.
    func takePeaks() -> (Float, Float) { let p = (shared[2], shared[3]); shared[2] = 0; shared[3] = 0; return p }

    private static func render(_ st: UnsafeMutablePointer<Float>, _ mix: Bool, _ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) -> Bool {
        let out = UnsafeMutableAudioBufferListPointer(output)
        for b in out { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        // Os canais da captura vêm depois das entradas do próprio dispositivo, se houver.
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

/// Anota só as falhas de som, para dar para saber depois o que houve. Fica na pasta da configuração.
enum SoundLog {
    private static let clock = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()
    static func add(_ s: String) {
        let f = Config.folder.appendingPathComponent("sound.log"), line = clock.string(from: Date()) + "  " + s + "\n"
        if argument("--teste-rota") != nil { print("   >> " + s) }
        var old = (try? Data(contentsOf: f)) ?? Data(); if old.count > 100_000 { old = Data(old.suffix(50_000)) }
        try? (old + Data(line.utf8)).write(to: f)
    }
}

/// Mede o nível de um microfone. Não guarda nem repassa o som.
final class MicMeter {
    let device: AudioObjectID
    private static let queue = DispatchQueue(label: "stream100.mic", qos: .userInitiated)  // ligar um fone pode demorar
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

// MARK: Motor
struct AudioApp: Identifiable, Hashable {
    var id: String, name: String, objects: [AudioObjectID], playing: Bool, regular: Bool
}

@MainActor
final class AudioEngine: ObservableObject {
    @Published private(set) var apps: [AudioApp] = []
    @Published private(set) var permission = AudioPermission.granted
    @Published private(set) var systemVolume = 0.0
    @Published private(set) var systemMuted = false
    @Published private(set) var systemAdjustable = false
    @Published private(set) var micVolume = 0.0
    @Published private(set) var micMuted = false
    /// Microfone que o knob controla: sempre o principal do Mac.
    @Published private(set) var micName = ""
    @Published private(set) var micBluetooth = false
    /// Algum programa está ouvindo um microfone, então dá para medir a voz (o Mac já mostra o aviso laranja de qualquer jeito).
    @Published private(set) var micActive = false
    @Published private(set) var micUsers: Set<String> = []
    @Published private(set) var micAccess = AVCaptureDevice.authorizationStatus(for: .audio)
    var onChange: (() -> Void)?

    private(set) var volumes: [String: AppVolume]
    private var wanted: Set<String> = []        // apps que algum knob controla
    private var solo: Set<String>?
    private var wantSystemMeter = false
    private var routes: [String: Route] = [:], systemRoute: Route?
    private var output = AudioObjectID(0), input = AudioObjectID(0), outputUID = ""
    private var removeDevice: [() -> Void] = [], removeProcess: [() -> Void] = []
    private var micRestores: [AudioObjectID: Float] = [:]   // mudo por volume zero, por microfone
    private var micRestore: Float? { get { micRestores[input] } set { micRestores[input] = newValue } }
    /// Nível do macOS (0...1) que vale 100% no knob, por microfone. Só guarda os que não dá para calcular.
    private(set) var micStandards: [String: Double]
    private var micFull = 1.0
    private var wantMicMeter = false, micMeter: MicMeter?, askedMic = false
    private var refreshPending = false
    private let responsible: (@convention(c) (pid_t) -> pid_t)? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: (@convention(c) (pid_t) -> pid_t).self) }

    /// Microfones sem Bluetooth que já foram o principal, do mais recente ao mais antigo.
    private(set) var wiredMics: [String]
    /// Nunca deixa um microfone Bluetooth como principal: abri-lo põe o fone em modo de chamada e piora todo o som.
    var avoidBluetoothMic = false { didSet { if avoidBluetoothMic != oldValue { refusals = []; checkMic() } } }
    private var refusals: [Date] = []
    init(volumes: [String: AppVolume], micStandards: [String: Double], wiredMics: [String] = [], avoidBluetoothMic: Bool = false) {
        self.volumes = volumes; self.micStandards = micStandards; self.wiredMics = wiredMics; self.avoidBluetoothMic = avoidBluetoothMic
        for s in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            _ = CA.listen(CA.system, s) { [weak self] in MainActor.assumeIsolated { self?.devicesChanged() } }
        }
        _ = CA.listen(CA.system, kAudioHardwarePropertyProcessObjectList) { [weak self] in MainActor.assumeIsolated { self?.scheduleRefresh() } }
        devicesChanged()
    }
    func requestPermission() {
        AudioPermission.request { [weak self] ok in self?.permission = ok; self?.rebuild() }
    }
    func recheckPermission() { let g = AudioPermission.granted; if g != permission { permission = g; rebuild() } }

    // Dispositivos padrão
    private func devicesChanged() {
        findMic(); watchDevices()
        if output != routedOutput { rebuild() }   // trocar só o microfone não mexe no som que está tocando
    }
    private var routedOutput: AudioObjectID?
    private static func transport(_ d: AudioObjectID) -> UInt32 { CA.get(d, kAudioDevicePropertyTransportType, UInt32(0)) ?? 0 }
    private static func isBluetooth(_ d: AudioObjectID) -> Bool { [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(transport(d)) }
    /// O microfone para onde voltar: o último usado que ainda está ligado, outro externo ou o do Mac.
    private func wiredMic() -> AudioObjectID? {
        let mics = CA.hardware().filter { !Self.isBluetooth($0) && CA.hasInput($0) }
        for uid in wiredMics { if let m = mics.first(where: { CA.uid($0) == uid }) { return m } }
        let outside = [kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypePCI]
        return mics.first { outside.contains(Self.transport($0)) } ?? mics.first { Self.transport($0) == kAudioDeviceTransportTypeBuiltIn }
    }
    /// Devolve true se o microfone foi recusado e a troca já foi pedida ao macOS.
    private func refuse(_ device: AudioObjectID) -> Bool {
        guard avoidBluetoothMic, Self.isBluetooth(device) else { return false }
        let now = Date(); refusals.removeAll { now.timeIntervalSince($0) > 30 }
        if let last = refusals.last, now.timeIntervalSince(last) < 0.5 { return true }   // a troca leva um instante
        guard refusals.count < 8, let other = wiredMic() else { return false }   // outro programa insistindo: não briga sem parar
        refusals.append(now)
        let ok = CA.set(CA.system, kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, other)
        SoundLog.add("\(CA.string(device, kAudioObjectPropertyName) ?? "Bluetooth") microphone became the main one, " + (ok ? "back to" : "could not go back to") + " \(CA.string(other, kAudioObjectPropertyName) ?? "?")")
        return ok
    }
    /// Outros programas que estão usando um microfone agora, e qual.
    private func listeners() -> [(id: String, device: AudioObjectID)] {
        let me = getpid()
        var users: [(id: String, device: AudioObjectID)] = []
        for o in CA.processes() where CA.get(o, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1 {
            guard let pid: pid_t = CA.get(o, kAudioProcessPropertyPID, 0), pid > 0, pid != me else { continue }
            let owner = responsible?(pid) ?? pid
            guard owner != me else { continue }
            let id = (NSRunningApplication(processIdentifier: owner) ?? NSRunningApplication(processIdentifier: pid))?.bundleIdentifier ?? "pid \(pid)"
            for d in CA.devices(o, kAudioObjectPropertyScopeInput) { users.append((id, d)) }
        }
        return users
    }
    func mic(usedBy id: String) -> AudioObjectID? { listeners().first { $0.id == id }?.device }
    /// Segue o microfone principal do Mac. Devolve true se ele mudou.
    @discardableResult private func findMic() -> Bool {
        let main: AudioObjectID = CA.get(CA.system, kAudioHardwarePropertyDefaultInputDevice, 0) ?? 0
        let device = refuse(main) ? wiredMic() ?? main : main
        let all = listeners(), using = Set(all.filter { $0.device == device }.map(\.id))
        if using != micUsers { micUsers = using }
        let changed = device != input
        if changed {
            input = device; hold[kAudioObjectPropertyScopeInput] = nil; waiting[kAudioObjectPropertyScopeInput] = nil
            micFull = fullLevel(of: device)
            // Nunca acima do padrão: se estiver amplificando, volta para ele.
            if let v = micRaw, v > micFull + 0.005 { CA.set(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeInput, Float(micFull)) }
        }
        let name = CA.string(device, kAudioObjectPropertyName) ?? ""; if name != micName { micName = name }
        let wireless = Self.isBluetooth(device); if wireless != micBluetooth { micBluetooth = wireless }
        let active = !using.isEmpty || !wireless && !all.isEmpty; if active != micActive { micActive = active }
        if changed, !wireless, let uid = CA.uid(device), wiredMics.first != uid { wiredMics = Array(([uid] + wiredMics.filter { $0 != uid }).prefix(5)) }
        updateMicMeter()
        return changed
    }
    private var micRaw: Double? { CA.get(input, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeInput, Float(0)).map(Double.init) }
    /// O volume padrão de um microfone: o ponto sem amplificação (0 dB).
    private func fullLevel(of d: AudioObjectID) -> Double {
        let i = kAudioObjectPropertyScopeInput, uid = CA.uid(d) ?? ""
        if let s = micStandards[uid] { return s }
        guard let r = CA.get(d, kAudioDevicePropertyVolumeRangeDecibels, i, AudioValueRange()), r.mMaximum > 0 else { return 1 }   // o máximo já é 0 dB
        if r.mMinimum < 0, let zero = CA.get(d, kAudioDevicePropertyVolumeDecibelsToScalar, i, Float(0)), zero > 0.05, zero <= 1 { return Double(zero) }
        // Pré-amplificador que só soma ganho (Elgato Wave): não há ponto neutro, então vale o nível em que ele estava.
        guard let now = CA.get(d, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, i, Float(0)), now > 0.02 else { return 1 }
        micStandards[uid] = Double(now)
        return Double(now)
    }
    /// Passa a tratar o nível atual do microfone como 100%.
    func useCurrentMicAsFull() {
        guard let uid = CA.uid(input), let v = micRaw, v > 0.02 else { return }
        micStandards[uid] = v; micFull = v; hold[kAudioObjectPropertyScopeInput] = nil; readDevices()
    }
    var micInfo: String { String(format: "nível no macOS %.3f, 100%% = %.3f", micRaw ?? -1, micFull) }
    /// Confere de tempos em tempos, para soltar o microfone assim que o outro programa soltar.
    func checkMic() {
        let s = AVCaptureDevice.authorizationStatus(for: .audio); if s != micAccess { micAccess = s }
        if findMic() { watchDevices() }
    }
    /// Só escuta enquanto outro programa usa um microfone. O de um fone Bluetooth, só se for ele mesmo: abri-lo piora o som.
    private func updateMicMeter() {
        guard wantMicMeter, micActive, input != 0 else { micMeter = nil; return }
        if micAccess == .notDetermined, !askedMic { requestMic() }
        guard micAccess == .authorized else { micMeter = nil; return }
        if micMeter?.device != input { micMeter = nil; micMeter = MicMeter(device: input) }
    }
    func requestMic() {
        askedMic = true
        AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.checkMic() } } }
    }
    func micPeak() -> Float { micMeter?.takePeak() ?? 0 }
    private func watchDevices() {
        removeDevice.forEach { $0() }; removeDevice = []
        output = CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, 0) ?? 0
        outputUID = CA.uid(output) ?? ""
        for (d, sc) in [(output, kAudioObjectPropertyScopeOutput), (input, kAudioObjectPropertyScopeInput)] {
            for p in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute] {
                removeDevice.append(CA.listen(d, p, sc) { [weak self] in MainActor.assumeIsolated { self?.readDevices() } })
            }
        }
        // Um fone Bluetooth muda de taxa ao entrar ou sair do modo de chamada, e as rotas abertas param.
        outputRate = CA.get(output, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0
        removeDevice.append(CA.listen(output, kAudioDevicePropertyNominalSampleRate) { [weak self] in MainActor.assumeIsolated { self?.rateChanged() } })
        hold = [:]; waiting = [:]
        readDevices()
    }
    private var outputRate = 0.0, rateChanges = 0
    private func rateChanged() {
        rateChanges += 1; let mine = rateChanges
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in   // chegam vários avisos por troca: espera o fone estabilizar
            guard let self, mine == rateChanges else { return }
            let now = CA.get(output, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0
            guard now > 0, now != outputRate else { return }
            SoundLog.add("output changed from \(Int(outputRate)) to \(Int(now)) Hz, reconnecting")
            outputRate = now; failures = [:]; rebuild()
        }
    }
    private func readDevices() {
        let vol = kAudioHardwareServiceDeviceProperty_VirtualMainVolume, o = kAudioObjectPropertyScopeOutput, i = kAudioObjectPropertyScopeInput
        let now = Date()
        if now > (hold[o] ?? .distantPast) {   // durante o giro vale o valor pedido, não o eco do sistema
            let v: Float? = CA.get(output, vol, o, Float(0))
            systemAdjustable = v != nil; systemVolume = Double(v ?? 1)
        }
        systemMuted = CA.get(output, kAudioDevicePropertyMute, o, UInt32(0)) == 1
        if now > (hold[i] ?? .distantPast) { micVolume = min(1, Double(CA.get(input, vol, i, Float(0)) ?? 1) / micFull) }
        micMuted = micRestore != nil || CA.get(input, kAudioDevicePropertyMute, i, UInt32(0)) == 1
        onChange?()
    }
    func setSystem(volume: Double) {
        let v = max(0, min(1, volume))
        if systemMuted && v > systemVolume { setSystem(muted: false) }
        guard systemAdjustable else { return }
        systemVolume = v; push(output, kAudioObjectPropertyScopeOutput, v); onChange?()
    }
    func setSystem(muted: Bool) { CA.set(output, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, UInt32(muted ? 1 : 0)); readDevices() }
    func setMic(volume: Double) {
        if micRestore != nil { micRestore = Float(max(0, min(1, volume)) * micFull); return }
        micVolume = max(0, min(1, volume)); push(input, kAudioObjectPropertyScopeInput, micVolume * micFull); onChange?()
    }
    // Ajustar o volume de um fone Bluetooth leva vários ms. Faz isso em outra fila e, se chegarem
    // vários valores no meio tempo, aplica só o último.
    private let hal = DispatchQueue(label: "stream100.volume", qos: .userInteractive)
    private var waiting: [AudioObjectPropertyScope: (AudioObjectID, Double)] = [:], busy: Set<AudioObjectPropertyScope> = [], hold: [AudioObjectPropertyScope: Date] = [:]
    private func push(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope, _ v: Double) {
        waiting[scope] = (device, v); hold[scope] = Date().addingTimeInterval(0.4)
        if !busy.contains(scope) { busy.insert(scope); drain(scope) }
    }
    private func drain(_ scope: AudioObjectPropertyScope) {
        guard let (device, v) = waiting.removeValue(forKey: scope) else {
            busy.remove(scope)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in self?.readDevices() }
            return
        }
        hal.async { [weak self] in
            CA.set(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope, Float(v))
            DispatchQueue.main.async { self?.drain(scope) }
        }
    }
    var mainMic: AudioObjectID { input }
    func setMic(muted: Bool) { mute(muted, input) }
    func isMuted(_ mic: AudioObjectID) -> Bool { micRestores[mic] != nil || CA.get(mic, kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput, UInt32(0)) == 1 }
    func mute(_ muted: Bool, _ mic: AudioObjectID) {
        let sc = kAudioObjectPropertyScopeInput
        if !CA.set(mic, kAudioDevicePropertyMute, sc, UInt32(muted ? 1 : 0)) {
            // Sem mudo por hardware: zera o ganho e devolve depois.
            let vol = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
            if muted, micRestores[mic] == nil { micRestores[mic] = mic == input ? Float(micVolume * micFull) : CA.get(mic, vol, sc, Float(0)) ?? 1; CA.set(mic, vol, sc, Float(0)) }
            else if !muted, let r = micRestores[mic] { micRestores[mic] = nil; CA.set(mic, vol, sc, r) }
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
    /// Volta o app a 100% e deixa de controlar o som dele.
    func reset(_ id: String) { volumes[id] = nil; routes[id] = nil; updateRoutes(); onChange?(); objectWillChange.send() }
    func configure(apps: Set<String>, systemMeter: Bool, micMeter: Bool, solo: Set<String>?) {
        if micMeter != wantMicMeter { wantMicMeter = micMeter; updateMicMeter() }
        guard apps != wanted || systemMeter != wantSystemMeter || solo != self.solo else { return }
        wanted = apps; wantSystemMeter = systemMeter; self.solo = solo
        updateRoutes()
    }
    private func effectiveGain(_ id: String) -> Float {
        let v = volume(id)
        if v.muted || (solo.map { !$0.contains(id) } ?? false) { return 0 }
        return Float(v.volume * v.volume)   // curva mais natural que a linear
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
        for o in CA.processes() {
            guard let pid: pid_t = CA.get(o, kAudioProcessPropertyPID, 0), pid > 0, pid != me else { continue }
            var owner = responsible?(pid) ?? pid; if owner <= 0 { owner = pid }
            guard owner != me, let app = NSRunningApplication(processIdentifier: owner) ?? NSRunningApplication(processIdentifier: pid), let id = app.bundleIdentifier else { continue }
            let playing = CA.get(o, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1
            var a = found[id] ?? AudioApp(id: id, name: app.localizedName ?? id, objects: [], playing: false, regular: app.activationPolicy == .regular)
            a.objects.append(o); a.playing = a.playing || playing; found[id] = a
            for s in [kAudioProcessPropertyIsRunningOutput, kAudioProcessPropertyIsRunningInput] {
                removeProcess.append(CA.listen(o, s) { [weak self] in MainActor.assumeIsolated { self?.scheduleRefresh() } })
            }
        }
        let list = found.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if list != apps { apps = list }
        updateRoutes(); onChange?()
    }
    private func rebuild() { routedOutput = output; routes = [:]; systemRoute = nil; stopAt = [:]; refreshApps() }
    private func updateRoutes() {
        guard permission, !outputUID.isEmpty else { routes = [:]; systemRoute = nil; return }
        let byID = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
        for id in routes.keys where byID[id] == nil || !needsRoute(id) { routes[id] = nil }
        for a in apps where needsRoute(a.id) { route(a) }
        let anyPlaying = apps.contains { $0.playing }
        if wantSystemMeter {
            if systemRoute == nil { systemRoute = Route(objects: [], global: true, mix: false, outputUID: outputUID, gain: 1) }
            if anyPlaying { stopAt[""] = nil; systemRoute?.start() } else { stopSoon("", systemRoute) }
        } else { systemRoute = nil }
    }
    private func needsRoute(_ id: String) -> Bool { wanted.contains(id) || effectiveGain(id) != 1 }
    private func route(_ a: AudioApp) {
        // Só passa a controlar o som quando o volume sai de 100%; depois disso fica assim, para não dar estalos.
        let g = effectiveGain(a.id), mix = g != 1 || (routes[a.id]?.mix ?? false)
        if routes[a.id]?.objects != a.objects || routes[a.id]?.mix != mix {
            routes[a.id] = nil
            routes[a.id] = Route(objects: a.objects, mix: mix, outputUID: outputUID, gain: g)
        }
        routes[a.id]?.gain = g
        if a.playing { stopAt[a.id] = nil; routes[a.id]?.start() } else { stopSoon(a.id, routes[a.id]) }
    }
    // Ligar e desligar a saída a cada pausa derruba o canal de um fone Bluetooth: só desliga depois de 5 s parado.
    private var stopAt: [String: Date] = [:]
    private func stopSoon(_ id: String, _ r: Route?) { if r?.running == true, stopAt[id] == nil { stopAt[id] = Date().addingTimeInterval(5) } }
    private func stopIdle() {
        for (id, t) in stopAt where t <= Date() { stopAt[id] = nil; id.isEmpty ? systemRoute?.stop() : routes[id]?.stop() }
    }
    // MARK: vigia
    private var failures: [String: (count: Int, next: Date)] = [:]
    /// A cada segundo: confere se o som de cada app controlado está mesmo passando e religa o que parou.
    func watch() {
        guard permission else { return }
        stopIdle()
        let current: AudioObjectID = CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, 0) ?? 0
        if current != output || (CA.uid(current) ?? "") != outputUID { SoundLog.add("output changed without notice"); return devicesChanged() }
        for a in apps where needsRoute(a.id) {
            // Aviso perdido de que o app começou ou parou de tocar.
            let playing = a.objects.contains { CA.get($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1 }
            if playing != a.playing { scheduleRefresh(); continue }
            guard playing else { failures[a.id] = nil; continue }
            let r = routes[a.id], wait = failures[a.id]
            let problem: String? = r == nil ? "no route to the output" : !r!.running ? "did not start (error \(r!.startError))" : r!.stalledFor() > 2.5 ? "stopped passing sound" : nil
            guard let problem else {
                if let w = wait, r!.stalledFor() < 1.5 { SoundLog.add("\(a.name): recovered after \(w.count) attempt(s)"); failures[a.id] = nil }
                continue
            }
            if let w = wait, w.next > Date() { continue }
            let n = (wait?.count ?? 0) + 1
            failures[a.id] = (n, Date().addingTimeInterval([4, 10, 30, 60][min(n, 4) - 1]))   // insistir demais atrapalha um fone Bluetooth
            if n <= 3 || n % 20 == 0 { SoundLog.add("\(a.name): \(problem), restarting (\(n))") }
            routes[a.id] = nil; route(a)
        }
        if let s = systemRoute, apps.contains(where: \.playing) {
            if s.running, s.stalledFor() < 1.5 { failures[""] = nil }
            else if !s.running || s.stalledFor() > 5, (failures[""]?.next ?? .distantPast) <= Date() {
                let n = (failures[""]?.count ?? 0) + 1
                failures[""] = (n, Date().addingTimeInterval([4, 10, 30, 60][min(n, 4) - 1]))
                systemRoute = nil; updateRoutes()
            }
        }
    }
    func breakForTest(_ id: String, _ how: String) {
        switch how { case "travar": routes[id]?.breakForTest(); case "desligar": routes[id]?.stop(); default: routes[id] = nil }
    }
    private func apply(_ id: String) { if permission, !outputUID.isEmpty, let a = apps.first(where: { $0.id == id }) { route(a) }; onChange?() }

    var routeInfo: [String] {
        apps.filter { routes[$0.id] != nil || needsRoute($0.id) }.map { a in
            let r = routes[a.id]
            return "\(a.id) tocando \(a.playing) objetos \(a.objects) | rota \(r.map { "\($0.objects) mix \($0.mix) ligada \($0.running) ganho \($0.gain)" } ?? "NENHUMA")"
        }
    }
    func peaks() -> (system: (Float, Float), apps: [String: (Float, Float)]) {
        (systemRoute?.takePeaks() ?? (0, 0), routes.mapValues { $0.takePeaks() })
    }
    func shutdown() {
        routes = [:]; systemRoute = nil; micMeter = nil
        for (d, v) in micRestores { CA.set(d, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeInput, v) }
        micRestores = [:]
    }
}
