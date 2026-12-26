import SwiftUI
import UniformTypeIdentifiers

enum Slot: Hashable {
    case dial(Int), button(Int)
    /// The next one in that direction. On the device, each knob has a button below it.
    func moved(_ d: MoveCommandDirection) -> Slot {
        switch (self, d) {
        case (.dial(let i), .left): .dial(max(0, i - 1))
        case (.dial(let i), .right): .dial(min(3, i + 1))
        case (.dial(let i), .down): .button(i)
        case (.button(let i), .left): .button(max(0, i - 1))
        case (.button(let i), .right): .button(min(3, i + 1))
        case (.button(let i), .up): .dial(i)
        default: self
        }
    }
}

/// A palette item, dragged as JSON text.
enum PaletteItem: Codable, Hashable {
    case dial(DialTarget), button(ButtonAction)
    var json: String { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "" }
    init?(json: String) { guard let v = try? JSONDecoder().decode(PaletteItem.self, from: Data(json.utf8)) else { return nil }; self = v }
    /// Where it goes: the selected place or, if that is of the other kind, the first empty one. Never on top of something that was not selected.
    func place(selected: Slot, on page: Page) -> Slot? {
        switch (self, selected) {
        case (.dial, .dial), (.button, .button): selected
        case (.dial, _): page.dials.firstIndex { $0.target == .none }.map(Slot.dial)
        case (.button, _): page.buttons.firstIndex { $0.action == .none }.map(Slot.button)
        }
    }
}
struct PaletteEntry: Identifiable { let id = UUID(); let item: PaletteItem, name: String, symbol: String }
let palette: [(String, [PaletteEntry])] = [
    ("Volume (knobs)", [
        .init(item: .dial(.system), name: "System volume", symbol: "speaker.wave.3.fill"),
        .init(item: .dial(.microphone), name: "Microphone", symbol: "mic.fill"),
        .init(item: .dial(.apps([])), name: "One or more apps", symbol: "app.fill"),
        .init(item: .dial(.foreground), name: "Focused app", symbol: "macwindow"),
        .init(item: .dial(.others), name: "All other apps", symbol: "square.stack.3d.up.fill"),
        .init(item: .dial(.crossfade(nil, nil)), name: "Crossfader (two apps)", symbol: "arrow.left.and.right"),
        .init(item: .dial(.obs("")), name: "OBS audio source", symbol: "record.circle"),
    ]),
    ("Sound", [
        .init(item: .button(.muteMicrophone), name: "Mute microphone", symbol: "mic.slash.fill"),
        .init(item: .button(.muteDiscord), name: "Mute me on Discord", symbol: "mic.slash.circle.fill"),
        .init(item: .button(.muteDial(0)), name: "Mute a channel", symbol: "speaker.slash.fill"),
        .init(item: .button(.muteSystem), name: "Mute system", symbol: "speaker.slash"),
        .init(item: .button(.muteAll), name: "Mute all", symbol: "speaker.slash.circle.fill"),
        .init(item: .button(.pushToMute), name: "Hold to mute", symbol: "hand.raised.fill"),
        .init(item: .button(.pushToTalk), name: "Hold to talk", symbol: "mic.badge.plus"),
        .init(item: .button(.solo(0)), name: "Solo a channel", symbol: "headphones"),
    ]),
    ("Media", [
        .init(item: .button(.playPause), name: "Play/Pause", symbol: "playpause.fill"),
        .init(item: .button(.nextTrack), name: "Next track", symbol: "forward.end.fill"),
        .init(item: .button(.previousTrack), name: "Previous track", symbol: "backward.end.fill"),
    ]),
    ("Navigation", [
        .init(item: .button(.nextPage), name: "Next page", symbol: "chevron.right.2"),
        .init(item: .button(.previousPage), name: "Previous page", symbol: "chevron.left.2"),
        .init(item: .button(.goToPage(nil)), name: "Go to a page", symbol: "doc.on.doc.fill"),
        .init(item: .button(.switchProfile(nil)), name: "Switch profile", symbol: "person.crop.circle.fill"),
        .init(item: .button(.screenOff), name: "Turn off the screen", symbol: "moon.fill"),
    ]),
    ("Mac", [
        .init(item: .button(.hotkey(Hotkey())), name: "Keyboard shortcut", symbol: "keyboard.fill"),
        .init(item: .button(.launch("")), name: "Open app or file", symbol: "arrow.up.forward.app.fill"),
        .init(item: .button(.url("")), name: "Open website", symbol: "globe"),
    ]),
    ("Spotify", [
        .init(item: .button(.spotify(.playPause)), name: "Play/Pause Spotify", symbol: "playpause.circle.fill"),
        .init(item: .button(.spotify(.next)), name: "Next song", symbol: "forward.end.fill"),
        .init(item: .button(.spotify(.previous)), name: "Previous song", symbol: "backward.end.fill"),
        .init(item: .button(.spotify(.shuffle)), name: "Shuffle", symbol: "shuffle"),
        .init(item: .button(.spotify(.repeating)), name: "Repeat", symbol: "repeat"),
        .init(item: .button(.spotify(.play(""))), name: "Play a playlist or song", symbol: "music.note.list"),
    ]),
    ("OBS", [
        .init(item: .button(.obs(.scene(""))), name: "Switch scene", symbol: "rectangle.on.rectangle.fill"),
        .init(item: .button(.obs(.toggleStream)), name: "Start/stop streaming", symbol: "dot.radiowaves.left.and.right"),
        .init(item: .button(.obs(.toggleRecord)), name: "Start/stop recording", symbol: "record.circle.fill"),
        .init(item: .button(.obs(.toggleMute(""))), name: "Mute a source", symbol: "speaker.slash.fill"),
        .init(item: .button(.obs(.toggleVirtualCam)), name: "Virtual camera", symbol: "web.camera.fill"),
        .init(item: .button(.obs(.saveReplay)), name: "Save replay", symbol: "gobackward"),
    ]),
]

