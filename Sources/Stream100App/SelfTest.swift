import AppKit
import Carbon
import CoreAudio

/// The checks by hand on a real Mac (`--test-…`, `--measure`). The tests run them too, on a Mac that exists only there.
@MainActor struct SelfTest {
    var mac: SoundHardware = CA
    var standards: [String: Double] = [:]
    var say: (String) -> Void = { print($0) }
    /// In seconds. The app goes on working meanwhile.
    var wait: (Double) -> Void = { RunLoop.main.run(until: Date().addingTimeInterval($0)) }
    var tone: () -> Tone? = Tone.play

    /// `--test-spotify`: with Spotify open, changes shuffle, repeat and play/pause, and puts each one back.
    func spotify(_ s: SpotifyControl) {
        func show(_ what: String) { say("\(what): playing \(s.playing) shuffle \(s.shuffling) repeat \(s.repeating) denied \(s.denied)") }
        say("running \(s.running)"); s.refresh(); wait(1); show("before the permission")
        s.run(.shuffle)   // the first command waits here for the answer to macOS's question
        for _ in 0..<180 where !s.denied && !s.allowed { wait(0.5) }
        wait(1.5); show("shuffle"); guard s.allowed else { return say("stopped") }
        s.run(.shuffle); wait(1.5); show("shuffle back")
        s.run(.repeating); wait(1.5); show("repeat"); s.run(.repeating); wait(1.5); show("repeat back")
        s.run(.playPause); wait(2.5); show("play/pause"); s.run(.playPause); wait(1.5); show("play/pause back")
        say("done")
    }
    /// `--measure <seconds>`: measures the sound each process makes, without changing anything. `--series` also prints every reading.
    func measure(_ seconds: Int, series whole: Bool) {
        let out: AudioObjectID = mac.get(mac.system, kAudioHardwarePropertyDefaultOutputDevice, 0) ?? 0
        guard mac.canRecordApps, let uid = mac.uid(out) else { return say("no permission or no output") }
        say("output: \(mac.get(out, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0) Hz")
        var list: [(name: String, route: SoundRoute)] = []
        for o in mac.processes() {
            guard mac.get(o, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1, let pid: pid_t = mac.get(o, kAudioProcessPropertyPID, 0), pid != getpid() else { continue }
            let owner = mac.owner(of: pid), name = "\(pid) \(program(pid)) (owner: \(mac.program(owner)?.name ?? "\(owner)"))"
            if let r = mac.route([o], global: false, mix: false, outputUID: uid, gain: 1) { r.start(); list.append((name, r)) } else { say("not measured: \(name)") }
        }
        var series = [[Float]](repeating: [], count: list.count)
        for _ in 0..<seconds * 10 { wait(0.1); for i in list.indices { let p = list[i].route.takePeaks(); series[i].append(max(p.0, p.1)) } }
        for (i, it) in list.enumerated() {
            let all = series[i]
            if whole { say(it.name); say("   " + all.map { String(format: "%.3f", $0) }.joined(separator: " ")) }
            say(String(format: "peak %.4f  average %.4f  ", all.max() ?? 0, all.reduce(0, +) / Float(max(all.count, 1))) + it.name)
        }
    }
    /// The name of its program: helpers have no name of their own in macOS's list of apps.
    private func program(_ pid: pid_t) -> String {
        var path = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &path, 4096) > 0 ? URL(fileURLWithPath: String(cString: path)).lastPathComponent : "?"
    }
    /// `--test-call-mode <seconds>`: opens the Bluetooth headset's microphone, to see what happens when it enters and leaves call mode.
    func call(_ seconds: Int) {
        let headset = mac.hardware().first { mac.get($0, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeBluetooth && mac.hasInput($0) }
        guard let headset else { return say("no Bluetooth microphone") }
        var m = mac.meter(headset); say("open: \(m != nil)"); wait(Double(seconds)); m = nil; wait(1); say("closed")
    }
    /// `--test-mute <part of the name>`: mutes and unmutes a microphone that is not the main one and checks that the main one does not change.
    func mute(_ name: String) {
        let e = AudioEngine(volumes: [:], micStandards: standards, mac: mac), all = mac.hardware()
        say("main: \(e.micName) | bluetooth \(e.micBluetooth) | used by \(e.micUsers.sorted()) | Discord uses: \(e.mic(usedBy: DiscordMute.bundleID).flatMap { mac.string($0, kAudioObjectPropertyName) } ?? "none")")
        guard let d = all.first(where: { (mac.string($0, kAudioObjectPropertyName) ?? "").contains(name) && $0 != e.mainMic }) else { return say("no other microphone with that name") }
        for m in [true, false] { e.mute(m, d); wait(0.2); say("asked for mute \(m): \(name) \(e.isMuted(d)) | main \(e.isMuted(e.mainMic))") }
        e.shutdown()
    }
    /// `--test-route <app>`: controls only this app, causes failures and shows whether the watchdog restarts the sound.
    func route(_ id: String) {
        let e = AudioEngine(volumes: [id: AppVolume(volume: 0.5)], micStandards: standards, mac: mac)
        e.configure(apps: [id], systemMeter: false, micMeter: false, solo: nil)
        wait(1.5)
        guard let m = listener() else { return say("could not create the meter") }
        m.start(); wait(0.5)
        func show(_ what: String, _ seconds: Int) {
            var line: [String] = []
            for _ in 0..<seconds { e.watch(); for _ in 0..<2 { _ = m.takePeaks(); wait(0.5); line.append(String(format: "%.4f", m.takePeaks().0)) } }
            say(what + ": " + line.joined(separator: " "))
        }
        show("normal 50%", 3)
        for how in ["stall", "stop", "lose"] { e.breakForTest(id, how); show(how, how == "stall" ? 7 : 4) }
        e.set(id, AppVolume(volume: 1)); show("100%", 2)
        e.set(id, AppVolume(volume: 0)); show("0%", 2)
        e.set(id, AppVolume(volume: 0.5)); show("50% without failures", 15)
        e.shutdown(); say("done")
    }
    /// `--test-audio`: plays a quiet tone in a separate process and measures what comes out at different gains.
    func audio() {
        say("permission: \(mac.canRecordApps)")
        guard mac.canRecordApps else { return }
        guard let t = tone() else { return say("could not play the tone") }
        defer { t.stop() }
        var source: AudioObjectID?
        for _ in 0..<30 where source == nil { wait(0.1); source = object(t.pid) }
        guard let source, let r = mac.route([source], global: false, mix: true, outputUID: output, gain: 1) else { return say("could not create the route") }
        r.start(); wait(0.6)
        guard let m = listener() else { return say("could not create the meter") }
        m.start()
        for g in [Float(1), 0.25, 0, 1] {
            r.gain = g; wait(0.5); _ = r.takePeaks(); _ = m.takePeaks(); wait(0.5)
            say(String(format: "gain %.2f  calculated %.4f  measured output %.4f", g, r.takePeaks().0, m.takePeaks().0))
        }
    }
    private var output: String { mac.uid(mac.get(mac.system, kAudioHardwarePropertyDefaultOutputDevice, 0) ?? 0) ?? "" }
    private func object(_ pid: pid_t) -> AudioObjectID? { mac.processes().first { mac.get($0, kAudioProcessPropertyPID, pid_t(0)) == pid } }
    /// Measures what Stream 100 itself plays.
    private func listener() -> SoundRoute? { object(getpid()).flatMap { mac.route([$0], global: false, mix: false, outputUID: output, gain: 1) } }
}

/// A quiet sound in a process of its own, for `--test-audio`.
struct Tone {
    let pid: pid_t, stop: () -> Void
    static func wave(seconds: Int, rate: Int = 44100) -> Data {
        let n = rate * seconds
        var d = Data("RIFF".utf8)
        func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        le(UInt32(36 + n * 2)); d += Data("WAVEfmt ".utf8); le(UInt32(16)); le(UInt16(1)); le(UInt16(1)); le(UInt32(rate)); le(UInt32(rate * 2)); le(UInt16(2)); le(UInt16(16)); d += Data("data".utf8); le(UInt32(n * 2))
        for i in 0..<n { le(Int16(1000 * sin(Double(i) * 2 * .pi * 440 / Double(rate)))) }
        return d
    }
    static func play() -> Tone? {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("tone.wav"), p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); p.arguments = [wav.path]
        guard (try? wave(seconds: 8).write(to: wav)) != nil, (try? p.run()) != nil else { return nil }
        return Tone(pid: p.processIdentifier) { p.terminate(); try? FileManager.default.removeItem(at: wav) }
    }
}

