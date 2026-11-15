import Foundation

/// Session events for debugging (connections, display, capture, AWDL, errors). Never input content.
/// ~/Library/Logs/Portkey/host.log, trimmed to the last ~2 MB at launch.
enum HostLog {
    private static let queue = DispatchQueue(label: "portkey.log")
    private static let url: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Portkey", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent("host.log")
        if let size = (try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? Int, size > 2_000_000,
           let d = try? Data(contentsOf: u) { try? d.suffix(500_000).write(to: u) }
        return u
    }()
    private static let fmt: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()

    static func write(_ s: String) {
        let line = "\(fmt.string(from: Date())) \(s)\n"
        queue.async {
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
            else { try? Data(line.utf8).write(to: url) }
        }
    }
}
