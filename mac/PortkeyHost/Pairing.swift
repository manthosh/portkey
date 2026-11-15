import Foundation
import CryptoKit
import Combine

/// Paired phones and the rotating 6-digit code. Tokens are stored hashed; the phone keeps the token itself.
@MainActor
final class PairingStore: ObservableObject {
    struct Device: Codable, Identifiable, Equatable {
        var id: String                 // phone's install UUID
        var name: String
        var tokenSHA256: String
        var pairedAt: Date
        var lastSeen: Date?
    }

    @Published private(set) var devices: [Device] = []
    @Published private(set) var code: String = ""
    @Published private(set) var codeExpires = Date()
    static let codeLifetime: TimeInterval = 300

    private let url: URL
    private var timer: Timer?

    init(directory: URL) {
        url = directory.appendingPathComponent("paired-devices.json")
        if let d = try? Data(contentsOf: url), let list = try? JSONDecoder().decode([Device].self, from: d) { devices = list }
        newCode()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self, Date() >= self.codeExpires { self.newCode() } }
        }
    }

    func newCode() {
        code = String(format: "%06d", Int.random(in: 0 ... 999_999))
        codeExpires = Date().addingTimeInterval(Self.codeLifetime)
        // developer aid for automated pairing tests: launch with --print-pairing-code
        if CommandLine.arguments.contains("--print-pairing-code") { print("pairing-code \(code)"); fflush(stdout) }
    }

    enum Verdict { case known(Device), paired(token: String), refused(String) }

    func check(deviceID: String, name: String, token: String?, code offered: String?) -> Verdict {
        if let token, let i = devices.firstIndex(where: { $0.id == deviceID }) {
            guard devices[i].tokenSHA256 == Self.hash(token) else { return .refused("This iPhone's pairing is no longer valid. Pair it again.") }
            devices[i].lastSeen = Date(); devices[i].name = name; save()
            return .known(devices[i])
        }
        guard let offered else { return .refused("This iPhone isn't paired with this Mac yet.") }
        guard offered == code, Date() < codeExpires else { return .refused("Wrong or expired pairing code.") }
        let token = Data((0 ..< 32).map { _ in UInt8.random(in: 0 ... 255) }).base64EncodedString()
        devices.removeAll { $0.id == deviceID }
        devices.append(Device(id: deviceID, name: name, tokenSHA256: Self.hash(token), pairedAt: Date(), lastSeen: Date()))
        save()
        newCode()                                    // one code, one phone
        return .paired(token: token)
    }

    func remove(_ d: Device) { devices.removeAll { $0.id == d.id }; save() }

    private func save() {
        guard let d = try? JSONEncoder().encode(devices) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: d, attributes: [.posixPermissions: 0o600])
    }
    static func hash(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }
}
