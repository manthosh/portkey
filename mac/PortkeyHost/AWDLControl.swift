import Foundation
import ServiceManagement

/// Talks to the optional root helper `portkeyd` (bundled in the app, registered with SMAppService from Settings)
/// that takes AWDL down while a session is live.
/// Protocol: connect to the socket, send "awdl-off\n"; the daemon brings awdl0 back up when we send "awdl-restore\n"
/// or when this connection closes (so a crash can't leave AirDrop/Universal Control off).
final class AWDLControl: @unchecked Sendable {
    static let socketPath = "/var/run/portkeyd.sock"
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: socketPath) }

    // registration of the bundled daemon (Contents/Library/LaunchDaemons/local.portkey.portkeyd.plist)
    static let service = SMAppService.daemon(plistName: "local.portkey.portkeyd.plist")
    static func register() throws { try service.register() }
    static func unregister() throws { try service.unregister() }
    private var fd: Int32 = -1

    /// Returns false when the daemon isn't installed or refused.
    @discardableResult
    func disableForSession() -> Bool {
        guard fd < 0, Self.isInstalled else { return false }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { buf in Self.socketPath.utf8CString.withUnsafeBytes { buf.copyMemory(from: $0) } }
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0 else { close(s); return false }
        var one: Int32 = 1; setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        fd = s
        return send("awdl-off\n")
    }

    func restore() {
        guard fd >= 0 else { return }
        _ = send("awdl-restore\n")
        close(fd); fd = -1
    }

    private func send(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        return bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == bytes.count
    }
}
