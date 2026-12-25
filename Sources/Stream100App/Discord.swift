import AppKit
import ApplicationServices

/// Aperta o botão de mudo do próprio Discord, em segundo plano, pela Acessibilidade do macOS.
/// Não lê mensagens: procura só o painel do usuário e guarda a referência do botão.
final class DiscordMute {
    static let bundleID = "com.hnc.Discord"
    /// nil = desconhecido (Discord fechado, janela não encontrada ou sem permissão).
    private(set) var muted: Bool?
    var onChange: (() -> Void)?
    private let queue = DispatchQueue(label: "stream100.discord", qos: .userInitiated)
    private var button: AXUIElement?, pid: pid_t = 0, lastSearch = Date.distantPast, visited = 0
    static var allowed: Bool { AXIsProcessTrusted() }

    enum Outcome { case confirmed, blind, failed }
    /// true quando o estado foi lido no próprio Discord; false quando é só o último conhecido.
    private(set) var visible = false
    private var pending: Bool?, requests = 0
    /// Estado a mostrar: o pedido em andamento ou o último lido.
    var state: Bool? { pending ?? muted }
    var pretendHidden = false   // só para testes

    /// Muta ou desmuta no Discord. `blind`: o botão estava escondido, então mandou o atalho sem poder conferir.
    func set(_ want: Bool, _ done: @escaping (Outcome) -> Void) {
        // O ícone muda na hora; `pending` vale até o último pedido terminar, para dois apertos rápidos não se atropelarem.
        let assumed = state ?? false
        pending = want; requests += 1; let mine = requests
        let done = { (o: Outcome) in if mine == self.requests { self.pending = nil }; done(o) }
        onChange?()
        queue.async { [self] in
            if let b = locate(force: true) {
                if read(b) == want { return finish(want, visible: true) { done(.confirmed) } }
                AXUIElementPerformAction(b, kAXPressAction as CFString)
                if settled(want) { return finish(want, visible: true) { done(.confirmed) } }
                sendShortcut()   // o botão não reagiu
                if settled(want) { return finish(want, visible: true) { done(.confirmed) } }
                return finish(button.flatMap(read), visible: true) { done(.failed) }
            }
            // A janela responde, mas algo aberto por cima esconde o botão.
            guard pid > 0, visited > 50 else { return finish(nil, visible: false) { done(.failed) } }
            if assumed != want { sendShortcut() }
            finish(want, visible: false) { done(.blind) }
        }
    }
    /// Espera até 0,6 s o Discord mostrar o estado pedido, procurando o botão de novo se preciso.
    private func settled(_ want: Bool) -> Bool {
        for k in 0..<6 {
            usleep(100_000)
            if k == 3 { button = nil }   // a referência pode ter ficado velha
            if let b = locate(force: true), read(b) == want { return true }
        }
        return false
    }
    func refresh() {
        queue.async { [self] in
            if let b = locate(force: false) { return finish(read(b), visible: true) {} }
            // Escondido: vale o último estado conhecido. Sem janela: desconhecido.
            let hidden = pid > 0 && visited > 50
            DispatchQueue.main.async { let old = (self.muted, self.visible); self.visible = false; if !hidden { self.muted = nil }; if old != (self.muted, false) { self.onChange?() } }
        }
    }
    private func finish(_ state: Bool?, visible v: Bool, _ then: @escaping () -> Void) {
        DispatchQueue.main.async { let new = state != self.muted || v != self.visible; self.muted = state; self.visible = v; then(); if new { self.onChange?() } }
    }

