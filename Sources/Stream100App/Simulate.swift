import AppKit
import Stream100Kit

extension Controller {
    /// `--simulate "turn 1 5;press 2;button 4;wait 500;state x"`: injects events as if they came from the device.
    func simulate(_ script: String) {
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
                    guard let device = device as? Device else { break }
                    let l = device.takeLatency()
                    print(String(format: "[%@] to the cable: average %.0f ms, worst %.0f ms over %d frames | longest queue %d | handling 1 count: average %.1f ms, worst %.1f ms | thread wait: worst %.0f ms",
                                 w.dropFirst().joined(separator: " "), l.average, l.worst, Int(l.count), simQueue, simWork.reduce(0, +) / Double(max(simWork.count, 1)), simWork.max() ?? 0, simHop))
                    simWork = []; simQueue = 0; simHop = 0
                case "mic":   // microphone peak every 100 ms, for n×100 ms
                    print("  " + audio.micInfo); print("microphone: \(audio.micName) | used by \(audio.micUsers.sorted()) | permission \(audio.micAccess.rawValue) | volume \(Int((audio.micVolume * 100).rounded()))% muted \(audio.micMuted) | discord muted \(discord.muted.map { "\($0)" } ?? "?")")
                    var line: [String] = []
                    for _ in 0..<max(n + 1, 1) { micTop = 0; micShown = 0; try? await Task.sleep(for: .milliseconds(100)); line.append(String(format: "%.3f>%.0f%%%@", micTop, micShown * 100, meters.speaking ? "*" : "")) }
                    print(String(format: "  noise %.4f  ", voice.noise) + line.joined(separator: " "))
                case "routes": audio.routeInfo.forEach { print("    " + $0) }
                case "hide": discord.pretendHidden = w.count > 1 && w[1] == "yes"
                case "discord": print("  discord muted \(discord.muted.map { "\($0)" } ?? "?") visible \(discord.visible) | Mac mic muted \(audio.micMuted) | fallback \(hold.mic != nil) | icon \(isActive(.muteDiscord))")
                case "state":
                    let k = (0..<4).map { i in let s = state(i); return "\(dialLabel(i))=\(Int((s.volume * 100).rounded()))%\(s.muted ? " muted" : "") level \(Int(max(peaks[i].0, peaks[i].1) * 100))" }.joined(separator: " | ")
                    let st = (device as? Device)?.stats ?? .init()
                    print("  text on screen: \(shownLabel)"); print("[\(w.dropFirst().joined(separator: " "))] page \(pageIndex + 1) | \(k) | active buttons \((0..<4).filter { isActive(page.buttons[$0].action) }.map { $0 + 1 }) | screen \(screen) usb \(connected) \(st)")
                default: print("?", cmd)
                }
            }
            print("done")
        }
    }
}
