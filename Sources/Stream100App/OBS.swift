import CryptoKit
import Foundation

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
