import AppKit
import ServiceManagement
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var term: DispatchSourceSignal?, awake: NSObjectProtocol?
    func applicationDidFinishLaunching(_ n: Notification) {
        // Quitting from the terminal also saves and gives the apps their sound back.
        signal(SIGTERM, SIG_IGN)
        term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term?.setEventHandler { NSApp.terminate(nil) }; term?.resume()
        // The knobs must answer at once without a window too, when macOS would slow the app down.
        awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Answering the Stream 100")
        MainActor.assumeIsolated { MainWindow.followDock() }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    /// Opened again from Spotlight, Finder or the Dock. `hasVisibleWindows` also counts the menu bar icon, so look for a real window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        MainActor.assumeIsolated {
            if sender.windows.contains(where: { $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized }) { return true }
            MainWindow.show(); return false
        }
    }
    func applicationWillTerminate(_ n: Notification) { MainActor.assumeIsolated { Controller.shared.shutdown() } }
    func applicationDidBecomeActive(_ n: Notification) { MainActor.assumeIsolated { Controller.shared.audio.recheckPermission() } }
}

/// SwiftUI only gives `openWindow` to its own views, so one of them keeps it for the rest of the app.
@MainActor enum MainWindow {
    fileprivate static var open: OpenWindowAction?
    static func show() { bringForward { open?(id: "main") } }
    /// Opens a window from the menu bar, where the app may be out of the Dock and behind the others.
    static func bringForward(_ window: () -> Void) { NSApp.setActivationPolicy(.regular); window(); NSApp.activate() }

    /// The app is in the Dock only while it has a window, even a minimized one. Without any, it lives in the menu bar.
    static func followDock() {
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { _ in
            DispatchQueue.main.async {   // the window is still there while it closes
                if !NSApp.isHidden, !NSApp.windows.contains(where: { $0.canBecomeMain && $0.isVisible || $0.isMiniaturized }) { NSApp.setActivationPolicy(.accessory) }
            }
        }
    }
}
/// The menu bar icon is the view that is always there, even when the app starts without a window.
private struct BarIcon: View {
    @EnvironmentObject var c: Controller
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Image(systemName: c.connected ? "slider.vertical.3" : "slider.horizontal.below.square.filled.and.square")
            .accessibilityLabel("Stream 100").onAppear { MainWindow.open = openWindow }
    }
}

@main
enum Main {
    static func main() { let a = CommandLine.arguments
        if a.contains("--test-hotkey") { MainActor.assumeIsolated { AudioSelfTest.hotkey() } } else if a.contains("--test-spotify") { MainActor.assumeIsolated { AudioSelfTest.spotify() } } else if a.contains("--test-audio") { AudioSelfTest.run() } else if let id = argument("--test-route") { MainActor.assumeIsolated { AudioSelfTest.route(id) } } else if let n = argument("--test-call-mode") { AudioSelfTest.call(Int(n) ?? 3) } else if let n = argument("--test-mute") { MainActor.assumeIsolated { AudioSelfTest.mute(n) } } else if a.contains("--measure") { AudioSelfTest.meter() } else if let m = argument("--test-discord") { DiscordMute.selfTest(press: m == "press") } else { Stream100App.main() } }
}
struct Stream100App: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var c = Controller.shared
    var body: some Scene {
        Window("Stream 100", id: "main") { ContentView().environmentObject(c) }
            .windowResizability(.contentMinSize)
            .defaultSize(width: 1120, height: 680)
        SwiftUI.Settings { SettingsView().environmentObject(c) }
        MenuBarExtra { MenuContent().environmentObject(c) } label: { BarIcon().environmentObject(c) }
    }
}

struct MenuContent: View {
    @EnvironmentObject var c: Controller
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        Text(c.connected ? "Stream 100 connected" : "Stream 100 disconnected")
        if let mic = c.audio.strayMic { Text("Discord is listening to \(mic)"); Button("Reopen Discord") { SystemActions.reopenDiscord() } }
        Divider()
        Picker("Profile", selection: Binding(get: { c.config.active }, set: { c.select(profile: $0) })) {
            ForEach(c.config.profiles) { Text($0.name).tag($0.id) }
        }
        Button("Open Window…") { MainWindow.show() }
        Button("Settings…") { MainWindow.bringForward { openSettings() } }
        Divider()
        Button("Quit") { NSApp.terminate(nil) }
    }
}

