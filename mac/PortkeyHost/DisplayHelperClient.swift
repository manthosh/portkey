import Foundation
import CoreGraphics

/// Runs PortkeyDisplayHelper (bundled next to the app's executable) for one session.
/// The display exists exactly as long as that process; closing its stdin makes it restore the layout and exit.
final class DisplayHelperClient: @unchecked Sendable {
    struct Ready { let displayID: CGDirectDisplayID; let pointsWide: Int, pointsHigh: Int, pixelsWide: Int, pixelsHigh: Int }
    var onReady: ((Ready) -> Void)?
    var onResized: ((Ready) -> Void)?
    var onEnded: ((String) -> Void)?
    var onLog: ((String) -> Void)?

    private var process: Process?
    private var input: Pipe?
    private var buffer = Data()
    private var finished = false

    func start(pointsWide: Int, pointsHigh: Int, mirror: Bool, alternates: [(Int, Int)] = []) throws {
        guard let exe = Bundle.main.url(forAuxiliaryExecutable: "PortkeyDisplayHelper") else {
            throw NSError(domain: "Portkey", code: 2, userInfo: [NSLocalizedDescriptionKey: "Display helper missing from the app bundle"])
        }
        let p = Process()
        p.executableURL = exe
        p.arguments = [String(pointsWide), String(pointsHigh), mirror ? "mirror" : "extend"] + alternates.flatMap { [String($0.0), String($0.1)] }
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out; p.standardInput = inp; p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            self?.consume(d)
        }
        p.terminationHandler = { [weak self] proc in self?.finish("helper exited (\(proc.terminationStatus))") }
        try p.run()
        process = p; input = inp
    }

    func setMode(_ w: Int, _ h: Int) { try? input?.fileHandleForWriting.write(contentsOf: Data("mode \(w) \(h)\n".utf8)) }

    /// Ask the helper to restore the layout and exit. Safe to call more than once.
    func stop() {
        try? input?.fileHandleForWriting.write(contentsOf: Data("quit\n".utf8))
        try? input?.fileHandleForWriting.close()
        input = nil
        // if it hasn't gone in 3 s, terminate it (it restores on SIGTERM too)
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p?.isRunning == true { p?.terminate() } }
    }

    private func consume(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex ..< nl)
            buffer.removeSubrange(buffer.startIndex ... nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let ev = obj["event"] as? String else { continue }
            switch ev {
            case "ready", "resized":
                (ev == "ready" ? onReady : onResized)?(Ready(displayID: CGDirectDisplayID(obj["displayID"] as? Int ?? 0),
                               pointsWide: obj["pointsWide"] as? Int ?? 0, pointsHigh: obj["pointsHigh"] as? Int ?? 0,
                               pixelsWide: obj["pixelsWide"] as? Int ?? 0, pixelsHigh: obj["pixelsHigh"] as? Int ?? 0))
            case "error", "ended": finish(obj["message"] as? String ?? obj["reason"] as? String ?? ev)
            case "log": onLog?(obj["message"] as? String ?? "")
            default: break
            }
        }
    }

    private func finish(_ why: String) {
        guard !finished else { return }
        finished = true
        onEnded?(why)
    }
}
