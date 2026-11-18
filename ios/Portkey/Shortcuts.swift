import SwiftUI

/// One button on the shortcut bar / panel: a Mac key with modifiers, or the app switcher.
struct ShortcutDef: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var name: String          // full name (settings, accessibility)
    var caption: String       // short label under the icon (half-fold bar)
    var symbol: String        // SF Symbol
    var key: UInt16           // Mac virtual key code
    var flags: UInt32         // CGEventFlags modifier bits
    var special: String? = nil   // "appSwitcher"

    var keysLabel: String {
        if special == "appSwitcher" { return "⌘Tab" }
        var s = ""
        if flags & 0x40000 != 0 { s += "⌃" }
        if flags & 0x80000 != 0 { s += "⌥" }
        if flags & 0x20000 != 0 { s += "⇧" }
        if flags & 0x100000 != 0 { s += "⌘" }
        return s + (ShortcutKeys.name(forMacKey: key) ?? "?")
    }

    static let builtIn: [ShortcutDef] = [
        .init(id: "spotlight", name: "Spotlight", caption: "Spotlight", symbol: "magnifyingglass", key: 49, flags: 0x100000),
        .init(id: "appSwitcher", name: "App switcher", caption: "Apps", symbol: "square.stack", key: 48, flags: 0x100000, special: "appSwitcher"),
        .init(id: "mission", name: "Mission Control", caption: "Mission", symbol: "rectangle.3.group", key: 126, flags: 0x40000),
        .init(id: "prevSpace", name: "Previous Space", caption: "Space", symbol: "chevron.left.2", key: 123, flags: 0x40000),
        .init(id: "nextSpace", name: "Next Space", caption: "Space", symbol: "chevron.right.2", key: 124, flags: 0x40000),
        .init(id: "copy", name: "Copy", caption: "Copy", symbol: "doc.on.doc", key: 8, flags: 0x100000),
        .init(id: "paste", name: "Paste", caption: "Paste", symbol: "doc.on.clipboard", key: 9, flags: 0x100000),
        .init(id: "undo", name: "Undo", caption: "Undo", symbol: "arrow.uturn.backward", key: 6, flags: 0x100000),
        .init(id: "lock", name: "Lock screen", caption: "Lock", symbol: "lock", key: 12, flags: 0x140000),
        // extras, off by default
        .init(id: "showDesktop", name: "Show Desktop", caption: "Desktop", symbol: "menubar.dock.rectangle", key: 103, flags: 0),
        .init(id: "screenshot", name: "Screenshot area", caption: "Shot", symbol: "camera.viewfinder", key: 21, flags: 0x120000),
        .init(id: "closeWindow", name: "Close window", caption: "Close", symbol: "xmark.square", key: 13, flags: 0x100000),
        .init(id: "quitApp", name: "Quit app", caption: "Quit", symbol: "power", key: 12, flags: 0x100000),
        .init(id: "find", name: "Find", caption: "Find", symbol: "text.magnifyingglass", key: 3, flags: 0x100000),
        .init(id: "newTab", name: "New tab", caption: "New tab", symbol: "plus.square.on.square", key: 17, flags: 0x100000),
        .init(id: "emoji", name: "Emoji & Symbols", caption: "Emoji", symbol: "face.smiling", key: 49, flags: 0x140000),
    ]
    static let defaultIDs = ["spotlight", "appSwitcher", "mission", "prevSpace", "nextSpace", "copy", "paste", "undo", "lock"]
}

/// Keys a custom shortcut can use, with their Mac key codes (US layout).
enum ShortcutKeys {
    struct Option: Hashable { let name: String; let mac: UInt16 }
    static let all: [Option] = {
        var out: [(String, UInt16)] = []
        let letters: [UInt16] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
        for (i, c) in "ABCDEFGHIJKLMNOPQRSTUVWXYZ".enumerated() { out.append((String(c), letters[i])) }
        for (i, c) in "1234567890".enumerated() { out.append((String(c), [18, 19, 20, 21, 23, 22, 26, 28, 25, 29][i])) }
        out += [("Space", 49), ("Return", 36), ("Tab", 48), ("Esc", 53), ("Delete", 51), ("←", 123), ("→", 124), ("↑", 126), ("↓", 125),
                ("-", 27), ("=", 24), ("[", 33), ("]", 30), (";", 41), ("'", 39), (",", 43), (".", 47), ("/", 44), ("`", 50)]
        for (i, k) in [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111].enumerated() { out.append(("F\(i + 1)", UInt16(k))) }
        return out.map { Option(name: $0.0, mac: $0.1) }
    }()
    static func name(forMacKey k: UInt16) -> String? { all.first { $0.mac == k }?.name }
}

