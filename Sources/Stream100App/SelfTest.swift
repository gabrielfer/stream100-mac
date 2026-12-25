import AppKit
import CoreAudio

/// `--teste-audio`: toca um tom baixo num processo à parte e mede o que sai com ganhos diferentes.
enum AudioSelfTest {
    /// `--medir <segundos>`: mede o som que cada processo produz, sem alterar nada.
    static func meter() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let resp = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid").map { unsafeBitCast($0, to: (@convention(c) (pid_t) -> pid_t).self) }
        let out: AudioObjectID = CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, 0) ?? 0
        guard AudioPermission.granted, let uid = CA.uid(out) else { return print("sem permissão ou saída") }
        print("saída:", CA.get(out, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0, "Hz")
        var list: [(String, Route)] = []
        for o in CA.processes() {
            guard CA.get(o, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1, let pid: pid_t = CA.get(o, kAudioProcessPropertyPID, 0), pid != getpid() else { continue }
            var path = [CChar](repeating: 0, count: 4096); proc_pidpath(pid, &path, 4096)
            let owner = resp?(pid) ?? 0, name = "\(pid) \(URL(fileURLWithPath: String(cString: path)).lastPathComponent) (dono: \(NSRunningApplication(processIdentifier: owner)?.localizedName ?? "\(owner)"))"
            if let r = Route(objects: [o], mix: false, outputUID: uid, gain: 1) { r.start(); list.append((name, r)) } else { print("não medido:", name) }
        }
        var top = [Float](repeating: 0, count: list.count), sum = top, n: Float = 0, series = [[Float]](repeating: [], count: list.count)
        for _ in 0..<(Int(argument("--medir") ?? "5") ?? 5) * 10 { usleep(100_000); n += 1; for i in list.indices { let p = list[i].1.takePeaks(), v = max(p.0, p.1); top[i] = max(top[i], v); sum[i] += v; series[i].append(v) } }
        if CommandLine.arguments.contains("--serie") { for i in list.indices { print(list[i].0); print("   " + series[i].map { String(format: "%.3f", $0) }.joined(separator: " ")) } }
        for i in list.indices { print(String(format: "pico %.4f  média %.4f  ", top[i], sum[i] / n) + list[i].0) }
    }
    /// `--teste-chamada <segundos>`: abre o microfone do fone Bluetooth, para ver o que acontece quando ele entra e sai do modo de chamada.
    static func call(_ seconds: Int) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let bt = CA.hardware().first { CA.get($0, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeBluetooth && (CA.uid($0) ?? "").hasSuffix(":input") }
        guard let bt else { return print("nenhum microfone Bluetooth") }
        var m: MicMeter? = MicMeter(device: bt); print("aberto: \(m != nil)"); sleep(UInt32(seconds)); m = nil; sleep(1); print("fechado")
    }
    /// `--teste-mudo <parte do nome>`: muta e desmuta um microfone que não é o principal e confere que o principal não muda.
    @MainActor static func mute(_ name: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let e = AudioEngine(volumes: [:], micStandards: Config.load().micStandards ?? [:]), all = CA.hardware()
        print("principal: \(e.micName) | bluetooth \(e.micBluetooth) | em uso por \(e.micUsers.sorted()) | Discord usa: \(e.mic(usedBy: DiscordMute.bundleID).flatMap { CA.string($0, kAudioObjectPropertyName) } ?? "nenhum")")
        guard let d = all.first(where: { (CA.string($0, kAudioObjectPropertyName) ?? "").contains(name) && $0 != e.mainMic }) else { return print("não achei outro microfone com esse nome") }
        for m in [true, false] { e.mute(m, d); usleep(200_000); print("pedi mudo \(m): \(name) \(e.isMuted(d)) | principal \(e.isMuted(e.mainMic))") }
        e.shutdown()
    }
    /// `--teste-rota <app>`: controla só esse app, provoca falhas e mostra se o vigia religa o som.
    @MainActor static func route(_ id: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let e = AudioEngine(volumes: [id: AppVolume(volume: 0.5)], micStandards: Config.load().micStandards ?? [:])
        e.configure(apps: [id], systemMeter: false, micMeter: false, solo: nil)
        func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        wait(1.5)
        let uid = CA.uid(CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, 0) ?? 0) ?? ""
        guard let me = CA.processes().first(where: { CA.get($0, kAudioProcessPropertyPID, pid_t(0)) == getpid() }), let m = Route(objects: [me], mix: false, outputUID: uid, gain: 1) else { return print("não criou o medidor") }
        m.start(); wait(0.5)
        func show(_ what: String, _ seconds: Int) {
            var line: [String] = []
            for _ in 0..<seconds { e.watch(); for _ in 0..<2 { _ = m.takePeaks(); wait(0.5); line.append(String(format: "%.4f", m.takePeaks().0)) } }
            print(what + ": " + line.joined(separator: " "))
        }
        show("normal 50%", 3)
        for how in ["travar", "desligar", "perder"] { e.breakForTest(id, how); show(how, how == "travar" ? 7 : 4) }
        e.set(id, AppVolume(volume: 1)); show("100%", 2)
        e.set(id, AppVolume(volume: 0)); show("0%", 2)
        e.set(id, AppVolume(volume: 0.5)); show("50% sem falhas", 15)
        e.shutdown(); print("fim")
    }
    static func run() {
        setvbuf(stdout, nil, _IOLBF, 0)
        print("permissão:", AudioPermission.granted)
        guard AudioPermission.granted else { return }
        let rate = 44100, n = rate * 8, wav = FileManager.default.temporaryDirectory.appendingPathComponent("tom.wav")
        var d = Data("RIFF".utf8)
        func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        le(UInt32(36 + n * 2)); d += Data("WAVEfmt ".utf8); le(UInt32(16)); le(UInt16(1)); le(UInt16(1)); le(UInt32(rate)); le(UInt32(rate * 2)); le(UInt16(2)); le(UInt16(16)); d += Data("data".utf8); le(UInt32(n * 2))
        for i in 0..<n { le(Int16(1000 * sin(Double(i) * 2 * .pi * 440 / Double(rate)))) }
        try! d.write(to: wav)
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); p.arguments = [wav.path]; try! p.run()
        defer { p.terminate(); try? FileManager.default.removeItem(at: wav) }
        func object(_ pid: pid_t) -> AudioObjectID? { CA.processes().first { CA.get($0, kAudioProcessPropertyPID, pid_t(0)) == pid } }
        var tone: AudioObjectID?
        for _ in 0..<30 where tone == nil { usleep(100_000); tone = object(p.processIdentifier) }
        let out: AudioObjectID = CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, 0) ?? 0
        guard let tone, let uid = CA.uid(out), let r = Route(objects: [tone], mix: true, outputUID: uid, gain: 1) else { return print("não criou a rota") }
        r.start(); usleep(600_000)
        guard let me = object(getpid()), let m = Route(objects: [me], mix: false, outputUID: uid, gain: 1) else { return print("não criou o medidor") }
        m.start()
        for g in [Float(1), 0.25, 0, 1] {
            r.gain = g; usleep(500_000); _ = r.takePeaks(); _ = m.takePeaks(); usleep(500_000)
            print(String(format: "ganho %.2f  calculado %.4f  saída medida %.4f", g, r.takePeaks().0, m.takePeaks().0))
        }
    }
}
