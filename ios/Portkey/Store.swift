import Foundation
import Security
import UIKit
import Combine

/// A Mac this phone knows. The token lives in the keychain; everything else in UserDefaults.
struct SavedMac: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var host: String            // Tailscale name or IP
    var port: UInt16 = 7878
    var fingerprint: String?    // pinned TLS certificate SHA-256 (hex), set at pairing
    var lastConnected: Date?
}

@MainActor
final class Store: ObservableObject {
    @Published var macs: [SavedMac] = [] { didSet { save() } }

    // settings
    @Published var scrollScale: Double { didSet { d.set(scrollScale, forKey: "scrollScale") } }
    @Published var smoothness: Smoothness { didSet { d.set(smoothness.rawValue, forKey: "smoothness") } }
    @Published var controlsTrigger: ControlsTrigger { didSet { d.set(controlsTrigger.rawValue, forKey: "controlsTrigger") } }
    @Published var spacesSwipe: Bool { didSet { d.set(spacesSwipe, forKey: "spacesSwipe") } }
    @Published var optionTabSwitcher: Bool { didSet { d.set(optionTabSwitcher, forKey: "optionTabSwitcher") } }
    @Published var momentum: Bool { didSet { d.set(momentum, forKey: "momentum") } }
    @Published var showStats: Bool { didSet { d.set(showStats, forKey: "showStats") } }
    @Published var touchControls: Bool { didSet { d.set(touchControls, forKey: "touchControls") } }
    // shortcut bar / panel
    @Published var shortcutIDs: [String] { didSet { d.set(shortcutIDs, forKey: "shortcutIDs") } }
    @Published var customShortcuts: [ShortcutDef] { didSet { d.set(try? JSONEncoder().encode(customShortcuts), forKey: "customShortcuts") } }
    @Published var shortcutBarHalfFold: Bool { didSet { d.set(shortcutBarHalfFold, forKey: "shortcutBarHalfFold") } }
    @Published var shortcutPanel: Bool { didSet { d.set(shortcutPanel, forKey: "shortcutPanel") } }
    func shortcut(_ id: String) -> ShortcutDef? { (ShortcutDef.builtIn + customShortcuts).first { $0.id == id } }
    var activeShortcuts: [ShortcutDef] { shortcutIDs.compactMap(shortcut) }

    enum Smoothness: String, CaseIterable, Identifiable {
        case lowest, balanced, smooth
        var id: String { rawValue }
        var title: String { ["lowest": "Lowest latency", "balanced": "Balanced", "smooth": "Smooth"][rawValue]! }
        var maxDelayMs: Double { ["lowest": 0, "balanced": 40, "smooth": 100][rawValue]! }
    }
    enum ControlsTrigger: String, CaseIterable, Identifiable {
        case longPress, commandEscape, handle
        var id: String { rawValue }
        var title: String { ["longPress": "Long press", "commandEscape": "⌘ Esc", "handle": "Handle"][rawValue]! }
    }

    let deviceID: String
    private let d = UserDefaults.standard

    init() {
        if let id = d.string(forKey: "deviceID") { deviceID = id } else { deviceID = UUID().uuidString; d.set(deviceID, forKey: "deviceID") }
        scrollScale = d.object(forKey: "scrollScale") as? Double ?? 1.0
        smoothness = Smoothness(rawValue: d.string(forKey: "smoothness") ?? "") ?? .smooth
        controlsTrigger = ControlsTrigger(rawValue: d.string(forKey: "controlsTrigger") ?? "") ?? .handle
        spacesSwipe = d.object(forKey: "spacesSwipe") as? Bool ?? true
        optionTabSwitcher = d.object(forKey: "optionTabSwitcher") as? Bool ?? true
        momentum = d.object(forKey: "momentum") as? Bool ?? true
        showStats = d.object(forKey: "showStats") as? Bool ?? false
        touchControls = d.object(forKey: "touchControls") as? Bool ?? false
        shortcutIDs = d.stringArray(forKey: "shortcutIDs") ?? ShortcutDef.defaultIDs
        customShortcuts = (d.data(forKey: "customShortcuts")).flatMap { try? JSONDecoder().decode([ShortcutDef].self, from: $0) } ?? []
        shortcutBarHalfFold = d.object(forKey: "shortcutBarHalfFold") as? Bool ?? true
        shortcutPanel = d.object(forKey: "shortcutPanel") as? Bool ?? true
        if let data = d.data(forKey: "macs"), let list = try? JSONDecoder().decode([SavedMac].self, from: data) { macs = list }
    }

    private func save() { if let data = try? JSONEncoder().encode(macs) { d.set(data, forKey: "macs") } }

    func upsert(_ m: SavedMac) { if let i = macs.firstIndex(where: { $0.id == m.id }) { macs[i] = m } else { macs.append(m) } }
    func remove(_ m: SavedMac) { macs.removeAll { $0.id == m.id }; Keychain.delete(account: m.id.uuidString) }

    func token(for m: SavedMac) -> String? { Keychain.get(account: m.id.uuidString) }
    func setToken(_ t: String, for m: SavedMac) { Keychain.set(t, account: m.id.uuidString) }

    var deviceName: String { UIDevice.current.name }
}

enum Keychain {
    private static let service = "dev.portkey.tokens"
    static func set(_ value: String, account: String) {
        delete(account: account)
        SecItemAdd([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
                    kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                    kSecValueData: Data(value.utf8)] as CFDictionary, nil)
    }
    static func get(account: String) -> String? {
        var out: CFTypeRef?
        let q = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
                 kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne] as CFDictionary
        guard SecItemCopyMatching(q, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func delete(account: String) {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account] as CFDictionary)
    }
}

func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
func unhex(_ s: String) -> Data? {
    guard s.count % 2 == 0 else { return nil }
    var d = Data(); var i = s.startIndex
    while i < s.endIndex { let j = s.index(i, offsetBy: 2); guard let b = UInt8(s[i ..< j], radix: 16) else { return nil }; d.append(b); i = j }
    return d
}