struct ContentView: View {
    @EnvironmentObject var c: Controller
    @State private var slot: Slot = .dial(0)
    @State private var confirmProfile = false
    @State private var confirmPage = false
    @State private var picked: UUID?   // in the palette, with the arrow keys
    @State private var byKeyboard = false
    @State private var keys: Any?
    @FocusState private var focus: Area?
    private enum Area { case palette, panel }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 230)
            separator
            VStack(spacing: 16) {
                if !c.audio.permission { permissionBanner }
                if let mic = c.audio.strayMic { strayMicBanner(mic) }
                Spacer(minLength: 0)
                PanelView(slot: $slot, showFocus: byKeyboard && focus == .panel, assign: assign).focused($focus, equals: .panel)
                pages
                brightness
                Spacer(minLength: 0)
            }.padding(20).frame(minWidth: 540, maxWidth: .infinity).foregroundStyle(.theme(Theme.ink))
            separator
            Inspector(slot: slot).frame(width: 290)
        }
        .frame(minWidth: 1070, minHeight: 630)
        .background(.theme(Theme.window))
        .onAppear {
            // Not on the list, where a key typed as the window opens could change a knob.
            DispatchQueue.main.async { focus = .panel }
            // The place of the keyboard only shows while the keyboard is in use, not after a click.
            keys = keys ?? NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { byKeyboard = $0.type == .keyDown; if !byKeyboard { picked = nil }; return $0 }
        }
        .onDisappear { if let keys { NSEvent.removeMonitor(keys) }; keys = nil }
        .onChange(of: focus) { picked = focus == .palette && byKeyboard ? picked ?? palette[0].1[0].id : nil }
        .toolbarBackground(.theme(Theme.window), for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                StatusLabel(on: c.connected, text: c.connected ? "Connected" : "Disconnected").font(.callout).padding(.horizontal, 8)
            }
            ToolbarItem {
                Menu(c.profile.name) {
                    ForEach(c.config.profiles) { p in Button { c.select(profile: p.id) } label: { if p.id == c.config.active { Label(p.name, systemImage: "checkmark") } else { Text(p.name) } } }
                    Divider()
                    Button("New Profile") { c.addProfile(copying: false) }
                    Button("Duplicate Profile") { c.addProfile(copying: true) }
                    Button("Delete Profile…", role: .destructive) { confirmProfile = true }.disabled(c.config.profiles.count < 2)
                }.help("Profile")
            }
            ToolbarItem { SettingsLink { Label("Settings", systemImage: "gearshape") } }
        }
        .confirmationDialog("Delete the profile “\(c.profile.name)”?", isPresented: $confirmProfile) { Button("Delete", role: .destructive) { c.deleteProfile() } } message: { Text("Its pages will be deleted too.") }
        .confirmationDialog("Delete the page “\(c.page.name)”?", isPresented: $confirmPage) { Button("Delete", role: .destructive) { c.deletePage() } }
    }
    private var separator: some View { Rectangle().fill(.theme(Theme.line)).frame(width: 1).ignoresSafeArea() }
    private var permissionBanner: some View {
        HStack {
            Image(systemName: "lock.fill")
            Text("To control the volume of each app, macOS needs to allow system audio recording. The sound is not recorded.").font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Allow") { c.audio.requestPermission() }.buttonStyle(.borderedProminent).tint(.theme(Theme.accent))
            Button("System Settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }
        }.padding(12).background(.theme(Theme.card), in: RoundedRectangle(cornerRadius: 10))
    }
    private func strayMicBanner(_ mic: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
            Text("Discord is listening to \(mic), not to \(c.audio.micName). If Discord’s menu shows the right microphone, it is stuck and only reopening it helps.").font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Reopen Discord") { SystemActions.reopenDiscord() }.buttonStyle(.borderedProminent).tint(.theme(Theme.accent)).help("If you are in a call, you leave it and have to join again.")
            Button("Don’t Warn") { c.config.settings.warnDiscordMic = false }.help("You can turn the warning back on in Settings.")
        }.padding(12).background(.theme(Theme.card), in: RoundedRectangle(cornerRadius: 10))
    }
    private var sidebar: some View {
        List(selection: $picked) {
            ForEach(palette, id: \.0) { group in
                Section {
                    ForEach(group.1) { e in
                        PaletteRow(entry: e, picked: picked == e.id)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityAction { use(e.item) }
                            .onTapGesture { use(e.item) }
                            .draggable(e.item.json) { Label(e.name, systemImage: e.symbol).padding(8).background(.regularMaterial, in: Capsule()) }
                            .help("Click to use it on the selected item, or drag it to the screen")
                    }
                } header: { Text(group.0).foregroundStyle(.theme(Theme.soft)) }
            }
        }.listStyle(.sidebar).scrollContentBackground(.hidden).background(.theme(Theme.side)).focused($focus, equals: .palette)
            .onKeyPress(.return) {
                guard let e = palette.flatMap(\.1).first(where: { $0.id == picked }) else { return .ignored }
                use(e.item); return .handled
            }
    }
    private var brightness: some View {
        HStack(spacing: 10) {
            Text("Screen brightness").foregroundStyle(.theme(Theme.soft))
            Image(systemName: "sun.min.fill").foregroundStyle(.theme(Theme.soft)).accessibilityHidden(true)
            Slider(value: Binding(get: { Double(c.config.settings.brightness) }, set: { c.config.settings.brightness = Int($0.rounded()) }), in: 1...100) { Text("Screen brightness") }.labelsHidden().tint(.theme(Theme.ink)).frame(width: 220)
            Image(systemName: "sun.max.fill").foregroundStyle(.theme(Theme.soft)).accessibilityHidden(true)
            Text("\(c.config.settings.brightness)%").monospacedDigit().foregroundStyle(.theme(Theme.soft)).frame(width: 42, alignment: .trailing)
        }.font(.callout).padding(.top, 6).help("Saved, and applied whenever the app or the device starts")
    }
    private var pages: some View {
        HStack(spacing: 8) {
            ForEach(Array(c.profile.pages.enumerated()), id: \.element.id) { i, p in
                Button { c.pageIndex = i } label: {
                    Text(p.name).padding(.horizontal, 12).padding(.vertical, 5)
                        .foregroundStyle(.theme(i == c.pageIndex ? Theme.onAccent : Theme.ink))
                        .background(.theme(i == c.pageIndex ? Theme.accent : Theme.pill), in: Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(i == c.pageIndex ? .isSelected : [])
            }
            Button { c.addPage() } label: { Image(systemName: "plus") }.help("New page").accessibilityLabel("New page")
            if c.profile.pages.count > 1 { Button { confirmPage = true } label: { Image(systemName: "trash") }.help("Delete page").accessibilityLabel("Delete page") }
        }
    }
    /// Click or Return in the palette.
    private func use(_ item: PaletteItem) {
        if let s = item.place(selected: slot, on: c.page) { assign(item, s) } else { NSSound.beep() }
    }
    private func assign(_ item: PaletteItem, _ s: Slot) {
        switch (item, s) {
        case (.dial(let t), .dial(let i)): c.editPage { $0.dials[i].target = t; $0.dials[i].label = ""; $0.dials[i].iconPath = nil }; slot = s
        case (.button(let a), .button(let i)): c.editPage { $0.buttons[i] = PadButton(action: a) }; slot = s
        default: NSSound.beep()
        }
    }
}

private struct PaletteRow: View {
    let entry: PaletteEntry, picked: Bool
    @Environment(\.controlActiveState) private var active
    var body: some View {
        let onAccent = picked && active == .key   // in the background, macOS paints the picked row gray
        HStack(spacing: 8) {
            Image(systemName: entry.symbol).foregroundStyle(.theme(onAccent ? Theme.onAccent : Theme.soft)).frame(width: 24)
            Text(entry.name).foregroundStyle(.theme(onAccent ? Theme.onAccent : Theme.ink))
        }
    }
}

/// A replica of the device's screen: clickable, and accepts dragged items. The arrow keys move the selection.
struct PanelView: View {
    @EnvironmentObject var c: Controller
    @Binding var slot: Slot
    let showFocus: Bool
    let assign: (PaletteItem, Slot) -> Void
    @Environment(\.controlActiveState) private var active
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) { ForEach(0..<4, id: \.self) { dial($0) } }.frame(height: 220)
            // With a custom background color the line in the middle disappears, as on the device.
            LinearGradient(colors: c.page.dials.map(\.color.color), startPoint: .leading, endPoint: .trailing).frame(height: 4)
                .opacity(c.profile.useBackgroundColor && c.profile.backgroundImage == nil ? 0 : 1)
            HStack(spacing: 0) { ForEach(0..<4, id: \.self) { button($0) } }.frame(height: 78)
        }
        .foregroundStyle(.white)
        .background { background }
        .environment(\.colorScheme, .dark)   // like the device, whatever the Mac uses
        .clipShape(RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).stroke(.secondary.opacity(0.4)))
        .frame(maxWidth: 580)
        .focusable().focusEffectDisabled().onMoveCommand { slot = slot.moved($0) }
    }
    @ViewBuilder private var background: some View {
        if let p = c.profile.backgroundImage, let i = NSImage(contentsOfFile: p) { Image(nsImage: i).resizable().scaledToFill() }
        else if c.profile.useBackgroundColor { c.profile.backgroundColor.color } else { Color(white: 0.11) }
    }
    private func cell<V: View>(_ s: Slot, _ name: String, _ value: String, @ViewBuilder _ v: () -> V) -> some View {
        v().frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
            .background(slot == s ? Color.white.opacity(0.14) : .clear)
            .overlay { if showFocus, active == .key, slot == s { RoundedRectangle(cornerRadius: 8).strokeBorder(.theme(Theme.accent), lineWidth: 3).padding(3) } }
            .onTapGesture { slot = s }
            .dropDestination(for: String.self) { items, _ in guard let i = items.first.flatMap(PaletteItem.init(json:)) else { return false }; assign(i, s); return true }
            .accessibilityElement(children: .ignore).accessibilityLabel(name).accessibilityValue(value)
            .accessibilityAddTraits(slot == s ? [.isButton, .isSelected] : .isButton).accessibilityAction { slot = s }
    }
    private func dial(_ i: Int) -> some View {
        let d = c.page.dials[i], s = c.state(i)
        let level = d.target == .none ? "" : s.muted ? "Muted" : s.available ? c.volumeText(i) : "unavailable"
        return cell(.dial(i), "Knob \(i + 1): \(c.dialLabel(i))", level) {
            VStack(spacing: 6) {
                icon(c.dialImage(i), s.muted ? (d.target == .microphone ? "mic.slash.fill" : "speaker.slash.fill") : d.target.symbol).opacity(d.target == .none ? 0.35 : 1)
                    .modifier(SpeakingTint(meters: c.meters, on: d.target == .microphone && !s.muted))
                Text(d.target == .none ? "Knob \(i + 1)" : c.dialLabel(i)).font(.caption.bold()).lineLimit(1).opacity(d.target == .none ? 0.4 : 1)
                GeometryReader { g in
                    HStack(alignment: .bottom, spacing: 5) {
                        ZStack(alignment: .bottom) {
                            Capsule().fill(.white.opacity(0.15))
                            LevelBar(meters: c.meters, index: i, color: d.color.color, height: g.size.height)
                        }.frame(width: 16)
                        Rectangle().fill(s.muted ? .gray : .white).frame(width: 3, height: max(2, g.size.height * s.volume))
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
                Text(level.isEmpty ? " " : level).font(.caption2.monospacedDigit()).foregroundStyle(s.muted ? .red : .secondary)
            }.padding(.vertical, 12)
        }
    }
    private func button(_ i: Int) -> some View {
        let b = c.page.buttons[i], on = c.isActive(b.action)
        return cell(.button(i), "Button \(i + 1): \(c.buttonLabel(i))", on ? "On" : "") {
            VStack(spacing: 5) {
                icon(c.buttonImage(i), b.action.symbol).foregroundStyle(on ? .red : .white)
                if c.config.settings.showButtonLabels { Text(b.action == .none ? "Button \(i + 1)" : c.buttonLabel(i)).font(.caption.bold()).lineLimit(1) }
            }.opacity(b.action == .none ? 0.4 : 1)
        }
    }
    @ViewBuilder private func icon(_ img: NSImage?, _ symbol: String) -> some View {
        if let img { Image(nsImage: img).resizable().scaledToFit().frame(width: 30, height: 30) }
        else { Image(systemName: symbol).font(.system(size: 21)).frame(width: 30, height: 30) }
    }
}

private struct LevelBar: View {
    @ObservedObject var meters: Meters
    let index: Int, color: Color, height: CGFloat
    var body: some View { Capsule().fill(color).frame(height: height * meters.levels[index]) }
}

/// Turns the icon green while the microphone picks up your voice.
struct SpeakingTint: ViewModifier {
    @ObservedObject var meters: Meters
    let on: Bool
    func body(content: Content) -> some View { content.foregroundStyle(on && meters.speaking ? .green : .white) }
}

struct Inspector: View {
    @EnvironmentObject var c: Controller
    let slot: Slot
    var body: some View {
        Form {
            switch slot {
            case .dial(let i): dial(i)
            case .button(let i): button(i)
            }
            Section("Page") { TextField("Name", text: Binding(get: { c.page.name }, set: { v in c.editPage { $0.name = v } })).accessibilityLabel("Page name") }
            Section("Profile") {
                TextField("Name", text: Binding(get: { c.profile.name }, set: { v in c.editProfile { $0.name = v } })).accessibilityLabel("Profile name")
                Toggle("Background color", isOn: Binding(get: { c.profile.useBackgroundColor }, set: { v in c.editProfile { $0.useBackgroundColor = v } }))
                if c.profile.useBackgroundColor { ColorPicker("Color", selection: Binding(get: { c.profile.backgroundColor.color }, set: { v in c.editProfile { $0.backgroundColor = RGB(v) } }), supportsOpacity: false) }
                file("Background image", c.profile.backgroundImage) { v in c.editProfile { $0.backgroundImage = v } }
            }
        }.themedForm()
    }
    @ViewBuilder private func dial(_ i: Int) -> some View {
        let d = c.page.dials[i]
        Section("Knob \(i + 1)") {
            LabeledContent("Controls", value: d.target.title)
            switch d.target {
            case .apps(let chosen): appPicker(i, chosen)
            case .crossfade(let a, let b):
                appSlot("Left", a, not: b) { v in c.editPage { $0.dials[i].target = .crossfade(v, b) } }
                appSlot("Right", b, not: a) { v in c.editPage { $0.dials[i].target = .crossfade(a, v) } }
                Text("In the middle both play at the same level. Turn left to lower the second app, right to lower the first. Press the knob to go back to the middle.").font(.caption).foregroundStyle(.theme(Theme.soft))
            case .obs(let n):
                Picker("Source", selection: Binding(get: { n }, set: { v in c.editPage { $0.dials[i].target = .obs(v) } })) {
                    Text("Choose…").tag(""); ForEach(options(c.obs.inputs, n), id: \.self) { Text($0).tag($0) }
                }
                obsHint
            case .microphone:
                LabeledContent("Microphone", value: c.audio.micName)
                Button("Use Current Level as 100%") { c.audio.useCurrentMicAsFull() }
                    .help("100% is the microphone’s standard volume, with no boost. To change it, adjust the microphone in System Settings > Sound > Input and click here.")
                if c.audio.micAccess == .denied || c.audio.micAccess == .restricted {
                    Text("To make the bar rise when you speak, allow Stream 100 to use the microphone in System Settings.").font(.caption).foregroundStyle(.theme(Theme.soft))
                    Button("Open Settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!) }
                } else {
                    Text(!c.audio.micActive ? "This is the Mac’s main microphone. The bar moves while an app is using a microphone." : "This is the Mac’s main microphone. When you speak, the bar rises and the icon turns green.").font(.caption).foregroundStyle(.theme(Theme.soft))
                    if c.audio.micBluetooth { Text("This is a Bluetooth microphone. While any app listens to it, the headset switches to call mode and everything sounds worse. To avoid that, turn on “Never use a Bluetooth microphone” in Settings, or choose another one in System Settings > Sound > Input.").font(.caption).foregroundStyle(.theme(Theme.soft)) }
                }
            case .system where !c.audio.systemAdjustable: Text("macOS can’t change the volume of the current output (common with monitors).").font(.caption).foregroundStyle(.theme(Theme.soft))
            default: EmptyView()
            }
            if d.target != .none {
                let s = c.state(i), fader = if case .crossfade = d.target { true } else { false }
                Slider(value: Binding(get: { s.volume }, set: { c.setVolume(i, $0) })) { Text(fader ? "Balance" : "Volume") }.tint(.theme(Theme.ink)).disabled(!s.available)
                if fader { Button("Back to the Middle") { c.toggleMute(i) }.disabled(!s.available) }
                else { Toggle("Mute", isOn: Binding(get: { s.muted }, set: { _ in c.toggleMute(i) })).disabled(!s.available) }
                TextField("Name on screen", text: Binding(get: { d.label }, set: { v in c.editPage { $0.dials[i].label = v } }), prompt: Text(c.dialLabel(i)))
                ColorPicker("Bar color", selection: Binding(get: { d.color.color }, set: { v in c.editPage { $0.dials[i].color = RGB(v) } }), supportsOpacity: false)
                file("Icon", d.iconPath) { v in c.editPage { $0.dials[i].iconPath = v } }
                Button(role: .destructive) { c.editPage { $0.dials[i].target = .none; $0.dials[i].label = ""; $0.dials[i].iconPath = nil } } label: { Text("Clear Knob").foregroundStyle(.theme(Theme.danger)) }.buttonStyle(.borderless)
            }
        }
    }
    @ViewBuilder private func appPicker(_ i: Int, _ chosen: [AppRef]) -> some View {
        ForEach(chosen, id: \.self) { a in
            HStack {
                if let img = Controller.appIcon(a.bundleID) { Image(nsImage: img).resizable().frame(width: 18, height: 18) }
                Text(a.name); Spacer()
                Button { c.editPage { $0.dials[i].target = .apps(chosen.filter { $0 != a }) } } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).accessibilityLabel("Remove \(a.name)")
            }
        }
        Menu("Add App") {
            ForEach(c.audio.apps.filter { a in a.regular && !chosen.contains { $0.bundleID == a.id } }) { a in
                Button(a.playing ? "\(a.name) (playing)" : a.name) { c.editPage { $0.dials[i].target = .apps(chosen + [AppRef(bundleID: a.id, name: a.name)]) } }
            }
            Divider()
            Button("Choose from Applications…") {
                pick([.application], URL(fileURLWithPath: "/Applications")) { u in
                    guard let id = Bundle(url: u)?.bundleIdentifier, !chosen.contains(where: { $0.bundleID == id }) else { return }
                    let n = FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "")
                    c.editPage { $0.dials[i].target = .apps(chosen + [AppRef(bundleID: id, name: n)]) }
                }
            }
        }
    }
    /// One side of the crossfader.
    private func appSlot(_ title: String, _ chosen: AppRef?, not other: AppRef?, _ set: @escaping (AppRef?) -> Void) -> some View {
        LabeledContent(title) {
            Menu(chosen?.name ?? "Choose…") {
                ForEach(c.audio.apps.filter { $0.regular && $0.id != other?.bundleID }) { a in
                    Button(a.playing ? "\(a.name) (playing)" : a.name) { set(AppRef(bundleID: a.id, name: a.name)) }
                }
                Divider()
                Button("Choose from Applications…") {
                    pick([.application], URL(fileURLWithPath: "/Applications")) { u in
                        guard let id = Bundle(url: u)?.bundleIdentifier, id != other?.bundleID else { return }
                        set(AppRef(bundleID: id, name: FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "")))
                    }
                }
            }.accessibilityLabel("\(title): \(chosen?.name ?? "Choose…")")
        }
    }
    @ViewBuilder private func button(_ i: Int) -> some View {
        let b = c.page.buttons[i]
        let set = { (a: ButtonAction) in c.editPage { $0.buttons[i].action = a } }
        Section("Button \(i + 1)") {
            LabeledContent("Action", value: b.action.title)
            switch b.action {
            case .muteDial(let n): channel(n) { set(.muteDial($0)) }
            case .solo(let n): channel(n) { set(.solo($0)) }; Text("Silences the other controlled apps until you press it again.").font(.caption).foregroundStyle(.theme(Theme.soft))
            case .muteDiscord:
                if DiscordMute.allowed { Text("Presses Discord’s own mute button, even in the background.").font(.caption).foregroundStyle(.theme(Theme.soft)) }
                else {
                    Text("Without the Accessibility permission, the button mutes the microphone for the whole Mac.").font(.caption).foregroundStyle(.theme(Theme.soft))
                    Button("Allow in Accessibility…") { SystemActions.askToType() }
                }
            case .goToPage(let id): Picker("Page", selection: Binding(get: { id }, set: { set(.goToPage($0)) })) { Text("Choose…").tag(UUID?.none); ForEach(c.profile.pages) { Text($0.name).tag(Optional($0.id)) } }
            case .switchProfile(let id): Picker("Profile", selection: Binding(get: { id }, set: { set(.switchProfile($0)) })) { Text("Choose…").tag(UUID?.none); ForEach(c.config.profiles) { Text($0.name).tag(Optional($0.id)) } }
            case .hotkey(let h):
                HotkeyField(hotkey: h) { set(.hotkey($0)) }
                if !SystemActions.canType { Button("Allow in Accessibility…") { SystemActions.askToType() } }
            case .launch(let p): file("Open", p.isEmpty ? nil : p, types: [.item, .application], from: URL(fileURLWithPath: "/Applications")) { set(.launch($0 ?? "")) }
            case .url(let u): TextField("Address", text: Binding(get: { u }, set: { set(.url($0)) }), prompt: Text("https://…"))
            case .spotify(let a):
                if case .play(let link) = a {
                    TextField("Link", text: Binding(get: { link }, set: { set(.spotify(.play($0))) }), prompt: Text("https://open.spotify.com/playlist/…"))
                    Text("In Spotify, use Share > Copy link.").font(.caption).foregroundStyle(.theme(link.isEmpty || SpotifyControl.uri(link) != nil ? Theme.soft : Theme.danger))
                }
                if !SpotifyControl.installed { Text("The Spotify app is not installed on this Mac.").font(.caption).foregroundStyle(.theme(Theme.soft)) }
                else if c.spotify.denied {
                    Text("macOS is not letting Stream 100 control Spotify.").font(.caption).foregroundStyle(.theme(Theme.soft))
                    Button("Open Settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!) }
                } else { Text("Works in the background with the Spotify app on this Mac. macOS asks for permission the first time.").font(.caption).foregroundStyle(.theme(Theme.soft)) }
            case .obs(.scene(let s)): Picker("Scene", selection: Binding(get: { s }, set: { set(.obs(.scene($0))) })) { Text("Choose…").tag(""); ForEach(options(c.obs.scenes, s), id: \.self) { Text($0).tag($0) } }; obsHint
            case .obs(.toggleMute(let s)): Picker("Source", selection: Binding(get: { s }, set: { set(.obs(.toggleMute($0))) })) { Text("Choose…").tag(""); ForEach(options(c.obs.inputs, s), id: \.self) { Text($0).tag($0) } }; obsHint
            case .obs: obsHint
            default: EmptyView()
            }
            if b.action != .none {
                if c.config.settings.showButtonLabels { TextField("Name on screen", text: Binding(get: { b.label }, set: { v in c.editPage { $0.buttons[i].label = v } }), prompt: Text(c.buttonLabel(i))) }
                file("Icon", b.iconPath) { v in c.editPage { $0.buttons[i].iconPath = v } }
                Button(role: .destructive) { c.editPage { $0.buttons[i] = PadButton() } } label: { Text("Clear Button").foregroundStyle(.theme(Theme.danger)) }.buttonStyle(.borderless)
            }
        }
    }
    @ViewBuilder private var obsHint: some View { if !c.obs.connected { Text("Connect OBS in Settings → OBS.").font(.caption).foregroundStyle(.theme(Theme.soft)) } }
    private func options(_ all: [String], _ current: String) -> [String] { current.isEmpty || all.contains(current) ? all : all + [current] }
    private func channel(_ n: Int, _ set: @escaping (Int) -> Void) -> some View {
        Picker("Channel", selection: Binding(get: { n }, set: set)) { ForEach(0..<4, id: \.self) { Text("\($0 + 1): \(c.dialLabel($0))").tag($0) } }
    }
    private func file(_ title: String, _ path: String?, types: [UTType] = [.image], from: URL? = nil, _ set: @escaping (String?) -> Void) -> some View {
        LabeledContent(title) {
            HStack {
                let name = path.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "Choose…"
                Button(name) { pick(types, from) { set($0.path) } }.lineLimit(1).accessibilityLabel("\(title): \(name)")
                if path != nil { Button { set(nil) } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).accessibilityLabel("Remove \(title)") }
            }
        }
    }
    private func pick(_ types: [UTType], _ from: URL?, _ done: (URL) -> Void) {
        let p = NSOpenPanel(); p.allowedContentTypes = types; p.directoryURL = from
        if p.runModal() == .OK, let u = p.url { done(u) }
    }
}

