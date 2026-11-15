import SwiftUI
import ServiceManagement

/// Portkey Host lives in the menu bar, but opening it by hand shows its window (General / Permissions / Security).
/// Launched at login it stays quiet. Missing permissions are requested on launch, with the app active so the
/// system prompts appear on the current Space.
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var launchedAtLogin: Bool {
        guard let e = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return e.eventID == kAEOpenApplication && e.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
    func applicationDidFinishLaunching(_ n: Notification) {
        guard !Self.launchedAtLogin else { return }
        NSApp.activate(ignoringOtherApps: true)
        guard !Permissions.allGranted else { return }
        UserDefaults.standard.set("permissions", forKey: "settingsTab")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            NSApp.activate(ignoringOtherApps: true)
            if !Permissions.accessibility { InputInjector.requestTrust() }
            if !Permissions.screenRecording {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { NSApp.activate(ignoringOtherApps: true); _ = CGRequestScreenCaptureAccess() }
            }
        }
    }
    /// Opening the app while it runs brings the window back (SwiftUI reopens the Window scene).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true); return true
    }
    /// Screen Recording only takes effect after the app restarts.
    static func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }
}

@main
struct PortkeyHostApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var host = HostService()

    var body: some Scene {
        MenuBarExtra {
            MenuPopover().environmentObject(host).environmentObject(host.pairing)
        } label: {
            if case .error = host.status { Image(systemName: "exclamationmark.triangle") }
            else { Image("MenuBarGlyph").renderingMode(.template).opacity(host.status == .off ? 0.45 : 1) }
        }
        .menuBarExtraStyle(.window)

        Window("Portkey Host", id: "main") {
            SettingsView().environmentObject(host).environmentObject(host.pairing)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(AppDelegate.launchedAtLogin ? .suppressed : .presented)
    }
}

// MARK: - menu bar popover

struct MenuPopover: View {
    @EnvironmentObject var host: HostService
    @EnvironmentObject var pairing: PairingStore
    @Environment(\.openWindow) private var openWindow
    @State private var permissionsOK = Permissions.allGranted

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "rectangle.on.rectangle").font(.title3)
                Text("Portkey").font(.headline)
                Spacer()
                Toggle("", isOn: $host.allowConnections).toggleStyle(.switch).labelsHidden().help("Allow connections")
            }

            if !permissionsOK {
                Card(tint: .orange) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Permissions needed").fontWeight(.semibold)
                            Text("Screen Recording and Accessibility are required.").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Fix…") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
                    }
                }
            }

            Card {
                switch host.status {
                case .live(let name):
                    HStack(alignment: .top) {
                        Image(systemName: "iphone").foregroundStyle(.green).font(.title2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name).fontWeight(.semibold)
                            Text(host.stats).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(3)
                        }
                        Spacer()
                        Button("Disconnect", role: .destructive) { host.disconnect() }
                    }
                case .connecting(let peer):
                    Label("Connecting \(peer)…", systemImage: "ellipsis")
                case .listening:
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Waiting for a phone").fontWeight(.semibold)
                        Text(host.tailnetOnly ? "Listening on your tailnet, port \(host.port)" : "Listening on all networks, port \(host.port)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                case .off:
                    Text("Connections are off").foregroundStyle(.secondary)
                case .error(let e):
                    Text(e).foregroundStyle(.red)
                }
            }

            Text("PAIR A NEW PHONE").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Card {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pairing.code.prefix(3) + " " + pairing.code.suffix(3)).font(.system(size: 26, weight: .semibold, design: .monospaced))
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            let left = max(0, Int(pairing.codeExpires.timeIntervalSince(ctx.date)))
                            Text("Enter in the iPhone app · expires in \(left / 60):\(String(format: "%02d", left % 60))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("New code") { pairing.newCode() }.buttonStyle(.link)
                }
            }

            if !host.lastEvent.isEmpty, host.status == .listening {
                Text(host.lastEvent).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }

            Divider()
            Button("Settings…") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }.keyboardShortcut(",")
            Button("Quit Portkey Host") { host.disconnect(); NSApp.terminate(nil) }.keyboardShortcut("q")
        }
        .buttonStyle(.borderless)
        .padding(14)
        .frame(width: 340)
        .onAppear { permissionsOK = Permissions.allGranted }
    }
}

struct Card<Content: View>: View {
    var tint: Color? = nil
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9).fill(tint.map { $0.opacity(0.12) } ?? Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(tint.map { $0.opacity(0.4) } ?? Color.primary.opacity(0.08), lineWidth: 0.5))
    }
}

// MARK: - settings window

enum Permissions {
    static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }
    static var accessibility: Bool { InputInjector.isTrusted }
    static var allGranted: Bool { screenRecording && accessibility }
}

