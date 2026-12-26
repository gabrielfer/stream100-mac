import CoreAudio
import AppKit
import Combine
import Stream100Kit
import SwiftUI

/// Sound levels, kept apart from the Controller so the whole window is not redrawn 20×/s.
@MainActor final class Meters: ObservableObject { @Published fileprivate(set) var levels = [Double](repeating: 0, count: 4); @Published fileprivate(set) var speaking = false }

/// Connects everything: device, settings, audio, OBS and screen.
@MainActor
final class Controller: ObservableObject {
    static let shared = Controller()
    @Published var config: Config { didSet { if config != oldValue { configChanged(from: oldValue) } } }
    @Published var pageIndex = 0 { didSet { if pageIndex != oldValue { soloDial = nil; peaks = .init(repeating: (0, 0), count: 4); holds = peaks; silent = false; syncAudio(); paintPage() } } }
    @Published private(set) var connected = false
    let meters = Meters()
    @Published private(set) var foreground: AppRef?
    @Published private(set) var soloDial: Int?
    let audio: AudioEngine, obs = OBSClient(), discord = DiscordMute(), spotify = SpotifyControl()
    /// Microphone muted in place of Discord's button. Saved at once: the mute outlives the app, so forgetting it would leave the user muted.
    private var discordMic: AudioObjectID? { didSet { if discordMic != oldValue { saveNow() } } }
    private var nextDiscordCheck = Date.distantPast

    private let device = Device()
    private var meter: Timer?, saveTask: DispatchWorkItem?, bag: Set<AnyCancellable> = []
    private var lastInput = Date(), screen = Screen.on, locked = false, forcedOff = false
    private var percentUntil = [Date?](repeating: nil, count: 4), turning = [Double](repeating: 0, count: 4)
    private var simWork: [Double] = [], simQueue = 0, simHop = 0.0
    private var savedVolumes: [String: AppVolume] = [:], savedMics: [String: Double] = [:], savedWired: [String] = [], lastSystem = -1.0
    private var shownVolume = [String](repeating: "", count: 4), shownLabel = [String](repeating: "", count: 8), shownIcon = [String](repeating: "", count: 8), shownLED = [Int](repeating: -1, count: 4)
    private var peaks = [(Double, Double)](repeating: (0, 0), count: 4), holds = [(Double, Double)](repeating: (0, 0), count: 4), silent = true
    private var pushRestore: Bool?
    private enum Screen { case on, dim, off }

    var profileIndex: Int { config.profiles.firstIndex { $0.id == config.active } ?? 0 }
    var profile: Profile { config.profiles[profileIndex] }
    var page: Page { profile.pages[min(pageIndex, profile.pages.count - 1)] }