/// Settings › Shortcut bar: where it shows, which shortcuts and in what order, plus your own key combinations.
struct ShortcutSettingsView: View {
    @EnvironmentObject var store: Store
    @State private var adding = false

    private var available: [ShortcutDef] {
        (ShortcutDef.builtIn + store.customShortcuts).filter { d in !store.shortcutIDs.contains(d.id) }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Bar above the touchpad (half-folded)", isOn: $store.shortcutBarHalfFold)
                Toggle("Floating panel (swipe up the handle)", isOn: $store.shortcutPanel)
            } header: { Text("Show") } footer: {
                Text("The floating panel also lists the front Mac app's own menu commands above these.")
            }
            Section {
                ForEach(store.shortcutIDs, id: \.self) { id in
                    if let d = store.shortcut(id) { row(d) }
                }
                .onMove { store.shortcutIDs.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { store.shortcutIDs.remove(atOffsets: $0) }
            } header: { Text("In the bar · drag to reorder") }
            Section("More shortcuts") {
                ForEach(available) { d in
                    Button { store.shortcutIDs.append(d.id) } label: {
                        HStack { Image(systemName: "plus.circle.fill").foregroundStyle(.green); row(d) }
                    }
                    .foregroundStyle(.primary)
                }
                Button { adding = true } label: { Label("Add a key combination…", systemImage: "command") }
            }
            if !store.customShortcuts.isEmpty {
                Section("Your key combinations") {
                    ForEach(store.customShortcuts) { d in row(d) }
                        .onDelete { idx in
                            let gone = idx.map { store.customShortcuts[$0].id }
                            store.customShortcuts.remove(atOffsets: idx)
                            store.shortcutIDs.removeAll { gone.contains($0) }
                        }
                }
            }
            Section { Button("Reset to defaults", role: .destructive) { store.shortcutIDs = ShortcutDef.defaultIDs } }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Shortcut bar").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $adding) { CustomShortcutEditor { store.customShortcuts.append($0); store.shortcutIDs.append($0.id) } }
    }

    private func row(_ d: ShortcutDef) -> some View {
        HStack(spacing: 12) {
            Image(systemName: d.symbol).frame(width: 24).foregroundStyle(.tint)
            Text(d.name)
            Spacer()
            Text(d.keysLabel).foregroundStyle(.secondary).monospaced()
        }
    }
}

struct CustomShortcutEditor: View {
    var onSave: (ShortcutDef) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var key: UInt16 = 0
    @State private var cmd = true
    @State private var opt = false
    @State private var ctrl = false
    @State private var shift = false

    private var flags: UInt32 { (cmd ? 0x100000 : 0) | (opt ? 0x80000 : 0) | (ctrl ? 0x40000 : 0) | (shift ? 0x20000 : 0) }
    private var preview: ShortcutDef {
        ShortcutDef(id: "custom-" + UUID().uuidString, name: name.isEmpty ? "Shortcut" : name,
                    caption: String((name.isEmpty ? "Key" : name).prefix(8)), symbol: "command", key: key, flags: flags)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Name (e.g. Toggle sidebar)", text: $name) }
                Section("Keys") {
                    Toggle("⌘ Command", isOn: $cmd)
                    Toggle("⌥ Option", isOn: $opt)
                    Toggle("⌃ Control", isOn: $ctrl)
                    Toggle("⇧ Shift", isOn: $shift)
                    Picker("Key", selection: $key) {
                        ForEach(ShortcutKeys.all, id: \.mac) { Text($0.name).tag($0.mac) }
                    }
                }
                Section { HStack { Text("Sends"); Spacer(); Text(preview.keysLabel).monospaced().foregroundStyle(.secondary) } }
            }
            .navigationTitle("Key combination").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Add") { onSave(preview); dismiss() }.disabled(name.isEmpty) }
            }
        }
    }
}
