// portkeyd — tiny root helper for Portkey. Its only job: take awdl0 down while a phone session is live.
//
// Unix socket /var/run/portkeyd.sock. A client is served only if its uid (getpeereid) is the user logged in at the console,
// or the uid given as argv[1] when installed by hand (install.sh). Registered by Portkey Host via SMAppService
// (Contents/Library/LaunchDaemons/local.portkey.portkeyd.plist inside the app).
// Verbs (one per line): "awdl-off" → ifconfig awdl0 down, kept down (re-checked every 2 s) while that client stays connected;
//                       "awdl-restore" → ifconfig awdl0 up. A disconnect also restores. On start, restores if a previous run
//                       left it down (state file). Logs to /var/log/portkeyd.log.
import Foundation
import SystemConfiguration

setvbuf(stdout, nil, _IOLBF, 0)
let socketPath = "/var/run/portkeyd.sock"
let stateFile = "/var/run/portkeyd.awdl-down"
let fixedUID: uid_t? = CommandLine.arguments.count > 1 ? uid_t(CommandLine.arguments[1]) : nil
func consoleUID() -> uid_t? {
    var uid: uid_t = 0
    guard let user = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?, user != "loginwindow" else { return nil }
    return uid
}
func allowed(_ uid: uid_t) -> Bool { if let f = fixedUID { return uid == f }; return uid == consoleUID() }
func log(_ s: String) { print("\(ISO8601DateFormatter().string(from: Date())) \(s)") }

func ifconfig(_ up: Bool) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
    p.arguments = ["awdl0", up ? "up" : "down"]
    do { try p.run(); p.waitUntilExit() } catch { log("ifconfig failed: \(error)"); return false }
    return p.terminationStatus == 0
}
func awdlIsUp() -> Bool {
    let p = Process(), out = Pipe()
    p.executableURL = URL(fileURLWithPath: "/sbin/ifconfig"); p.arguments = ["awdl0"]; p.standardOutput = out
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return s.contains("<UP,") || s.contains(",UP,") || s.contains("flags=8863")
}

var holding = false            // a client asked for awdl-off and is still connected
func takeDown() { holding = true; FileManager.default.createFile(atPath: stateFile, contents: nil); if ifconfig(false) { log("awdl0 down") } }
func restore(_ why: String) {
    guard holding || FileManager.default.fileExists(atPath: stateFile) else { return }
    holding = false
    try? FileManager.default.removeItem(atPath: stateFile)
    if ifconfig(true) { log("awdl0 up (\(why))") }
}

restore("daemon start")

// keep it down while held: macOS may bring awdl0 back (AirDrop, Continuity)
Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
    if holding && awdlIsUp() { log("awdl0 came back up during a session; taking it down again"); _ = ifconfig(false) }
}

unlink(socketPath)
let server = socket(AF_UNIX, SOCK_STREAM, 0)
var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
_ = withUnsafeMutableBytes(of: &addr.sun_path) { buf in socketPath.utf8CString.withUnsafeBytes { buf.copyMemory(from: $0) } }
guard withUnsafePointer(to: &addr, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }) == 0
else { log("bind failed: \(errno)"); exit(1) }
chmod(socketPath, 0o666)               // anyone may connect; only allowedUID is served (getpeereid below)
listen(server, 4)
log("listening on \(socketPath) for \(fixedUID.map { "uid \($0)" } ?? "the console user")")

let acceptQueue = DispatchQueue(label: "accept")
acceptQueue.async {
    while true {
        let c = accept(server, nil, nil)
        if c < 0 { continue }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(c, &uid, &gid) == 0, allowed(uid) else { log("refused uid \(uid)"); close(c); continue }
        var buf = [UInt8](repeating: 0, count: 256), line = ""
        while true {
            let n = read(c, &buf, buf.count)
            if n <= 0 { break }
            line += String(decoding: buf[0 ..< n], as: UTF8.self)
            while let nl = line.firstIndex(of: "\n") {
                let verb = String(line[..<nl]).trimmingCharacters(in: .whitespaces)
                line.removeSubrange(...nl)
                DispatchQueue.main.sync {
                    switch verb {
                    case "awdl-off": takeDown()
                    case "awdl-restore": restore("client asked")
                    default: log("unknown verb \(verb)")
                    }
                }
            }
        }
        close(c)
        DispatchQueue.main.sync { restore("client disconnected") }
    }
}
signal(SIGTERM, SIG_IGN)
let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
term.setEventHandler { restore("daemon stopping"); unlink(socketPath); exit(0) }
term.resume()
RunLoop.main.run()
