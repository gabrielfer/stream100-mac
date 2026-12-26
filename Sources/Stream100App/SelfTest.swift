import AppKit
import Carbon
import CoreAudio

nonisolated(unsafe) private var hotkeys = 0

/// `--test-audio`: plays a quiet tone in a separate process and measures what comes out at different gains.
enum AudioSelfTest {
    /// `--test-hotkey`: registers shortcuts nothing uses, as another app would, and checks that the app's key presses reach them.
    @MainActor static func hotkey() {
        setvbuf(stdout, nil, _IOLBF, 0)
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
    /// `--test-spotify`: with Spotify open, changes shuffle, repeat and play/pause, and puts each one back.
    @MainActor static func spotify() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let s = SpotifyControl()
        func wait(_ t: Double) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }
        func show(_ what: String) { print("\(what): playing \(s.playing) shuffle \(s.shuffling) repeat \(s.repeating) denied \(s.denied)") }
        print("installed \(SpotifyControl.installed) running \(SpotifyControl.running)")
        s.refresh(); wait(1); show("before the permission")
        let asked = Date(); s.run(.shuffle)   // the first command waits here for the answer to macOS's question
        while Date().timeIntervalSince(asked) < 90, !s.denied, SpotifyControl.permission(ask: false) != noErr { wait(0.5) }
        wait(1.5); show("shuffle"); guard SpotifyControl.permission(ask: false) == noErr else { return print("stopped") }
        s.run(.shuffle); wait(1.5); show("shuffle back")
        s.run(.repeating); wait(1.5); show("repeat"); s.run(.repeating); wait(1.5); show("repeat back")
        s.run(.playPause); wait(2.5); show("play/pause"); s.run(.playPause); wait(1.5); show("play/pause back")
        print("done")
    }
    /// `--test-logic`: checks the parts that need no device and no sound.
    static func logic() {
        var bad = 0
        func check(_ what: String, _ ok: Bool) { if !ok { bad += 1; print("FAILED:", what) } }
        for top in [0.3, 1.0] { for i in 0...100 {
            let x = Double(i) / 100, v = Crossfade.volumes(at: x, level: top)
            check("crossfade \(x) at \(top)", abs(Crossfade.position(v.0, v.1) - x) < 1e-9 && abs(max(v.0, v.1) - top) < 1e-9)
        } }
        check("crossfade ends", Crossfade.volumes(at: 0, level: 1) == (1, 0) && Crossfade.volumes(at: 1, level: 1) == (0, 1) && Crossfade.volumes(at: 0.5, level: 1) == (1, 1))
        check("crossfade from silence", Crossfade.position(0, 0) == 0.5)
        for (link, want) in [("https://open.spotify.com/playlist/37i9dQ?si=abc", "spotify:playlist:37i9dQ"), ("https://open.spotify.com/intl-pt/track/11dF", "spotify:track:11dF"), ("spotify:album:1", "spotify:album:1"), (" spotify:album:1 ", "spotify:album:1"), ("https://example.com/playlist/1", nil), ("", nil)] as [(String, String?)] {
            check("link \(link)", SpotifyControl.uri(link) == want)
        }
        let a = AppRef(bundleID: "a", name: "A")
        for t in [DialTarget.crossfade(nil, nil), .crossfade(a, nil), .crossfade(nil, a), .crossfade(a, a), .system, .apps([a])] {
            check("saving \(t)", (try? JSONDecoder().decode(DialTarget.self, from: JSONEncoder().encode(t))) == t)
        }
        for b in [ButtonAction.spotify(.playPause), .spotify(.play("x")), .obs(.scene("s")), .goToPage(nil)] {
            check("saving \(b)", (try? JSONDecoder().decode(ButtonAction.self, from: JSONEncoder().encode(b))) == b)
        }
        print(bad == 0 ? "all checks passed" : "\(bad) failed"); if bad > 0 { exit(1) }
    }
    /// `--measure <seconds>`: measures the sound each process makes, without changing anything. `--series` also prints every reading.
    static func meter() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let resp = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid").map { unsafeBitCast($0, to: (@convention(c) (pid_t) -> pid_t).self) }
        let out: AudioObjectID = CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, 0) ?? 0
        guard AudioPermission.granted, let uid = CA.uid(out) else { return print("no permission or no output") }
        print("output:", CA.get(out, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0, "Hz")
        var list: [(String, Route)] = []
        for o in CA.processes() {
            guard CA.get(o, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1, let pid: pid_t = CA.get(o, kAudioProcessPropertyPID, 0), pid != getpid() else { continue }
            var path = [CChar](repeating: 0, count: 4096); proc_pidpath(pid, &path, 4096)
            let owner = resp?(pid) ?? 0, name = "\(pid) \(URL(fileURLWithPath: String(cString: path)).lastPathComponent) (owner: \(NSRunningApplication(processIdentifier: owner)?.localizedName ?? "\(owner)"))"
            if let r = Route(objects: [o], mix: false, outputUID: uid, gain: 1) { r.start(); list.append((name, r)) } else { print("not measured:", name) }
        }
        var top = [Float](repeating: 0, count: list.count), sum = top, n: Float = 0, series = [[Float]](repeating: [], count: list.count)
        for _ in 0..<(Int(argument("--measure") ?? "5") ?? 5) * 10 { usleep(100_000); n += 1; for i in list.indices { let p = list[i].1.takePeaks(), v = max(p.0, p.1); top[i] = max(top[i], v); sum[i] += v; series[i].append(v) } }
        if CommandLine.arguments.contains("--series") { for i in list.indices { print(list[i].0); print("   " + series[i].map { String(format: "%.3f", $0) }.joined(separator: " ")) } }
        for i in list.indices { print(String(format: "peak %.4f  average %.4f  ", top[i], sum[i] / n) + list[i].0) }
    }
    /// `--test-call-mode <seconds>`: opens the Bluetooth headset's microphone, to see what happens when it enters and leaves call mode.
    static func call(_ seconds: Int) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let bt = CA.hardware().first { CA.get($0, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeBluetooth && (CA.uid($0) ?? "").hasSuffix(":input") }
        guard let bt else { return print("no Bluetooth microphone") }
        var m: MicMeter? = MicMeter(device: bt); print("open: \(m != nil)"); sleep(UInt32(seconds)); m = nil; sleep(1); print("closed")
    }
    /// `--test-mute <part of the name>`: mutes and unmutes a microphone that is not the main one and checks that the main one does not change.
    @MainActor static func mute(_ name: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let e = AudioEngine(volumes: [:], micStandards: Config.load().micStandards ?? [:]), all = CA.hardware()
        print("main: \(e.micName) | bluetooth \(e.micBluetooth) | used by \(e.micUsers.sorted()) | Discord uses: \(e.mic(usedBy: DiscordMute.bundleID).flatMap { CA.string($0, kAudioObjectPropertyName) } ?? "none")")
        guard let d = all.first(where: { (CA.string($0, kAudioObjectPropertyName) ?? "").contains(name) && $0 != e.mainMic }) else { return print("no other microphone with that name") }
        for m in [true, false] { e.mute(m, d); usleep(200_000); print("asked for mute \(m): \(name) \(e.isMuted(d)) | main \(e.isMuted(e.mainMic))") }
        e.shutdown()
    }
    /// `--test-route <app>`: controls only this app, causes failures and shows whether the watchdog restarts the sound.
    @MainActor static func route(_ id: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let e = AudioEngine(volumes: [id: AppVolume(volume: 0.5)], micStandards: Config.load().micStandards ?? [:])
        e.configure(apps: [id], systemMeter: false, micMeter: false, solo: nil)
        func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        wait(1.5)
        let uid = CA.uid(CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, 0) ?? 0) ?? ""
        guard let me = CA.processes().first(where: { CA.get($0, kAudioProcessPropertyPID, pid_t(0)) == getpid() }), let m = Route(objects: [me], mix: false, outputUID: uid, gain: 1) else { return print("could not create the meter") }
        m.start(); wait(0.5)
        func show(_ what: String, _ seconds: Int) {
            var line: [String] = []
            for _ in 0..<seconds { e.watch(); for _ in 0..<2 { _ = m.takePeaks(); wait(0.5); line.append(String(format: "%.4f", m.takePeaks().0)) } }
            print(what + ": " + line.joined(separator: " "))
        }
        show("normal 50%", 3)
        for how in ["stall", "stop", "lose"] { e.breakForTest(id, how); show(how, how == "stall" ? 7 : 4) }
        e.set(id, AppVolume(volume: 1)); show("100%", 2)
        e.set(id, AppVolume(volume: 0)); show("0%", 2)
        e.set(id, AppVolume(volume: 0.5)); show("50% without failures", 15)
        e.shutdown(); print("done")
    }
    static func run() {
        setvbuf(stdout, nil, _IOLBF, 0)
        print("permission:", AudioPermission.granted)
        guard AudioPermission.granted else { return }
        let rate = 44100, n = rate * 8, wav = FileManager.default.temporaryDirectory.appendingPathComponent("tone.wav")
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
        guard let tone, let uid = CA.uid(out), let r = Route(objects: [tone], mix: true, outputUID: uid, gain: 1) else { return print("could not create the route") }
        r.start(); usleep(600_000)
        guard let me = object(getpid()), let m = Route(objects: [me], mix: false, outputUID: uid, gain: 1) else { return print("could not create the meter") }
        m.start()
        for g in [Float(1), 0.25, 0, 1] {
            r.gain = g; usleep(500_000); _ = r.takePeaks(); _ = m.takePeaks(); usleep(500_000)
            print(String(format: "gain %.2f  calculated %.4f  measured output %.4f", g, r.takePeaks().0, m.takePeaks().0))
        }
    }
}