struct SettingsView: View {
    @EnvironmentObject var c: Controller
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    @State private var password = ""
    var body: some View {
        TabView {
            Form {
                Section("Display") {
                    Slider(value: Binding(get: { Double(c.config.settings.brightness) }, set: { c.config.settings.brightness = Int($0) }), in: 1...100) { Text("Brightness") }.tint(.theme(Theme.ink))
                    Picker("Bar style", selection: $c.config.settings.meterStyle) { ForEach(1...4, id: \.self) { Text("Style \($0)").tag($0) } }
                    Toggle("Show sound level on the bars", isOn: $c.config.settings.showMeters)
                    Toggle("Show text below the buttons", isOn: $c.config.settings.showButtonLabels)
                    Picker("Dim when idle", selection: $c.config.settings.dimAfterMinutes) {
                        Text("Never").tag(0); ForEach([1, 5, 10, 30, 60], id: \.self) { Text("After \($0) min").tag($0) }
                    }
                    Slider(value: Binding(get: { Double(c.config.settings.dimLevel) }, set: { c.config.settings.dimLevel = Int($0) }), in: 0...60) { Text("Dimmed brightness") }.tint(.theme(Theme.ink))
                    Toggle("Turn off when the Mac is locked", isOn: $c.config.settings.offWhenLocked)
                }
                Section("Knobs") {
                    Picker("Sensitivity", selection: $c.config.settings.step) { Text("Fine").tag(1.0); Text("Normal").tag(2.0); Text("Fast").tag(4.0) }
                }
                Section("Microphone") {
                    Toggle("Warn when Discord uses another microphone", isOn: $c.config.settings.warnDiscordMic)
                    Toggle("Never use a Bluetooth microphone", isOn: $c.config.settings.avoidBluetoothMic)
                    Text("macOS picks a headset’s microphone when it connects, and all sound gets worse while an app listens to it. With this on, Stream 100 goes back to the last microphone you used, or to another external or built-in one.").font(.caption).foregroundStyle(.theme(Theme.soft))
                }
                let changed = c.audio.volumes.filter { $0.value != AppVolume() }.sorted { $0.key < $1.key }
                if !changed.isEmpty {
                    Section("Changed volumes") {
                        ForEach(changed, id: \.key) { id, v in
                            let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { $0.deletingPathExtension().lastPathComponent } ?? id
                            LabeledContent(name) {
                                Text(v.muted ? "Muted" : "\(Int((v.volume * 100).rounded()))%").monospacedDigit()
                                Button("Reset to 100%") { c.audio.reset(id) }.accessibilityLabel("Reset \(name) to 100%")
                            }
                        }
                    }
                }
                Section("General") {
                    Toggle("Open at login", isOn: Binding(get: { login }, set: { on in
                        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister(); loginError = nil } catch { loginError = error.localizedDescription }
                        login = SMAppService.mainApp.status == .enabled
                    }))
                    if let loginError { Text(loginError).font(.caption).foregroundStyle(.theme(Theme.danger)) }
                }
            }.themedForm().tabItem { Label("General", systemImage: "gearshape") }
            Form {
                Section {
                    Toggle("Connect to OBS", isOn: $c.config.settings.obsEnabled)
                    TextField("Address", text: $c.config.settings.obsHost)
                    TextField("Port", value: $c.config.settings.obsPort, format: .number.grouping(.never))
                    SecureField("Password", text: $password, prompt: Text(Secret.read().isEmpty ? "No password saved" : "Saved in Keychain"))
                    HStack {
                        StatusLabel(on: c.obs.connected, text: c.obs.connected ? "Connected" : c.obs.problem ?? "Disconnected")
                        Spacer()
                        Button("Save and Reconnect") { if !password.isEmpty { Secret.write(password); password = "" }; c.reconnectOBS() }
                    }
                } footer: { Text("In OBS: Tools → WebSocket Server Settings → Enable.") }
            }.themedForm().tabItem { Label("OBS", systemImage: "record.circle") }
        }.frame(width: 480, height: 470)
    }
}