    private init() {
        let c = Config.load()
        config = c
        audio = AudioEngine(volumes: c.appVolumes, micStandards: c.micStandards ?? [:], wiredMics: c.wiredMics ?? [], avoidBluetoothMic: c.settings.avoidBluetoothMic)
        savedVolumes = c.appVolumes; savedMics = c.micStandards ?? [:]; savedWired = c.wiredMics ?? []
        audio.onChange = { [weak self] in
            guard let self else { return }
            if self.audio.volumes != self.savedVolumes || self.audio.micStandards != self.savedMics || self.audio.wiredMics != self.savedWired { self.scheduleSave() }
            if argument("--simulate") != nil, self.audio.systemVolume != self.lastSystem { self.lastSystem = self.audio.systemVolume; print("  Mac volume: \(Int((self.lastSystem * 100).rounded()))%") }
            self.refreshPanel()
        }
        if audio.micStandards != savedMics || audio.wiredMics != savedWired { scheduleSave() }
        if let mic = c.heldMic.flatMap(CA.device(uid:)), audio.isMuted(mic) { discordMic = mic }
        obs.onChange = { [weak self] in self?.refreshPanel() }
        spotify.onChange = { [weak self] in self?.objectWillChange.send(); self?.refreshPanel() }
        spotify.refresh()
        discord.onChange = { [weak self] in self?.objectWillChange.send(); self?.settleDiscord(); self?.refreshPanel() }
        for o in [audio.objectWillChange.eraseToAnyPublisher(), obs.objectWillChange.eraseToAnyPublisher()] {
            // The window does not need to redraw at every knob count.
            o.throttle(for: .milliseconds(66), scheduler: DispatchQueue.main, latest: true).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        }
        noteForeground(NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.noteForeground(app) }
        }
        let dc = DistributedNotificationCenter.default()
        for (n, v) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            dc.addObserver(forName: .init(n), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.locked = v; if !v { self?.lastInput = Date() }; self?.updateScreen() } }
        }
        device.onConnection = { [weak self] on in DispatchQueue.main.async { self?.connected = on; if on { self?.paintAll() } } }
        device.onRepaint = { [weak self] in DispatchQueue.main.async { self?.paintAll() } }
        let logging = argument("--simulate") != nil
        device.onEvent = { [weak self] e in
            let at = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            DispatchQueue.main.async { MainActor.assumeIsolated { if logging { print("  << physical device: \(e)") }; self?.handle(e, at: at) } }
        }
        device.onSlot = { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.paintSlot() } } }
        device.start()
        meter = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        applySettings(); syncAudio()
        if let script = argument("--simulate") { simulate(script) }
    }

    /// `--simulate "turn 1 5;press 2;button 4;wait 500;state x"`: injects events as if they came from the device.
    private func simulate(_ script: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            for cmd in script.split(separator: ";") {
                let w = cmd.split(separator: " ").map(String.init), n = (w.count > 1 ? Int(w[1]) ?? 1 : 1) - 1
                switch w.first {
                case "turn": handle(.turn(knob: n, steps: Int(w[2]) ?? 0))
                case "press": handle(.knob(n, down: true)); handle(.knob(n, down: false))
                case "button": handle(.button(n, down: true)); handle(.button(n, down: false))
                case "hold": handle(.button(n, down: true))
                case "release": handle(.button(n, down: false))
                case "wait": try? await Task.sleep(for: .milliseconds(n + 1))
                case "spin":   // counts at the device's pace, from another thread, as in real life
                    let counts = w.dropFirst(2).compactMap(Int.init)
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                        Thread.detachNewThread {
                            for k in counts {
                                let at = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                                DispatchQueue.main.async { MainActor.assumeIsolated {
                                    let t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); self.simHop = max(self.simHop, Double(t - at) / 1e6)
                                    self.handle(.turn(knob: n, steps: k), at: at)
                                    self.simWork.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t) / 1e6); self.simQueue = max(self.simQueue, self.device.pending)
                                } }
                                usleep(16_000)
                            }
                            done.resume()
                        }
                    }
                case "preview":   // draws the screen from the bytes sent to the device (positions taken from a photo)
                    let img = Panel.draw(480, 272, profile.useBackgroundColor ? profile.backgroundColor.ns : .black) { c in
                        func put(_ e: [UInt8], _ w: Int, _ x: Int, _ y: Int) {
                            for (k, v) in Panel.decode(e, width: w).enumerated() where v >> 16 > 0 {
                                let a = Double(v >> 16) / 15
                                c.setFillColor(red: min(1, Double(v >> 11 & 31) / 31 / a), green: min(1, Double(v >> 5 & 63) / 63 / a), blue: min(1, Double(v & 31) / 31 / a), alpha: a)
                                c.fill(CGRect(x: x + k % w, y: 271 - y - k / w, width: 1, height: 1))
                            }
                        }
                        for i in 0..<4 {
                            let s = state(i), m = s.muted
                            put(Panel.icon(row: 0, slot: i, dialIcon(i, muted: m, talking: false)), 32, 44 + 120 * i, 13)
                            put(Panel.label(row: 0, slot: i, m ? "Muted" : dialLabel(i), color: m ? .systemRed : .white), 110, 5 + 120 * i, 50)
                            put(Panel.icon(row: 1, slot: i, buttonIcon(i, active: isActive(page.buttons[i].action))), 32, 44 + 120 * i, 219)
                            c.setFillColor(RGB(0.13, 0.13, 0.13).ns.cgColor); c.fill(CGRect(x: 51 + 120 * i, y: 72, width: 18, height: 122))
                            c.setFillColor(page.dials[i].color.ns.cgColor); c.fill(CGRect(x: 51 + 120 * i, y: 72, width: 18, height: 50))
                            c.setFillColor(NSColor.white.cgColor); c.fill(CGRect(x: 72 + 120 * i, y: 72, width: 3, height: Int(122 * s.volume)))
                        }
                    }
                    if let img, let d = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) { try? d.write(to: Config.folder.appendingPathComponent("preview.png")) }
                case "latency":
                    let l = device.takeLatency()
                    print(String(format: "[%@] to the cable: average %.0f ms, worst %.0f ms over %d frames | longest queue %d | handling 1 count: average %.1f ms, worst %.1f ms | thread wait: worst %.0f ms",
                                 w.dropFirst().joined(separator: " "), l.average, l.worst, Int(l.count), simQueue, simWork.reduce(0, +) / Double(max(simWork.count, 1)), simWork.max() ?? 0, simHop))
                    simWork = []; simQueue = 0; simHop = 0
                case "mic":   // microphone peak every 100 ms, for n×100 ms
                    print("  " + audio.micInfo); print("microphone: \(audio.micName) | used by \(audio.micUsers.sorted()) | permission \(audio.micAccess.rawValue) | volume \(Int((audio.micVolume * 100).rounded()))% muted \(audio.micMuted) | discord muted \(discord.muted.map { "\($0)" } ?? "?")")
                    var line: [String] = []
                    for _ in 0..<max(n + 1, 1) { micTop = 0; micShown = 0; try? await Task.sleep(for: .milliseconds(100)); line.append(String(format: "%.3f>%.0f%%%@", micTop, micShown * 100, meters.speaking ? "*" : "")) }
                    print(String(format: "  noise %.4f  ", noise) + line.joined(separator: " "))
                case "routes": audio.routeInfo.forEach { print("    " + $0) }
                case "hide": discord.pretendHidden = w.count > 1 && w[1] == "yes"
                case "discord": print("  discord muted \(discord.muted.map { "\($0)" } ?? "?") visible \(discord.visible) | Mac mic muted \(audio.micMuted) | fallback \(discordMic != nil) | icon \(isActive(.muteDiscord))")
                case "state":
                    let k = (0..<4).map { i in let s = state(i); return "\(dialLabel(i))=\(Int((s.volume * 100).rounded()))%\(s.muted ? " muted" : "") level \(Int(max(peaks[i].0, peaks[i].1) * 100))" }.joined(separator: " | ")
                    let st = device.stats
                    print("  text on screen: \(shownLabel)"); print("[\(w.dropFirst().joined(separator: " "))] page \(pageIndex + 1) | \(k) | active buttons \((0..<4).filter { isActive(page.buttons[$0].action) }.map { $0 + 1 }) | screen \(screen) usb \(connected) \(st)")
                default: print("?", cmd)
                }
            }
            print("done")
        }
    }
    func shutdown() { saveNow(); audio.shutdown(); device.stop() }

    // MARK: settings
    private func configChanged(from old: Config) {
        if profile.pages.count <= pageIndex { pageIndex = profile.pages.count - 1 }
        scheduleSave()
        if config.settings != old.settings { applySettings(old.settings) }
        syncAudio()
        let was = old.profiles.first { $0.id == old.active }
        let backChanged = was?.id != profile.id || was?.useBackgroundColor != profile.useBackgroundColor || was?.backgroundColor != profile.backgroundColor || was?.backgroundImage != profile.backgroundImage
        if backChanged || config.settings.meterStyle != old.settings.meterStyle { paintAll() } else if config.profiles != old.profiles { paintPage(full: false) }
    }
    private func scheduleSave() {
        saveTask?.cancel()
        let t = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveTask = t; DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: t)
    }
    private func saveNow() { saveTask?.cancel(); savedVolumes = audio.volumes; savedMics = audio.micStandards; savedWired = audio.wiredMics; var c = config; c.wiredMics = savedWired; c.heldMic = discordMic.flatMap(CA.uid); c.appVolumes = savedVolumes; c.micStandards = audio.micStandards; c.save() }
    private func applySettings(_ old: Settings? = nil) {
        let s = config.settings
        audio.avoidBluetoothMic = s.avoidBluetoothMic; audio.watchDiscordMic = s.warnDiscordMic
        obs.configure(enabled: s.obsEnabled, host: s.obsHost, port: s.obsPort)
        if let old, old.brightness != s.brightness { lastInput = Date(); forcedOff = false; updateScreen() }   // light up so the change can be seen
        if old?.brightness != s.brightness || old?.dimLevel != s.dimLevel { sendBrightness() }
    }
    func reconnectOBS() { obs.configure(enabled: config.settings.obsEnabled, host: config.settings.obsHost, port: config.settings.obsPort, force: true) }

    func editPage(_ f: (inout Page) -> Void) { let p = profileIndex, i = min(pageIndex, profile.pages.count - 1); f(&config.profiles[p].pages[i]) }
    func editProfile(_ f: (inout Profile) -> Void) { f(&config.profiles[profileIndex]) }
    func addPage() { editProfile { $0.pages.append(Page(name: "Page \($0.pages.count + 1)")) }; pageIndex = profile.pages.count - 1 }
    func deletePage() { guard profile.pages.count > 1 else { return }; let i = pageIndex; editProfile { $0.pages.remove(at: i) }; pageIndex = min(i, profile.pages.count - 1); paintPage() }
    func select(profile id: UUID) { guard config.profiles.contains(where: { $0.id == id }) else { return }; pageIndex = 0; config.active = id }
    func addProfile(copying: Bool) {
        var p = copying ? profile : Profile(); p.id = UUID(); p.name = copying ? profile.name + " copy" : "Profile \(config.profiles.count + 1)"
        config.profiles.append(p); select(profile: p.id)
    }
    func deleteProfile() { guard config.profiles.count > 1 else { return }; let id = config.active; pageIndex = 0; let next = config.profiles.first { $0.id != id }!.id; config.active = next; config.profiles.removeAll { $0.id == id } }

    // MARK: targets
    private func noteForeground(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != getpid(), app.activationPolicy == .regular, let id = app.bundleIdentifier else { return }
        foreground = AppRef(bundleID: id, name: app.localizedName ?? id)
        syncAudio(); refreshPanel()
    }
    func appIDs(_ t: DialTarget) -> [String] {
        switch t {
        case .apps(let a): return a.map(\.bundleID)
        case .foreground: return foreground.map { [$0.bundleID] } ?? []
        case .crossfade(let a, let b): return [a, b].compactMap { $0?.bundleID }
        case .others:
            let named = Set(profile.pages.flatMap(\.dials).flatMap { d -> [String] in switch d.target { case .apps, .crossfade: appIDs(d.target); default: [] } })
            return audio.apps.filter { $0.regular && !named.contains($0.id) }.map(\.id)
        default: return []
        }
    }
    func state(_ i: Int) -> (volume: Double, muted: Bool, available: Bool) {
        let t = page.dials[i].target
        switch t {
        case .none: return (0, false, false)
        case .system: return (audio.systemVolume, audio.systemMuted, audio.systemAdjustable)
        case .microphone: return (audio.micVolume, audio.micMuted, true)
        case .obs(let n): let v = obs.volumes[n]; return (v?.volume ?? 0, v?.muted ?? false, v != nil)
        case .crossfade(let a, let b):
            guard let a, let b else { return (0.5, false, false) }
            let v = audio.volume(a.bundleID), w = audio.volume(b.bundleID)
            return (Crossfade.position(v.volume, w.volume), v.muted && w.muted, audio.permission)
        case .apps, .foreground, .others:
            let v = appIDs(t).map(audio.volume)
            return (v.first?.volume ?? 1, !v.isEmpty && v.allSatisfy(\.muted), audio.permission && !v.isEmpty)
        }
    }
    func setVolume(_ i: Int, _ v: Double) {
        let t = page.dials[i].target
        switch t {
        case .none: break
        case .system: audio.setSystem(volume: v)
        case .microphone: audio.setMic(volume: v)
        case .obs(let n): obs.set(n, volume: v)
        case .crossfade(let a, let b):
            guard let a = a?.bundleID, let b = b?.bundleID else { return }
            let (x, y) = Crossfade.volumes(at: v, level: max(audio.volume(a).volume, audio.volume(b).volume))
            for (id, new) in [(a, x), (b, y)] { audio.set(id, AppVolume(volume: new, muted: audio.volume(id).muted && new <= audio.volume(id).volume)) }
        case .apps, .foreground, .others: for id in appIDs(t) { audio.set(id, AppVolume(volume: v, muted: audio.volume(id).muted && v <= audio.volume(id).volume)) }
        }
    }
    func toggleMute(_ i: Int) {
        let t = page.dials[i].target, m = !state(i).muted
        switch t {
        case .none: break
        case .system: audio.setSystem(muted: m)
        case .microphone: audio.setMic(muted: m)
        case .obs(let n): obs.toggleMute(n)
        case .crossfade: setVolume(i, 0.5)   // pressing it goes back to the middle
        case .apps, .foreground, .others: for id in appIDs(t) { audio.set(id, AppVolume(volume: audio.volume(id).volume, muted: m)) }
        }
    }
    private func syncAudio() {
        let targets = page.dials.map(\.target)
        let solo = soloDial.map { Set(appIDs(page.dials[$0].target)) }
        audio.configure(apps: Set(targets.flatMap(appIDs)), systemMeter: config.settings.showMeters && targets.contains(.system),
                        micMeter: config.settings.showMeters && targets.contains(.microphone), solo: solo)
    }

    // MARK: physical controls
    private func handle(_ e: ControlEvent, at: UInt64 = 0) {
        if eventAt == 0 { eventAt = at }
        // Releasing a button does not count as use; otherwise "Turn off the screen" would light up again right away.
        let press = switch e { case .turn: true; case .knob(_, let down), .button(_, let down): down }
        if press { lastInput = Date(); if screen != .on || forcedOff { forcedOff = false; updateScreen() } }
        switch e {
        case .turn(let k, let n):
            let s = state(k); guard s.available else { return }
            // While turning, add to the requested value: the output may round the volume in steps.
            let base = (percentUntil[k] ?? .distantPast) > lastInput ? turning[k] : s.volume
            let v = max(0, min(1, base + Double(n) * config.settings.step / Settings.countsPerStep / 100)); turning[k] = v
            percentUntil[k] = Date().addingTimeInterval(1.2)
            setVolume(k, v)
        case .knob(let k, let down): if down { toggleMute(k) }
        case .button(let b, let down): run(page.buttons[b].action, down: down)
        }
    }
    private func setDiscord(muted want: Bool) {
        discord.set(want) { [weak self] r in
            guard let self else { return }
            if r == .confirmed || !want { return self.releaseMic() }
            // Could not check it in Discord: make sure of the silence by also muting the microphone it uses.
            let mic = self.audio.mic(usedBy: DiscordMute.bundleID) ?? self.audio.mainMic
            if !self.audio.isMuted(mic) { self.discordMic = mic; self.audio.mute(true, mic) }
            if !DiscordMute.allowed { SystemActions.askToType() }
        }
    }
    private func releaseMic() { if let mic = discordMic { discordMic = nil; audio.mute(false, mic) } }
    /// If Discord switches microphones in the meantime, the mute goes with it.
    private func followDiscordMic() {
        guard let old = discordMic, audio.isMuted(old), let new = audio.mic(usedBy: DiscordMute.bundleID), new != old else { return }
        if audio.isMuted(new) { discordMic = nil } else { discordMic = new; audio.mute(true, new) }
        audio.mute(false, old)
    }
    /// When Discord's button shows up again, hand the mute over to it and release the microphone.
    private func settleDiscord() {
        guard let mic = discordMic else { return }
        if !audio.isMuted(mic) { discordMic = nil } else if discord.visible { discord.muted == true ? releaseMic() : setDiscord(muted: true) }
    }
    func run(_ a: ButtonAction, down: Bool = true) {
        switch a {
        case .pushToMute, .pushToTalk:
            if down { pushRestore = audio.micMuted; audio.setMic(muted: a == .pushToMute) } else if let r = pushRestore { pushRestore = nil; audio.setMic(muted: r) }
            return
        default: guard down else { return }
        }
        switch a {
        case .none, .pushToMute, .pushToTalk: break
        case .muteDial(let i): toggleMute(i)
        case .muteMicrophone: audio.setMic(muted: !audio.micMuted)
        case .muteDiscord:
            setDiscord(muted: !isActive(.muteDiscord))
        case .muteSystem: audio.setSystem(muted: !audio.systemMuted)
        case .muteAll: let m = !(audio.systemMuted && audio.micMuted); audio.setSystem(muted: m); audio.setMic(muted: m)
        case .solo(let i): soloDial = soloDial == i || appIDs(page.dials[i].target).isEmpty ? nil : i; syncAudio(); refreshPanel()
        case .playPause: SystemActions.media(.playPause)
        case .nextTrack: SystemActions.media(.next)
        case .previousTrack: SystemActions.media(.previous)
        case .nextPage: pageIndex = (pageIndex + 1) % profile.pages.count
        case .previousPage: pageIndex = (pageIndex + profile.pages.count - 1) % profile.pages.count
        case .goToPage(let id): if let i = profile.pages.firstIndex(where: { $0.id == id }) { pageIndex = i }
        case .switchProfile(let id): if let id { select(profile: id) }
        case .hotkey(let h): SystemActions.press(h)
        case .launch(let p): if !p.isEmpty { SystemActions.open(path: p) }
        case .url(let u): if !u.isEmpty { SystemActions.open(link: u) }
        case .screenOff: forcedOff = true; updateScreen()
        case .obs(let o): obs.run(o)
        case .spotify(let s): spotify.run(s)
        }
    }
    func isActive(_ a: ButtonAction) -> Bool {
        switch a {
        case .muteDial(let i): state(i).muted
        case .muteMicrophone: audio.micMuted
        case .muteDiscord: discord.state ?? false || discordMic.map(audio.isMuted) ?? false
        case .muteSystem: audio.systemMuted
        case .muteAll: audio.systemMuted && audio.micMuted
        case .solo(let i): soloDial == i
        case .spotify(.shuffle): spotify.shuffling
        case .spotify(.repeating): spotify.repeating
        case .obs(.toggleStream): obs.streaming
        case .obs(.toggleRecord): obs.recording
        case .obs(.scene(let s)): obs.scene == s && obs.connected
        case .obs(.toggleMute(let s)): obs.volumes[s]?.muted ?? false
        default: false
        }
    }

    // MARK: screen
    private func updateScreen() {
        let idle = Date().timeIntervalSince(lastInput), s = config.settings
        let want: Screen = forcedOff || (locked && s.offWhenLocked) ? .off : s.dimAfterMinutes > 0 && idle > Double(s.dimAfterMinutes) * 60 ? .dim : .on
        if want != screen { screen = want; sendBrightness() }
    }
    private func sendBrightness() {
        brightnessDirty = true; device.requestSlot()
    }
    private func paintAll() {
        guard connected else { return }
        device.clearQueue()
        device.send(Panel.wake(brightness: 0, meterStyle: config.settings.meterStyle))
        if let p = profile.backgroundImage, let img = NSImage(contentsOfFile: p) {
            device.send(Panel.background(Panel.draw(Panel.width, Panel.height, .black) { _ in
                let k = max(480 / img.size.width, 272 / img.size.height), w = img.size.width * k, h = img.size.height * k
                img.draw(in: NSRect(x: (480 - w) / 2, y: (272 - h) / 2, width: w, height: h))
            }))
        } else if profile.useBackgroundColor {
            device.send(Panel.background(Panel.draw(Panel.width, Panel.height, profile.backgroundColor.ns) { _ in }, lines: profile.backgroundColor.argb))
        }
        paintPage(); sendBrightness()
    }
    private func paintPage(full: Bool = true) {
        if full { shownVolume = .init(repeating: "", count: 4); shownLabel = .init(repeating: "", count: 8); shownIcon = .init(repeating: "", count: 8); shownLED = .init(repeating: -1, count: 4) }
        guard connected else { return }
        device.send((0..<4).flatMap { i -> [UInt8] in
            let c = page.dials[i].color, v = Panel.rgb565(Int(c.r * 255), Int(c.g * 255), Int(c.b * 255))
            return Panel.meterColor(i, stops: [v, v], clip: v, cap: v)   // the whole bar in the chosen color, up to the top
        })
        refreshPanel()
    }
    // The screen takes 50 frames per second. Instead of queueing every change, note that something changed and,
    // when each frame is due, build a single one with the latest state.
    private var dirty = false, levelsDirty = false, brightnessDirty = false, eventAt: UInt64 = 0
    private static let frameLimit = 5500
    private func refreshPanel() { dirty = true; if connected { device.requestSlot() } }

    private func paintSlot() {
        guard connected else { return }
        guard device.pending == 0 else { return device.requestSlot() }
        let since = eventAt; eventAt = 0
        var quick: [UInt8] = []
        if dirty { dirty = false; quick += changes() }
        if levelsDirty { levelsDirty = false; quick += (0..<4).flatMap { Panel.level($0, peaks[$0].0, peaks[$0].1, holds[$0].0, holds[$0].1) } }
        if brightnessDirty, !dirty {
            let s = config.settings; brightnessDirty = false
            let level = screen == .off ? 0 : screen == .dim ? min(s.dimLevel, s.brightness) : s.brightness
            quick += Panel.brightness(level)
            if argument("--simulate") != nil { print("  brightness sent: \(level)") }
        }
        if !quick.isEmpty { device.send(quick, since: since) }
        if dirty || brightnessDirty { device.requestSlot() }
    }
    /// Only what changed since the last frame; what does not fit waits for the next one.
    private func changes() -> [UInt8] {
        var quick: [UInt8] = []
        for i in 0..<4 {
            let d = page.dials[i], s = state(i), empty = d.target == .none
            let vk = "\(Int(s.volume * 1000))\(s.muted)\(empty)"
            if vk != shownVolume[i] { shownVolume[i] = vk; quick += Panel.volume(i, empty ? 0 : s.volume, muted: s.muted) }
            let b = page.buttons[i], led = b.action == .none ? 0 : isActive(b.action) ? 2 : 1
            if led != shownLED[i] { shownLED[i] = led; quick += Panel.led(i, led) }
        }
        for i in 0..<4 {
            let d = page.dials[i], s = state(i)
            let percent = percentUntil[i].map { $0 > Date() } ?? false
            label(&quick, 0, i, d.target == .none ? "" : percent ? volumeText(i) : s.muted ? "Muted" : stray(i) ? "Discord mic?" : dialLabel(i), percent ? .white : s.muted ? .systemRed : stray(i) ? .systemOrange : .white)
            let talking = d.target == .microphone && meters.speaking
            icon(&quick, 0, i, "\(dialIconKey(i))|\(s.muted)|\(s.available)|\(talking)|\(stray(i))") { dialIcon(i, muted: s.muted, talking: talking) }
            let b = page.buttons[i], on = isActive(b.action)
            label(&quick, 1, i, b.action == .none || !config.settings.showButtonLabels ? "" : buttonLabel(i), on ? .systemRed : .white)
            icon(&quick, 1, i, "\(b.action)|\(b.iconPath ?? "")|\(on)") { buttonIcon(i, active: on) }
        }
        return quick
    }
    private func label(_ out: inout [UInt8], _ row: Int, _ i: Int, _ text: String, _ color: NSColor) {
        let k = "\(text)|\(color)", n = row * 4 + i
        guard shownLabel[n] != k else { return }
        guard out.count < Self.frameLimit else { dirty = true; return }
        shownLabel[n] = k; out += Panel.label(row: row, slot: i, text, color: color)
    }
    private func icon(_ out: inout [UInt8], _ row: Int, _ i: Int, _ key: String, _ make: () -> CGImage?) {
        let n = row * 4 + i
        guard shownIcon[n] != key else { return }
        guard out.count < Self.frameLimit else { dirty = true; return }
        shownIcon[n] = key; out += Panel.icon(row: row, slot: i, make())
    }
    /// The microphone knob warns when Discord is listening to some other microphone.
    func stray(_ i: Int) -> Bool { page.dials[i].target == .microphone && audio.strayMic != nil }
    func volumeText(_ i: Int) -> String {
        let percent = { (v: Double) in Int((v * 100).rounded()) }
        if case .crossfade(let a?, let b?) = page.dials[i].target { return "\(percent(audio.volume(a.bundleID).volume)) | \(percent(audio.volume(b.bundleID).volume))" }
        return "\(percent(state(i).volume))%"
    }
    func dialLabel(_ i: Int) -> String {
        let d = page.dials[i]
        if !d.label.isEmpty { return d.label }
        if d.target == .foreground, let f = foreground { return f.name }
        return d.target.title
    }
    func buttonLabel(_ i: Int) -> String {
        let b = page.buttons[i]
        if !b.label.isEmpty { return b.label }
        switch b.action {
        case .goToPage(let id): return profile.pages.first { $0.id == id }?.name ?? b.action.title
        case .switchProfile(let id): return config.profiles.first { $0.id == id }?.name ?? b.action.title
        default: return b.action.title
        }
    }
    private func dialIconKey(_ i: Int) -> String { let d = page.dials[i]; return "\(d.iconPath ?? "")|\(d.target)|\(d.target == .foreground ? foreground?.bundleID ?? "" : "")" }
    func dialImage(_ i: Int) -> NSImage? {
        let d = page.dials[i]
        if let p = d.iconPath, let img = NSImage(contentsOfFile: p) { return img }
        let id: String? = switch d.target { case .apps(let a) where a.count == 1: a[0].bundleID; case .foreground: foreground?.bundleID; default: nil }
        return id.flatMap(Self.appIcon)
    }
    func buttonImage(_ i: Int) -> NSImage? {
        let b = page.buttons[i]
        if let p = b.iconPath, let img = NSImage(contentsOfFile: p) { return img }
        if case .launch(let p) = b.action, !p.isEmpty { return NSWorkspace.shared.icon(forFile: p) }
        return nil
    }
    static func appIcon(_ id: String) -> NSImage? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.path) } }
    private func dialIcon(_ i: Int, muted: Bool, talking: Bool) -> CGImage? {
        let t = page.dials[i].target; if t == .none { return nil }
        if let img = dialImage(i) { return draw32(img, alpha: muted ? 0.35 : 1) }
        if stray(i), !muted { return symbol("exclamationmark.triangle.fill", .systemOrange) }
        return symbol(muted ? (t == .microphone ? "mic.slash.fill" : "speaker.slash.fill") : t.symbol, muted ? .systemRed : talking ? .systemGreen : .white)
    }
    private func buttonIcon(_ i: Int, active: Bool) -> CGImage? {
        let a = page.buttons[i].action; if a == .none { return nil }
        if let img = buttonImage(i) { return draw32(img, alpha: 1) }
        return symbol(a.symbol, active ? .systemRed : .white)
    }
    private func draw32(_ img: NSImage, alpha: Double) -> CGImage? {
        Panel.draw(32, 32, .clear) { _ in
            let k = min(32 / max(img.size.width, 1), 32 / max(img.size.height, 1)), w = img.size.width * k, h = img.size.height * k
            img.draw(in: NSRect(x: (32 - w) / 2, y: (32 - h) / 2, width: w, height: h), from: .zero, operation: .sourceOver, fraction: alpha)
        }
    }
    private func symbol(_ name: String, _ tint: NSColor) -> CGImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 22, weight: .medium).applying(.init(paletteColors: [tint]))
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return nil }
        return Panel.draw(32, 32, .clear) { _ in
            let k = min(30 / img.size.width, 30 / img.size.height, 1), w = img.size.width * k, h = img.size.height * k
            img.draw(in: NSRect(x: (32 - w) / 2, y: (32 - h) / 2, width: w, height: h))
        }
    }

    // MARK: meters (20×/s)
    private var nextSoundCheck = Date().addingTimeInterval(3)
    private var nextMicCheck = Date.distantPast, speakingUntil = Date.distantPast, noise: Float = 0.012, micTop: Float = 0, micShown = 0.0
    private func tick() {
        updateScreen()
        if Date() > nextSoundCheck { nextSoundCheck = Date().addingTimeInterval(1); audio.watch() }
        if Date() > nextDiscordCheck, page.buttons.contains(where: { $0.action == .muteDiscord }) { nextDiscordCheck = Date().addingTimeInterval(1); followDiscordMic(); if DiscordMute.allowed { discord.refresh() } }
        for i in 0..<4 where percentUntil[i].map({ $0 <= Date() }) ?? false { percentUntil[i] = nil; refreshPanel() }
        guard config.settings.showMeters else { if !silent { silent = true; meters.levels = [0, 0, 0, 0]; peaks = .init(repeating: (0, 0), count: 4); holds = peaks; levelsDirty = true; device.requestSlot() }; return }
        if Date() > nextMicCheck, config.settings.avoidBluetoothMic || page.dials.contains(where: { $0.target == .microphone }) { nextMicCheck = Date().addingTimeInterval(1); audio.checkMic() }
        let p = audio.peaks()
        // A mute in Discord alone does not stop the bar: other programs (dictation, for example) are still listening.
        let heard = audio.micPeak(), silenced = audio.micMuted
        // Background noise: falls quickly during pauses and rises slowly, so speech does not count as noise.
        if heard > 0, !audio.micMuted { noise = max(0.001, heard < noise ? noise * 0.7 + heard * 0.3 : min(noise * 1.01, 0.03)) }
        let floor = max(0.008, noise * 2.5), voice = !silenced && heard >= floor
        let mic = voice ? max(0.1, min(1, log(Double(heard / floor)) / log(Double(0.5 / floor)))) : 0
        micTop = max(micTop, heard); micShown = max(micShown, mic)
        if silenced { speakingUntil = .distantPast } else if voice { speakingUntil = Date().addingTimeInterval(0.5) }
        let talking = speakingUntil > Date()
        if talking != meters.speaking { meters.speaking = talking; refreshPanel() }
        func db(_ x: Float) -> Double { x <= 0.0005 ? 0 : max(0, min(1, 1 + 20 * log10(Double(x)) / 54)) }
        var any = false, shown = [Double](repeating: 0, count: 4)
        for i in 0..<4 {
            let t = page.dials[i].target
            let raw: (Float, Float)
            if case .crossfade(let a?, let b?) = t {   // left bar = first app, right bar = second app
                let l = p.apps[a.bundleID] ?? (0, 0), r = p.apps[b.bundleID] ?? (0, 0); raw = (max(l.0, l.1), max(r.0, r.1))
            } else { raw = t == .system ? p.system : appIDs(t).reduce((0, 0)) { a, id in let v = p.apps[id] ?? (0, 0); return (max(a.0, v.0), max(a.1, v.1)) } }
            let new = t == .microphone ? (mic, mic) : (db(raw.0), db(raw.1))
            peaks[i] = (max(new.0, peaks[i].0 - 0.07), max(new.1, peaks[i].1 - 0.07))
            holds[i] = (max(peaks[i].0, holds[i].0 - 0.015), max(peaks[i].1, holds[i].1 - 0.015))
            shown[i] = max(peaks[i].0, peaks[i].1); if holds[i].0 > 0 || holds[i].1 > 0 { any = true }
        }
        guard any || !silent else { return }
        silent = !any
        if NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) { if zip(shown, meters.levels).contains(where: { abs($0 - $1) > 0.01 }) || !any { meters.levels = shown } }
        if connected, screen != .off { levelsDirty = true; device.requestSlot() }
    }
}
