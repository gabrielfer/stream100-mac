import CryptoKit
import Network
import XCTest
@testable import Stream100App

/// A stand-in for OBS on this Mac: speaks obs-websocket v5, with a password.
final class FakeOBS: @unchecked Sendable {
    var vague = false   // answers without saying what was asked
    let password: String, queue = DispatchQueue(label: "fake.obs")
    private var listener: NWListener!, client: NWConnection?
    private var scene = "Main", streaming = false, recording = false
    private var volumes = ["Mic": 1.0, "Desktop": 0.125], muted = ["Mic": false, "Desktop": true], log: [String] = []
    private let salt = "c2FsdA==", challenge = "Y2hhbGxlbmdl"
    var port: Int { Int(listener.port!.rawValue) }
    var requests: [String] { queue.sync { log } }

    init(password: String, port: UInt16 = 0) throws {
        self.password = password
        let p = NWParameters.tcp; p.allowLocalEndpointReuse = true
        p.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!)
        listener = try NWListener(using: p)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            client = c; c.start(queue: queue); read(c)
            send(0, password.isEmpty ? ["rpcVersion": 1] : ["rpcVersion": 1, "authentication": ["challenge": challenge, "salt": salt]])
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw XCTSkip("no local port available") }
    }
    func stop() { queue.sync { client?.cancel(); listener.cancel() } }
    func announce(_ type: String, _ data: [String: Any]) { let d: [String: Any] = ["eventType": type, "eventData": data]; queue.sync { send(5, d) } }

    /// Something that is not what obs-websocket says.
    func babble() { queue.sync { send(9, [:]); send(5, [:]); send(7, [:]); client?.send(content: Data(#"{"op":5,"d":"?"}"#.utf8), contentContext: .init(identifier: "b", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]), completion: .idempotent) } }
    private func hash(_ s: String) -> String { Data(SHA256.hash(data: Data(s.utf8))).base64EncodedString() }
    private func send(_ op: Int, _ d: [String: Any]) {
        client?.send(content: try! JSONSerialization.data(withJSONObject: ["op": op, "d": d]), contentContext: .init(identifier: "m", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]), completion: .idempotent)
    }
    private func read(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil, let data else { return }
            if let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { answer(j, c) }
            read(c)
        }
    }
    private func answer(_ j: [String: Any], _ c: NWConnection) {
        let d = j["d"] as? [String: Any] ?? [:]
        if j["op"] as? Int == 1 {
            if password.isEmpty || d["authentication"] as? String == hash(hash(password + salt) + challenge) { return send(2, ["negotiatedRpcVersion": 1]) }
            let m = NWProtocolWebSocket.Metadata(opcode: .close); m.closeCode = .privateCode(4009)   // OBS: authentication failed
            return c.send(content: nil, contentContext: .init(identifier: "c", metadata: [m]), completion: .idempotent)
        }
        guard let type = d["requestType"] as? String else { return }
        let q = d["requestData"] as? [String: Any] ?? [:], n = q["inputName"] as? String ?? ""; var r: [String: Any] = [:]
        if !type.hasPrefix("Get") { log.append(type) }
        switch type {
        case "GetSceneList": r = ["currentProgramSceneName": scene, "scenes": [["sceneName": "Break"], ["sceneName": "Main"]]]
        case "GetStreamStatus": r = ["outputActive": streaming]
        case "GetRecordStatus": r = ["outputActive": recording]
        case "GetInputList": r = ["inputs": ["Mic", "Desktop", "Camera"].map { ["inputName": $0] }]
        case "GetInputVolume": if let v = volumes[n] { r = ["inputVolumeMul": v] }   // the camera has no sound
        case "GetInputMute": if let v = muted[n] { r = ["inputMuted": v] }
        case "SetInputVolume": volumes[n] = q["inputVolumeMul"] as? Double
        case "ToggleInputMute": muted[n]?.toggle(); send(5, ["eventType": "InputMuteStateChanged", "eventData": ["inputName": n, "inputMuted": muted[n]!]])
        case "SetCurrentProgramScene": scene = q["sceneName"] as? String ?? ""; send(5, ["eventType": "CurrentProgramSceneChanged", "eventData": ["sceneName": scene]])
        case "ToggleStream": streaming.toggle(); send(5, ["eventType": "StreamStateChanged", "eventData": ["outputActive": streaming]])
        case "ToggleRecord": recording.toggle(); send(5, ["eventType": "RecordStateChanged", "eventData": ["outputActive": recording]])
        default: break
        }
        send(7, ["requestType": type, "requestId": d["requestId"] ?? "", "requestStatus": ["result": true, "code": 100], "responseData": vague && n.isEmpty && type != "GetInputList" ? [:] : r])
    }
    func volume(_ n: String) -> Double? { queue.sync { volumes[n] } }
}

@MainActor final class OBSTests: XCTestCase {
    private lazy var obs: OBSClient = { let o = OBSClient(); o.password = { "secret" }; o.retryAfter = 0.2; return o }()   // never the Keychain
    private var server: FakeOBS?

    private func connect(_ password: String = "secret") async throws {
        let s = try FakeOBS(password: password); server = s
        obs.configure(enabled: true, host: "127.0.0.1", port: s.port)
    }
    func testConnectsAndReadsEverything() async throws {
        try await connect(); await eventually("sources with sound") { obs.connected && obs.inputs.count == 2 && obs.volumes["Desktop"]?.muted == true }
        XCTAssertEqual(obs.scenes, ["Main", "Break"], "same order as in OBS, which sends them upside down"); XCTAssertEqual(obs.scene, "Main")
        XCTAssertEqual(obs.inputs, ["Desktop", "Mic"], "the camera has no sound and stays out")
        XCTAssertEqual(obs.volumes["Desktop"]!.volume, 0.5, accuracy: 1e-6); XCTAssertNil(obs.problem)
    }
    func testWrongPassword() async throws {
        try await connect("another one"); await eventually("explains the problem") { obs.problem == "Incorrect OBS password" }
        XCTAssertFalse(obs.connected)
    }
    func testWithoutAPassword() async throws { try await connect(""); await eventually("connected") { obs.connected } }
    func testAnOBSThatLeavesThingsOut() async throws {
        let s = try FakeOBS(password: "secret"); s.vague = true; server = s; obs.configure(enabled: true, host: "127.0.0.1", port: s.port); await eventually("connected, and the last answer arrived") { obs.volumes["Desktop"]?.muted == true }
        XCTAssertEqual(obs.scenes, []); XCTAssertEqual(obs.scene, ""); XCTAssertFalse(obs.streaming || obs.recording); var changes = 0; obs.onChange = { changes += 1 }
        for e in ["CurrentProgramSceneChanged", "StreamStateChanged", "RecordStateChanged", "InputVolumeChanged", "InputMuteStateChanged", "SomethingNew"] { s.announce(e, [:]) }; s.babble()
        await eventually("read") { changes == 5 }; XCTAssertEqual(obs.volumes[""], AppVolume()); obs.toggleMute("Mic"); await eventually("still talking") { obs.volumes["Mic"]?.muted == true }; XCTAssertTrue(obs.connected)
    }
    func testOBSClosed() async {
        obs.configure(enabled: true, host: "127.0.0.1", port: 1); await eventually("explains the problem") { obs.problem == "OBS not found" }
        XCTAssertFalse(obs.connected)
    }
    func testComesBackWhenOBSReopens() async throws {
        try await connect(); await eventually("connected") { obs.connected }
        let port = server!.port; server!.stop(); await eventually("noticed it closed") { !obs.connected }
        server = try FakeOBS(password: "secret", port: UInt16(port)); await eventually("connected again") { obs.connected && obs.problem == nil }
    }
    func testActions() async throws {
        try await connect(); await eventually("connected") { obs.connected && obs.inputs.count == 2 }
        obs.run(.scene("Break")); await eventually("scene") { obs.scene == "Break" }
        obs.run(.toggleStream); await eventually("streaming") { obs.streaming }
        obs.run(.toggleRecord); await eventually("recording") { obs.recording }
        obs.run(.toggleMute("Mic")); await eventually("muted") { obs.volumes["Mic"]?.muted == true }
        obs.run(.toggleVirtualCam); obs.run(.saveReplay); await eventually("requests") { server!.requests.suffix(2) == ["ToggleVirtualCam", "SaveReplayBuffer"] }
    }
    func testNoticesWhatChangesInOBS() async throws {
        try await connect(); await eventually("connected") { obs.connected && obs.inputs.count == 2 }
        server!.announce("SomethingNew", [:]); server!.announce("CurrentProgramSceneChanged", ["sceneName": "Break"]); await eventually("scene") { obs.scene == "Break" }
        server!.announce("SceneListChanged", [:]); await eventually("asks for everything again") { obs.scene == "Main" }
    }
    func testTurningItOffClosesTheConnection() async throws {
        try await connect(); await eventually("connected") { obs.connected }
        obs.configure(enabled: false, host: "127.0.0.1", port: server!.port); XCTAssertFalse(obs.connected)
    }
    func testAnAddressThatIsNotOne() { obs.configure(enabled: true, host: "not an address", port: 1); XCTAssertEqual(obs.problem, "Invalid address") }
    func testVolumeUsesTheSameScaleBothWays() async throws {
        try await connect(); await eventually("connected") { obs.connected && obs.inputs.count == 2 }
        obs.set("Mic", volume: 0.5); await eventually("reached OBS") { server!.volume("Mic") == 0.125 }
        server!.announce("InputVolumeChanged", ["inputName": "Mic", "inputVolumeMul": 0.027]); await eventually("reached the knob") { abs(obs.volumes["Mic"]!.volume - 0.3) < 1e-6 }
    }
}
