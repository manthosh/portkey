import AppKit
import ApplicationServices
import PortkeyProtocol

/// Reads the front app's menu bar through Accessibility and offers its keyboard-shortcut commands to the phone's
/// shortcut panel; a tap on the phone presses that menu item. Works for every app (unlike Touch Bar layouts).
final class MenuReader {
    var onUpdate: ((MenuShortcuts) -> Void)?
    private let queue = DispatchQueue(label: "portkey.menus", qos: .userInitiated)
    private var items: [Int: AXUIElement] = [:]          // queue only
    private var generation = 0                             // queue only
    private var observer: NSObjectProtocol?
    /// already on the panel's fixed row, or not useful from a phone
    private static let skip: Set<String> = ["Copy", "Paste", "Cut", "Undo", "Redo", "Select All", "Paste and Match Style",
        "Minimize", "Minimise", "Zoom", "Enter Full Screen", "Exit Full Screen", "Print…", "Page Setup…", "Show Fonts", "Show Colors",
        "Show Colours", "Emoji & Symbols", "Start Dictation…", "AutoFill"]
    private static let skipMenus: Set<String> = ["Window", "Help"]

    func start() {
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                                     object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        refresh()
    }
    func stop() { if let o = observer { NSWorkspace.shared.notificationCenter.removeObserver(o) }; observer = nil; onUpdate = nil }

    func refresh() {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        let pid = app.processIdentifier, name = app.localizedName ?? "App"
        queue.async { [weak self] in
            guard let self else { return }
            let found = Self.read(pid: pid)
            self.generation += 1
            self.items = Dictionary(uniqueKeysWithValues: found.enumerated().map { ($0.offset, $0.element.element) })
            let msg = MenuShortcuts(app: name, generation: self.generation,
                                    items: found.enumerated().map { MenuShortcut(id: $0.offset, title: $0.element.title, keys: $0.element.keys) })
            HostLog.write("menus: \(name), \(found.count) commands")
            DispatchQueue.main.async { self.onUpdate?(msg) }
        }
    }

    func press(_ p: MenuPress) {
        queue.async { [weak self] in
            guard let self, p.generation == self.generation, let el = self.items[p.id] else { return }
            AXUIElementPerformAction(el, kAXPressAction as CFString)
        }
    }

    private static func attr<T>(_ e: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    /// commands with a keyboard shortcut, in menu order (File, Edit, View, the app's own menus…), at most 16
    private static func read(pid: pid_t) -> [(element: AXUIElement, title: String, keys: String)] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let bar: AXUIElement = attr(app, kAXMenuBarAttribute),
              let menus: [AXUIElement] = attr(bar, kAXChildrenAttribute) else { return [] }
        var out: [(AXUIElement, String, String)] = []
        for (i, top) in menus.enumerated() where i >= 2 {                     // skip the Apple menu and the app menu
            let menuTitle: String = attr(top, kAXTitleAttribute) ?? ""
            if skipMenus.contains(menuTitle) { continue }
            guard let menu = (attr(top, kAXChildrenAttribute) as [AXUIElement]?)?.first,
                  let entries: [AXUIElement] = attr(menu, kAXChildrenAttribute) else { continue }
            for e in entries {
                guard let title: String = attr(e, kAXTitleAttribute), !title.isEmpty, !skip.contains(title),
                      let ch: String = attr(e, "AXMenuItemCmdChar"), !ch.isEmpty,
                      (attr(e, kAXEnabledAttribute) as Bool?) ?? true else { continue }
                let mods: Int = attr(e, "AXMenuItemCmdModifiers") ?? 0
                var keys = ""
                if mods & 4 != 0 { keys += "⌃" }
                if mods & 2 != 0 { keys += "⌥" }
                if mods & 1 != 0 { keys += "⇧" }
                if mods & 8 == 0 { keys += "⌘" }
                keys += ch.uppercased()
                out.append((e, title, keys))
                if out.count >= 16 { return out }
            }
        }
        return out
    }
}
