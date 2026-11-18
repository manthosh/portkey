import SwiftUI
import AVFoundation
import PortkeyProtocol

@main
struct PortkeyApp: App {
    @StateObject private var store = Store()
    var body: some Scene {
        WindowGroup { RootView().environmentObject(store).preferredColorScheme(nil) }
    }
}

struct RootView: View {
    @EnvironmentObject var store: Store
    @State private var session: SessionController?
    @State private var showAdd = false
    @State private var showSettings = false

    var body: some View {
        if let session {
            SessionView(session: session, onClose: { self.session = nil },
                        onReconnect: { let m = session.mac, t = session.startWithTouchControls; self.session = nil
                                       DispatchQueue.main.async { connect(m, touch: t) } })
                .persistentSystemOverlays(.hidden).statusBarHidden()
        } else {
            NavigationStack {
                MacsList(onConnect: { connect($0, touch: $1) }, showAdd: $showAdd, showSettings: $showSettings)
            }
            .sheet(isPresented: $showAdd) { AddMacView { mac, code in showAdd = false; connect(mac, code: code) } }
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
    }

    private func connect(_ mac: SavedMac, code: String? = nil, touch: Bool = false) {
        let s = SessionController(mac: mac, store: store, pairingCode: code, touchControls: touch)
        session = s
        s.connect()
    }
}

// MARK: - Macs

struct MacsList: View {
    @EnvironmentObject var store: Store
    var onConnect: (SavedMac, Bool) -> Void      // (mac, start with touch controls)
    @Binding var showAdd: Bool
    @Binding var showSettings: Bool

    var body: some View {
        List {
            Section {
                ForEach(store.macs) { mac in
                    Button { onConnect(mac, store.touchControls) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "laptopcomputer").font(.title3).foregroundStyle(.white)
                                .frame(width: 40, height: 40).background(.indigo, in: RoundedRectangle(cornerRadius: 10))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mac.name).foregroundStyle(.primary)
                                Text(mac.host + (mac.lastConnected.map { " · " + $0.formatted(.relative(presentation: .named)) } ?? ""))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                    .swipeActions { Button("Remove", role: .destructive) { store.remove(mac) } }
                }
            } footer: {
                Text(store.macs.isEmpty ? "Add your Mac with the + button. Portkey Host must be running on it, and Tailscale on both."
                                        : "Tap to connect. Swipe left to remove.")
            }
            Section {
                Toggle(isOn: $store.touchControls) {
                    Label("Touch controls", systemImage: "hand.tap")
                }
            } footer: {
                Text("For when the keyboard isn't with you: the screen works as a trackpad, with an on-screen keyboard from the controls bar.")
            }
        }
        .navigationTitle("Macs")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }.accessibilityLabel("Settings") }
            ToolbarItem(placement: .topBarTrailing) { Button { showAdd = true } label: { Image(systemName: "plus") }.accessibilityLabel("Add Mac") }
        }
    }
}

struct AddMacView: View {
    var onPair: (SavedMac, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var code = ""
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Tailscale name or 100.x.y.z", text: $host).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: { Text("Mac address") }
                Section {
                    TextField("6-digit code", text: $code).keyboardType(.numberPad).font(.title2.monospacedDigit())
                } header: { Text("Pairing code") } footer: {
                    Text("On the Mac, click the Portkey icon in the menu bar to see the code. You only pair once.")
                }
            }
            .navigationTitle("Add Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Pair") {
                        let h = host.trimmingCharacters(in: .whitespaces)
                        onPair(SavedMac(name: h, host: h), code.filter(\.isNumber))
                    }.disabled(host.isEmpty || code.filter(\.isNumber).count != 6)
                }
            }
        }
    }
}

// MARK: - session

