import AppKit
import CryptoKit
import Security

enum SystemActions {
    enum Media: Int { case playPause = 2, next = 4, previous = 5 }
    static func media(_ m: Media) {
        typealias F = @convention(c) (Int, CFDictionary?) -> Bool
        let h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW)
        if let p = dlsym(h, "MRMediaRemoteSendCommand"), unsafeBitCast(p, to: F.self)(m.rawValue, nil) { return }
        // Fallback: media keys (needs Accessibility).
        let key = m == .playPause ? 16 : m == .next ? 17 : 18
        for down in [true, false] {
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: .init(rawValue: down ? 0xa00 : 0xb00), timestamp: 0, windowNumber: 0,
                               context: nil, subtype: 8, data1: key << 16 | (down ? 0xa : 0xb) << 8, data2: -1)?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
    static var canType: Bool { AXIsProcessTrusted() }
    static func askToType() { _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }
    /// A real keyboard marks function, navigation and arrow keys. Without the mark, shortcuts of other apps ignore them.
    static func implied(_ key: UInt16) -> CGEventFlags {
        switch key {
        case 123...126: [.maskSecondaryFn, .maskNumericPad]   // arrows
        case 122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,   // F1 to F20
             114, 115, 116, 117, 119, 121: .maskSecondaryFn   // help, home, page up, forward delete, end, page down
        default: []
        }
    }
    static func press(_ h: Hotkey) {
        guard canType else { return askToType() }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: h.keyCode, keyDown: down)
            e?.flags = CGEventFlags(rawValue: h.flags).union(implied(h.keyCode)); e?.post(tap: .cghidEventTap)
        }
    }
    /// Quits Discord and opens it again. macOS often reports it with pid -1, so its process is looked up and followed directly.
    @discardableResult @MainActor static func reopenDiscord() -> Task<Bool, Never> {
        Task { @MainActor in
            guard let pid = DiscordMute.findPID(current: 0), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: DiscordMute.bundleID) else { return false }
            kill(pid, SIGTERM)   // the normal way to ask it to quit
            for _ in 0..<60 where kill(pid, 0) == 0 { try? await Task.sleep(for: .milliseconds(250)) }
            guard kill(pid, 0) != 0 else { return false }
            let c = NSWorkspace.OpenConfiguration(); c.activates = false
            for _ in 0..<8 {   // right after quitting, macOS may still refuse to open it
                try? await Task.sleep(for: .seconds(1))
                _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: c)
                try? await Task.sleep(for: .seconds(1))
                if let new = DiscordMute.findPID(current: 0), new != pid { return true }
            }
            return false
        }
    }
    static func open(path: String) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    static func open(link: String) {
        guard let u = URL(string: link.contains("://") ? link : "https://" + link), ["http", "https"].contains(u.scheme?.lowercased() ?? "") else { return }
        NSWorkspace.shared.open(u)
    }
}

/// The OBS password, kept in the macOS Keychain and never in the settings file.
enum Secret {
    private static let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Stream100 OBS", kSecAttrAccount as String: "obs-websocket"]
    static func read() -> String {
        var out: CFTypeRef?
        let q = base.merging([kSecReturnData as String: true]) { $1 }
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? String(data: out as? Data ?? Data(), encoding: .utf8) ?? "" : ""
    }
    static func write(_ s: String) {
        SecItemDelete(base as CFDictionary)
        if !s.isEmpty { SecItemAdd(base.merging([kSecValueData as String: Data(s.utf8)]) { $1 } as CFDictionary, nil) }
    }
}