nonisolated(unsafe) private var hotkeys = 0
extension SelfTest {
    /// `--test-hotkey`: registers shortcuts nothing uses, as another app would, and checks that the app's key presses reach them.
    static func hotkey() {
        guard SystemActions.canType else { return print("no Accessibility permission") }
        NSApplication.shared.setActivationPolicy(.accessory); NSApplication.shared.finishLaunching()
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetEventDispatcherTarget(), { _, _, _ in hotkeys += 1; return noErr }, 1, &spec, nil, nil)
        func pump(_ t: Double) {
            let end = Date().addingTimeInterval(t)
            while Date() < end { if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.05), inMode: .default, dequeue: true) { NSApp.sendEvent(e) } }
        }
        for (name, code) in [("K", 40), ("F13", 105), ("F19", 80), ("F5", 96), ("page down", 121), ("up", 126)] as [(String, UInt16)] {
            var ref: EventHotKeyRef?
            let ok = RegisterEventHotKey(UInt32(code), UInt32(controlKey | optionKey | shiftKey | cmdKey), EventHotKeyID(signature: 1, id: UInt32(code)), GetEventDispatcherTarget(), 0, &ref) == noErr
            pump(0.3); hotkeys = 0; SystemActions.press(Hotkey(keyCode: code, flags: 0x1E0000, label: "")); pump(0.5)
            print("⌃⌥⇧⌘\(name): \(!ok ? "could not register" : hotkeys == 1 ? "received" : "NOT received (\(hotkeys))")"); if let ref { UnregisterEventHotKey(ref) }
        }
        print("done")
    }
}