/// Records the next key combination pressed.
struct HotkeyField: View {
    let hotkey: Hotkey, set: (Hotkey) -> Void
    @State private var monitor: Any?
    var body: some View {
        LabeledContent("Shortcut") { Button(monitor != nil ? "Press the keys…" : hotkey.label.isEmpty ? "Record Shortcut" : hotkey.label) { monitor == nil ? record() : stop() } }.onDisappear(perform: stop)
    }
    private func record() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let f = e.modifierFlags.intersection([.command, .option, .control, .shift])
            let names: [UInt16: String] = [36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 123: "←", 124: "→", 125: "↓", 126: "↑"]
            let special = e.specialKey.map { (0xF704...0xF726).contains($0.rawValue) ? "F\($0.rawValue - 0xF703)" : nil } ?? nil
            let key = names[e.keyCode] ?? special ?? e.charactersIgnoringModifiers?.uppercased() ?? "?"
            let mods = (f.contains(.control) ? "⌃" : "") + (f.contains(.option) ? "⌥" : "") + (f.contains(.shift) ? "⇧" : "") + (f.contains(.command) ? "⌘" : "")
            set(Hotkey(keyCode: e.keyCode, flags: UInt64(f.rawValue), label: mods + key)); stop()
            return nil
        }
    }
    private func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
}