    /// `--teste-discord ler|apertar`: localiza o botão e, em "apertar", muta e desmuta em seguida.
    static func selfTest(press: Bool) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let d = DiscordMute(), t = Date()
        guard allowed else { return print("sem permissão de Acessibilidade") }
        guard let b = d.locate(force: true) else { return print("botão não encontrado") }
        print(String(format: "encontrado em %.2f s, mudo: ", Date().timeIntervalSince(t)) + (d.read(b).map { "\($0)" } ?? "?"))
        if argument("--teste-discord") == "atalho" {
            for _ in 0..<2 { let was = d.read(b); d.sendShortcut(); usleep(700_000); print("atalho: antes \(was.map { "\($0)" } ?? "?"), depois \(d.read(b).map { "\($0)" } ?? "?")") }
            return
        }
        guard press else { return }
        for _ in 0..<2 { print("apertar:", AXUIElementPerformAction(b, kAXPressAction as CFString) == .success); usleep(600_000); print("mudo agora:", d.read(b).map { "\($0)" } ?? "referência perdida", "| rótulo:", d.node(b).label); let r = d.search(AXUIElementCreateApplication(d.pid)); print("  busca nova acha o mesmo botão:", r.map { CFEqual($0, b) } ?? false) }
    }

    /// ⌘⇧M, o atalho de mudo do Discord, entregue direto a ele, sem trazer a janela para a frente.
    private func sendShortcut() {
        guard pid > 0 else { return }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: 46, keyDown: down)
            e?.flags = [.maskCommand, .maskShift]; e?.postToPid(pid); usleep(20_000)
        }
    }

    private static func path(_ pid: pid_t) -> String {
        var b = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &b, 4096) > 0 ? String(cString: b) : ""
    }
    /// O Discord se reinicia por dentro ao abrir e o macOS às vezes informa pid -1; aí procura pelo caminho.
    private static func findPID(current: pid_t) -> pid_t? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated }) else { return nil }
        if app.processIdentifier > 0 { return app.processIdentifier }
        guard let dir = app.bundleURL?.appendingPathComponent("Contents/MacOS/").path else { return nil }
        if current > 0, path(current).hasPrefix(dir) { return current }
        var pids = [pid_t](repeating: 0, count: 8192)
        let n = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        return pids.prefix(max(0, n)).first { $0 > 0 && path($0).hasPrefix(dir) }
    }

    private func locate(force: Bool) -> AXUIElement? {
        guard Self.allowed, let now = Self.findPID(current: pid) else { button = nil; pid = 0; return nil }
        if now != pid { pid = now; button = nil }
        if pretendHidden { button = nil; visited = 100; return nil }
        // Procura de novo a cada 5 s mesmo com a referência respondendo: ela pode ser de uma tela que já saiu.
        let age = Date().timeIntervalSince(lastSearch)
        if let b = button, read(b) != nil, force || age < 5 { return b }
        button = nil
        guard force || age > 2 else { return nil }
        lastSearch = Date()
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 1)
        // O Discord (Electron) só monta a árvore de acessibilidade quando um app pede.
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        for attempt in 0..<(force ? 6 : 1) {
            if attempt > 0 { usleep(300_000) }
            if let b = search(root) { button = b; return b }
            // A janela já foi montada e o botão não está nela (um painel do Discord aberto por cima esconde o resto): não insiste.
            if visited > 50 { break }
        }
        return nil
    }
    private struct Node { var role = "", subrole = "", label = "", classes: [String] = [], children: [AXUIElement] = [] }
    private func node(_ e: AXUIElement) -> Node {
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, "AXDOMClassList", kAXChildrenAttribute] as CFArray
        var out: CFArray?; var n = Node()
        guard AXUIElementCopyMultipleAttributeValues(e, names, [], &out) == .success, let v = out as? [Any], v.count == 6 else { return n }
        n.role = v[0] as? String ?? ""; n.subrole = v[1] as? String ?? ""
        n.label = [v[2] as? String, v[3] as? String].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        n.classes = v[4] as? [String] ?? []; n.children = v[5] as? [AXUIElement] ?? []
        return n
    }
    /// Em largura até o painel do usuário (classe "panels…"); dentro dele, os dois últimos interruptores são o mudo e o áudio.
    private func search(_ root: AXUIElement) -> AXUIElement? {
        var queue = [root], i = 0
        defer { visited = i }
        while i < queue.count, i < 8000 {
            let n = node(queue[i]); i += 1
            if n.classes.contains(where: { $0.hasPrefix("panels") }) {
                var stack = Array(n.children.reversed()), switches: [(AXUIElement, String)] = [], seen = 0
                while let e = stack.popLast(), seen < 500 {
                    let c = node(e); seen += 1
                    if c.role == kAXCheckBoxRole || c.subrole == "AXSwitch" { switches.append((e, c.label)) }
                    stack += c.children.reversed()
                }
                if argument("--simular") != nil || argument("--teste-discord") != nil { print("  painel do Discord: \(switches.map(\.1)) em \(i) nós") }
                let names = ["mute", "unmute", "silenciar", "mudo", "desativar microfone", "ativar microfone"]
                return switches.first { s in names.contains { s.1.lowercased().hasPrefix($0) } }?.0 ?? (switches.count >= 2 ? switches[switches.count - 2].0 : nil)
            }
            queue += n.children
        }
        if argument("--simular") != nil || argument("--teste-discord") != nil { print("  painel do Discord não encontrado em \(i) nós") }
        return nil
    }
    private func read(_ e: AXUIElement) -> Bool? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v) == .success else { return nil }
        return (v as? NSNumber)?.boolValue ?? (v as? String).map { $0 == "1" }
    }
}