struct SettingsView: View {
    @AppStorage("settingsTab") private var tab = "general"
    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            PermissionSettings().tabItem { Label("Permissions", systemImage: "checkmark.shield") }.tag("permissions")
            SecuritySettings().tabItem { Label("Security", systemImage: "lock") }.tag("security")
        }
        .frame(width: 560, height: 400)
    }
}

struct GeneralSettings: View {
    @EnvironmentObject var host: HostService
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled
    var body: some View {
        Form {
            Section {
                Toggle("Allow connections", isOn: $host.allowConnections)
                Toggle("Open at login", isOn: $openAtLogin)
                    .onChange(of: openAtLogin) { _, on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                        catch { openAtLogin = SMAppService.mainApp.status == .enabled }
                    }
            }
            Section("While a phone is connected") {
                LabeledContent("Display", value: "Mirror — the Mac renders at the phone's size")
                Toggle("Turn off AWDL (AirDrop, Universal Control) for smoother video", isOn: $host.awdlOffDuringSession)
                if host.awdlOffDuringSession { HelperRow() }
                Text("The Mac stays awake during a session. The screen is restored when the phone disconnects.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Status and install/remove for the bundled `portkeyd` helper (needs an admin's one-time approval in System Settings).
struct HelperRow: View {
    @State private var status = AWDLControl.service.status
    @State private var running = AWDLControl.isInstalled
    @State private var error = ""
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Helper service")
                Text(caption).font(.caption).foregroundStyle(error.isEmpty ? Color.secondary : Color.red)
            }
            Spacer()
            switch status {
            case .enabled: Button("Remove") { act { try AWDLControl.unregister() } }
            case .requiresApproval: Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
            default: Button("Install") { act { try AWDLControl.register() } }
            }
        }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in refresh() }
    }
    private var caption: String {
        if !error.isEmpty { return error }
        switch status {
        case .enabled: return running ? "On. AWDL is switched off only while a phone is connected." : "Approved; starting…"
        case .requiresApproval: return "Approve “Portkey Host” under Login Items & Extensions › Allow in the Background."
        case .notFound: return "Not found in the app bundle."
        default: return "Not installed. Needs your approval once (admin password)."
        }
    }
    private func refresh() { status = AWDLControl.service.status; running = AWDLControl.isInstalled }
    private func act(_ f: () throws -> Void) {
        do { try f(); error = "" } catch { self.error = error.localizedDescription }
        refresh()
        if status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }
}

struct PermissionSettings: View {
    @State private var tick = 0
    var body: some View {
        Form {
            Section {
                row("Screen Recording", "To capture the screen and send it to the phone", Permissions.screenRecording) {
                    _ = CGRequestScreenCaptureAccess()
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
                row("Accessibility", "To move the cursor, click, scroll and type from the phone", Permissions.accessibility) {
                    InputInjector.requestTrust()
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Turned Screen Recording on but it still says Not allowed? macOS applies it after Portkey Host restarts.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Quit & Reopen Portkey Host") { AppDelegate.relaunch() }
                    Text("On macOS 27 Accessibility is listed as Device Control and Data Access. Permissions are tied to the app's signature (your local \"Portkey Local Signing\" certificate), so they survive rebuilds.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .id(tick)
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in tick += 1 }
    }
    private func row(_ title: String, _ sub: String, _ ok: Bool, fix: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading) { Text(title); Text(sub).font(.caption).foregroundStyle(.secondary) }
            Spacer()
            Label(ok ? "Allowed" : "Not allowed", systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(ok ? .green : .orange).labelStyle(.titleAndIcon)
            if !ok { Button("Open Settings", action: fix) }
        }
    }
}

struct SecuritySettings: View {
    @EnvironmentObject var host: HostService
    @EnvironmentObject var pairing: PairingStore
    var body: some View {
        Form {
            Section {
                Toggle("Only accept phones on my tailnet", isOn: $host.tailnetOnly)
                LabeledContent("Certificate fingerprint") {
                    Text(host.fingerprint.prefix(16) + "…").font(.caption.monospaced()).textSelection(.enabled)
                }
            } footer: {
                Text("Phones pair once with the 6-digit code from the menu bar, then use their own key. Traffic is encrypted with TLS.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Paired phones") {
                if pairing.devices.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                ForEach(pairing.devices) { d in
                    HStack {
                        Image(systemName: "iphone")
                        VStack(alignment: .leading) {
                            Text(d.name)
                            Text("Paired \(d.pairedAt.formatted(date: .abbreviated, time: .omitted))"
                                 + (d.lastSeen.map { " · last connected \($0.formatted(.relative(presentation: .named)))" } ?? ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove", role: .destructive) { pairing.remove(d) }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