/// obs-websocket v5 client (built into OBS 28 or newer).
@MainActor
final class OBSClient: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var problem: String?
    @Published private(set) var scenes: [String] = []
    @Published private(set) var inputs: [String] = []
    @Published private(set) var scene = ""
    @Published private(set) var streaming = false
    @Published private(set) var recording = false
    @Published private(set) var volumes: [String: AppVolume] = [:]
    var onChange: (() -> Void)?
    var password: () -> String = Secret.read, retryAfter = 5.0   // replaced in the tests
    private var socket: URLSessionWebSocketTask?
    private var waiting: [String: ([String: Any]) -> Void] = [:]
    private var host = "", port = 0, enabled = false, generation = 0

    func configure(enabled: Bool, host: String, port: Int, force: Bool = false) {
        guard force || enabled != self.enabled || host != self.host || port != self.port else { return }
        self.enabled = enabled; self.host = host; self.port = port
        close(); if enabled { open() }
    }
    private func close() { generation += 1; socket?.cancel(); socket = nil; waiting = [:]; if connected { connected = false; onChange?() } }
    private func open() {
        guard let u = URL(string: "ws://\(host):\(port)") else { problem = "Invalid address"; return }
        generation += 1
        let s = URLSession.shared.webSocketTask(with: u); socket = s; s.resume(); receive(s, generation)
    }
    private func receive(_ s: URLSessionWebSocketTask, _ gen: Int) {
        s.receive { [weak self] result in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch result {
                case .success(let m):
                    if case .string(let t) = m, let j = try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any] { self.handle(j) }
                    self.receive(s, gen)
                case .failure:
                    self.problem = s.closeCode.rawValue == 4009 ? "Incorrect OBS password" : "OBS not found"
                    self.close()
                    let g = self.generation
                    DispatchQueue.main.asyncAfter(deadline: .now() + self.retryAfter) { [weak self] in if let self, self.enabled, g == self.generation { self.open() } }
                }
            }
        }
    }
    private func send(_ op: Int, _ d: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["op": op, "d": d]) else { return }
        socket?.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }
    func request(_ type: String, _ data: [String: Any] = [:], _ done: (([String: Any]) -> Void)? = nil) {
        guard connected else { return }
        let id = UUID().uuidString; if let done { waiting[id] = done }
        send(6, ["requestType": type, "requestId": id, "requestData": data])
    }
    private func handle(_ j: [String: Any]) {
        let d = j["d"] as? [String: Any] ?? [:]
        switch j["op"] as? Int {
        case 0:
            var id: [String: Any] = ["rpcVersion": 1, "eventSubscriptions": 1 | 4 | 8 | 64]
            if let a = d["authentication"] as? [String: String], let c = a["challenge"], let salt = a["salt"] {
                let h = { (s: String) in Data(SHA256.hash(data: Data(s.utf8))).base64EncodedString() }
                id["authentication"] = h(h(password() + salt) + c)
            }
            send(1, id)
        case 2: connected = true; problem = nil; refresh()
        case 5: event(d["eventType"] as? String ?? "", d["eventData"] as? [String: Any] ?? [:])
        case 7: if let id = d["requestId"] as? String, let f = waiting.removeValue(forKey: id) { f(d["responseData"] as? [String: Any] ?? [:]) }
        default: break
        }
    }
    private func refresh() {
        request("GetSceneList") { [weak self] r in
            self?.scenes = (r["scenes"] as? [[String: Any]] ?? []).reversed().compactMap { $0["sceneName"] as? String }
            self?.scene = r["currentProgramSceneName"] as? String ?? ""; self?.onChange?()
        }
        request("GetStreamStatus") { [weak self] r in self?.streaming = r["outputActive"] as? Bool ?? false; self?.onChange?() }
        request("GetRecordStatus") { [weak self] r in self?.recording = r["outputActive"] as? Bool ?? false; self?.onChange?() }
        request("GetInputList") { [weak self] r in
            guard let self else { return }
            let names = (r["inputs"] as? [[String: Any]] ?? []).compactMap { $0["inputName"] as? String }
            var audio: [String] = []; self.volumes = [:]
            for n in names {
                self.request("GetInputVolume", ["inputName": n]) { [weak self] v in
                    guard let self, let m = v["inputVolumeMul"] as? Double else { return }   // only inputs with audio answer
                    audio.append(n); self.inputs = audio.sorted(); self.volumes[n, default: AppVolume()].volume = Self.fader(m); self.onChange?()
                }
                self.request("GetInputMute", ["inputName": n]) { [weak self] v in
                    if let m = v["inputMuted"] as? Bool { self?.volumes[n, default: AppVolume()].muted = m; self?.onChange?() }
                }
            }
        }
    }
    private func event(_ t: String, _ d: [String: Any]) {
        let n = d["inputName"] as? String ?? ""
        switch t {
        case "CurrentProgramSceneChanged": scene = d["sceneName"] as? String ?? ""
        case "SceneListChanged", "InputCreated", "InputRemoved", "InputNameChanged": refresh()
        case "StreamStateChanged": streaming = d["outputActive"] as? Bool ?? false
        case "RecordStateChanged": recording = d["outputActive"] as? Bool ?? false
        case "InputVolumeChanged": volumes[n, default: AppVolume()].volume = Self.fader(d["inputVolumeMul"] as? Double ?? 1)
        case "InputMuteStateChanged": volumes[n, default: AppVolume()].muted = d["inputMuted"] as? Bool ?? false
        default: return
        }
        onChange?()
    }
    static func fader(_ mul: Double) -> Double { min(1, max(0, cbrt(mul))) }
    func set(_ input: String, volume: Double) {
        let v = max(0, min(1, volume)); volumes[input, default: AppVolume()].volume = v
        request("SetInputVolume", ["inputName": input, "inputVolumeMul": v * v * v]); onChange?()
    }
    func toggleMute(_ input: String) { request("ToggleInputMute", ["inputName": input]) }
    func run(_ a: OBSAction) {
        switch a {
        case .scene(let s): request("SetCurrentProgramScene", ["sceneName": s])
        case .toggleMute(let s): toggleMute(s)
        case .toggleStream: request("ToggleStream")
        case .toggleRecord: request("ToggleRecord")
        case .toggleVirtualCam: request("ToggleVirtualCam")
        case .saveReplay: request("SaveReplayBuffer")
        }
    }
}