struct SessionView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var session: SessionController
    var onClose: () -> Void
    var onReconnect: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var showControls = false
    @State private var showSettings = false
    // UIAccessibility.isAssistiveTouchRunning reads false on this phone even when it's on, so the touchpad hint
    // is shown only until a pointer is actually seen (remembered), and for at most 8 s per session
    @AppStorage("pointerSeen") private var pointerSeen = false
    @State private var touchMode = false
    @State private var softKeyboard = false
    @State private var split = false
    @State private var hintExpired = false
    @State private var note = ""

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            InputHost(session: session, videoSize: session.videoSize, touchMode: touchMode, softKeyboard: $softKeyboard, split: $split,
                      toggleControls: { withAnimation(.snappy) { showControls.toggle() } },
                      note: { n in note = n; DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if note == n { note = "" } } })
                .ignoresSafeArea()

            switch session.phase {
            case .connecting, .pairing:
                VStack(spacing: 14) {
                    ProgressView().tint(.white)
                    Text(session.phase == .pairing ? "Pairing with \(session.mac.host)…" : "Connecting to \(session.mac.name)…").foregroundStyle(.white)
                    Button("Cancel") { session.disconnect(); onClose() }.buttonStyle(.bordered).tint(.white)
                }
            case .ended(let why):
                VStack(spacing: 14) {
                    Image(systemName: "bolt.horizontal.circle").font(.largeTitle).foregroundStyle(.secondary)
                    Text(why).multilineTextAlignment(.center).foregroundStyle(.white).padding(.horizontal, 40)
                    HStack(spacing: 12) {
                        Button("Back to Macs") { onClose() }.buttonStyle(.bordered).tint(.white)
                        Button("Reconnect") { onReconnect() }.buttonStyle(.borderedProminent)
                    }
                }
            case .live:
                EmptyView()
            }

            VStack {
                if store.showStats, case .live = session.phase {
                    Text(session.stats).font(.caption2.monospaced()).foregroundStyle(.white)
                        .padding(6).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                        .allowsHitTesting(false)
                }
                if store.controlsTrigger == .handle, case .live = session.phase, !showControls {
                    Button { withAnimation(.snappy) { showControls = true } } label: {
                        Capsule().fill(.white.opacity(0.8)).frame(width: 36, height: 5).frame(width: 88, height: 22)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .accessibilityLabel("Show controls").focusable(false)
                }
                if !pointerSeen, !hintExpired, !touchMode, case .live = session.phase {
                    // On iPhone a touchpad/mouse only works through AssistiveTouch (iPadOS has native pointers)
                    Text("Touchpad not working? Turn on AssistiveTouch: Settings › Accessibility › Touch › AssistiveTouch. Tip: turn off its “Always Show Menu” to hide the floating button.")
                        .font(.callout).multilineTextAlignment(.center).padding(10).frame(maxWidth: 520)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12)).allowsHitTesting(false)
                }
                if !note.isEmpty {
                    Text(note).font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule()).allowsHitTesting(false)
                }
                Spacer()
                if split && !showControls && !softKeyboard {
                    Button { softKeyboard = true } label: {
                        Label("Keyboard", systemImage: "keyboard").font(.callout).padding(.horizontal, 16).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                    }.buttonStyle(.plain).foregroundStyle(.white).focusable(false)
                }
                if showControls { controlsBar.transition(.move(edge: .bottom).combined(with: .opacity)) }
            }
            .padding(.top, 6).padding(.bottom, 12)

            // full screen + touch controls: a small keyboard button in the corner (the half-fold layout has its own)
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .onChange(of: session.phase) { _, p in
            guard case .live = p else { return }
            markConnected()
            let hint: String? = ["longPress": "Click and hold for ½ s to show controls",
                                 "commandEscape": "Press ⌘ Esc to show controls"][store.controlsTrigger.rawValue]
            if let hint, !UserDefaults.standard.bool(forKey: "hintShown." + store.controlsTrigger.rawValue) {
                UserDefaults.standard.set(true, forKey: "hintShown." + store.controlsTrigger.rawValue)
                note = hint; DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if note == hint { note = "" } }
            }
        }
        .task { try? await Task.sleep(for: .seconds(8)); hintExpired = true }
        .onChange(of: split) { _, on in session.requestHalfFoldSize(on) }
        .onChange(of: session.reconnectRequested) { _, yes in if yes { onReconnect() } }
        .onAppear { if session.startWithTouchControls { touchMode = true } }
        // iOS may not close the socket when the app is suspended; hang up cleanly so the Mac restores its screen now
        .onChange(of: scenePhase) { _, p in
            if p == .background, session.phase != .ended("") { session.disconnect("Disconnected while Portkey was in the background.") }
        }
    }

    private var controlsBar: some View {
        HStack(spacing: 4) {
            barButton(touchMode ? "Touchpad" : "Touch", touchMode ? "rectangle.and.hand.point.up.left" : "hand.tap") {
                touchMode.toggle()
                if touchMode { flash("Touch mode: drag to move · tap to click · two fingers to scroll or right-click · three fingers to switch Spaces / Mission Control") }
            }
            barButton("Keyboard", "keyboard") { softKeyboard.toggle(); showControls = false }
            barButton("Stats", "chart.bar") { store.showStats.toggle() }
            barButton("Settings", "slider.horizontal.3") { showSettings = true; showControls = false }
            barButton("Hide", "chevron.down") { showControls = false }
            barButton("Disconnect", "xmark", tint: .red) { session.disconnect(); onClose() }
        }
        .padding(6)
        .background(.regularMaterial, in: Capsule())
        .shadow(radius: 10)
    }
    private func barButton(_ title: String, _ icon: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) { Image(systemName: icon).font(.title3); Text(title).font(.caption2) }
                .frame(minWidth: 64, minHeight: 44).foregroundStyle(tint)
        }
        .buttonStyle(.plain)
    }
    private func flash(_ s: String) { note = s; DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if note == s { note = "" } } }
    private func markConnected() {
        var m = session.mac; m.lastConnected = Date(); store.upsert(m)
    }
}

struct InputHost: UIViewRepresentable {
    @EnvironmentObject var store: Store
    let session: SessionController
    var videoSize: CGSize
    var touchMode: Bool
    @Binding var softKeyboard: Bool
    @Binding var split: Bool
    let toggleControls: () -> Void
    let note: (String) -> Void
    func makeUIView(context: Context) -> InputView {
        let v = InputView(layer: session.layer)
        v.onInput = { [weak session] e in session?.send(e) }
        v.onToggleControls = toggleControls
        v.onNote = note
        v.onPointerSeen = { UserDefaults.standard.set(true, forKey: "pointerSeen") }
        let sp = $split
        v.onSplitChange = { on in DispatchQueue.main.async { if sp.wrappedValue != on { withAnimation(.snappy) { sp.wrappedValue = on } } } }
        let kb = $softKeyboard
        v.onSoftKeyboardChange = { shown in if kb.wrappedValue != shown { kb.wrappedValue = shown } }
        v.videoSize = { [weak session] in session?.videoSize ?? .zero }
        v.dragStyle = { [weak session] in session?.dragStyle ?? (false, false) }
        v.onMenuPress = { [weak session] id in session?.pressMenu(id) }
        let s = store
        v.settings = { (s.scrollScale, s.momentum, s.spacesSwipe, s.optionTabSwitcher, s.controlsTrigger) }
        return v
    }
    func updateUIView(_ v: InputView, context: Context) {
        v.videoSizeChanged()                       // the Mac's picture size can change (half-fold resize)
        if v.touchMode != touchMode { v.touchMode = touchMode }
        if v.softKeyboardVisible != softKeyboard { v.showSoftKeyboard(softKeyboard) }
        if v.menu != session.menuShortcuts { v.menu = session.menuShortcuts }
        let sc = (store.activeShortcuts, store.shortcutBarHalfFold, store.shortcutPanel)
        if v.shortcuts != sc.0 || v.showHalfFoldBar != sc.1 || v.showPanel != sc.2 {
            v.shortcuts = sc.0; v.showHalfFoldBar = sc.1; v.showPanel = sc.2
        }
    }
}

// MARK: - settings

struct SettingsView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Smoothness", selection: $store.smoothness) { ForEach(Store.Smoothness.allCases) { Text($0.title).tag($0) } }
                } header: { Text("Video") } footer: {
                    Text("Smooth holds frames briefly (up to 100 ms) only while the network is bumpy, so motion stays even. On a clean link it adds nothing.")
                }
                Section("Touchpad") {
                    VStack(alignment: .leading) {
                        HStack { Text("Scroll speed"); Spacer(); Text(String(format: "%.2g×", store.scrollScale)).foregroundStyle(.secondary) }
                        Slider(value: $store.scrollScale, in: 0.25 ... 3, step: 0.25)
                    }
                    Toggle("Scroll momentum", isOn: $store.momentum)
                    Toggle("3-finger swipe switches Spaces", isOn: $store.spacesSwipe)
                }
                Section {
                    Toggle("⌥Tab and ⌥Space work as ⌘Tab and ⌘Space", isOn: $store.optionTabSwitcher)
                    Picker("Show controls with", selection: $store.controlsTrigger) { ForEach(Store.ControlsTrigger.allCases) { Text($0.title).tag($0) } }
                } header: { Text("Keyboard") } footer: {
                    Text("iOS keeps ⌘Tab and ⌘Space for itself, so ⌥Tab (Mac app switcher) and ⌥Space (Mac Spotlight) stand in for them. If keys like space or ⌘ don't reach the Mac, turn off Full Keyboard Access in Settings › Accessibility › Keyboards & Typing. The touchpad needs AssistiveTouch (Settings › Accessibility › Touch).")
                }
                Section {
                    NavigationLink("Shortcut bar") { ShortcutSettingsView() }
                } footer: { Text("Choose, reorder and add the shortcuts on the half-fold bar and the floating panel.") }
                Section { Toggle("Show stats", isOn: $store.showStats) }
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
