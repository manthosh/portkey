// portkey-bench: exercises PortkeyTransport + JitterBuffer with synthetic video, no display or capture.
//
//   portkey-bench host  [--port 7879] [--inject]            # synthetic 60 fps HEVC-sized frames; --inject = AWDL-like stalls
//   portkey-bench client --host 127.0.0.1 [--port 7879] [--kind quic|tcp] [--seconds 20] [--pin <hex>]
//
// --inject pauses the sender for 80 ms twice a second (what AWDL did to the real stream), so the client's
// "hitches" with and without the jitter buffer can be compared.
import Foundation
import Network
import PortkeyProtocol
import PortkeyTransport

setvbuf(stdout, nil, _IONBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
func opt(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
let T0 = Date()
func log(_ s: String) { print(String(format: "[%6.1f s] ", Date().timeIntervalSince(T0)) + s) }
func pct(_ a: [Double], _ p: Double) -> Double { a.isEmpty ? .nan : a.sorted()[min(a.count - 1, Int(Double(a.count) * p))] }
let port = UInt16(opt("--port") ?? "7879")!

switch args.first {
case "host":
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("portkey-bench-identity")
    let identity = try TLSIdentity.loadOrCreate(in: dir)
    log("host identity fingerprint \(identity.fingerprintHex)")
    let inject = args.contains("--inject")
    let listener = HostListener(identity: identity)
    listener.onLog = { log($0) }
    listener.onSession = { s in
        log("session \(s.kind) from \(s.remote)")
        var frameId: UInt32 = 0, forceKey = true, rtt = Double.nan, latencies: [Double] = [], sent = 0, bytes = 0
        var captures: [UInt32: UInt64] = [:]
        var stalledUntil: UInt64 = 0, backlog: [(FrameHeader, Data)] = [], nextStall = monotonicNanos() + 500_000_000
        let timer = DispatchSource.makeTimerSource(queue: s.queue)
        let stats = DispatchSource.makeTimerSource(queue: s.queue)
        s.onMessage = { t, p in
            var r = ByteReader(p)
            switch MessageType(rawValue: t) {
            case .hello: log("hello: \(String(data: p, encoding: .utf8) ?? "?")")
            case .requestKeyframe: forceKey = true
            case .pong: if let n = r.u64() { rtt = Double(monotonicNanos() - n) / 1e6 }
            case .ack: if let id = r.u32(), let c = captures.removeValue(forKey: id) {
                latencies.append(Double(monotonicNanos() - c) / 1e6 - (rtt.isNaN ? 0 : rtt / 2)) }
            case .jitterReport: log("client: \(String(data: p, encoding: .utf8) ?? "")")
            default: break
            }
        }
        s.onClose = { why in log("session closed: \(why)"); timer.cancel(); stats.cancel() }
        timer.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667), leeway: .microseconds(500))
        timer.setEventHandler {
            let now = monotonicNanos()
            frameId &+= 1
            let key = forceKey || frameId % 600 == 0; forceKey = false
            let size = key ? 120_000 : Int.random(in: 3_000 ... 14_000)
            let h = FrameHeader(frameId: frameId, captureNanos: now, isKeyframe: key)
            captures[frameId] = now
            backlog.append((h, Data(count: size)))
            if inject && now >= nextStall { stalledUntil = now + 80_000_000; nextStall = now + 500_000_000 }
            guard now >= stalledUntil else { return }
            if args.contains("--noframes") { backlog = [] }
            for (h, d) in backlog { s.sendFrame(h, d); sent += 1; bytes += d.count }
            backlog = []
            if frameId % 60 == 0 { var w = ByteWriter(); w.u64(monotonicNanos()); s.send(Framing.encode(.ping, w.data)) }
        }
        stats.schedule(deadline: .now() + 2, repeating: 2)
        stats.setEventHandler {
            log(String(format: "%@ sent %.1f fps %.1f Mb/s | RTT %.2f ms | capture→ack−RTT/2 p50 %.1f p95 %.1f ms",
                       s.kind.rawValue, Double(sent) / 2, Double(bytes) * 8 / 2e6, rtt, pct(latencies, 0.5), pct(latencies, 0.95)))
            sent = 0; bytes = 0; latencies = []
        }
        timer.resume(); stats.resume()
    }
    try listener.start(port: port)
    log("listening on \(port) (quic + tcp)\(inject ? ", injecting 80 ms stalls twice a second" : "")")
    dispatchMain()

case "client":
    let host = opt("--host") ?? "127.0.0.1"
    let kind = TransportKind(rawValue: opt("--kind") ?? "quic")!
    let seconds = Double(opt("--seconds") ?? "20")!
    let pin = opt("--pin").map { hex in Data(stride(from: 0, to: hex.count, by: 2).map {
        UInt8(hex[hex.index(hex.startIndex, offsetBy: $0) ..< hex.index(hex.startIndex, offsetBy: $0 + 2)], radix: 16)! }) }
    let c = StreamClient(host: host, port: port, kind: kind, pinnedFingerprint: pin)
    var jbc = JitterBuffer.Config(); if let m = opt("--maxdelay") { jbc.maxDelayMs = Double(m)! }
    let jb = JitterBuffer(config: jbc)
    var lastArrival: UInt64 = 0, lastPresent: UInt64 = 0, lastId: UInt32 = 0
    var rawGaps: [Double] = [], bufGaps: [Double] = [], outOfOrder = 0, frames = 0, bytes = 0, delays: [Double] = []
    var totalRawHitches = 0, totalBufHitches = 0, totalFrames = 0
    c.onServerFingerprint = { fp in log("server fingerprint \(fp.map { String(format: "%02x", $0) }.joined())\(pin == nil ? " (not pinned)" : "")") }
    c.onLog = { log($0) }
    c.onState = { st in
        log("state \(st)")
        if st == .ready {
            let hello = HelloInfo(pointsWide: 951, pointsHigh: 669, scale: 2, appVersion: "bench", deviceName: "bench")
            c.send(Framing.encode(.hello, try! JSONEncoder().encode(hello)))
        }
        if case .failed = st { exit(1) }
    }
    c.onMessage = { t, p in if t == MessageType.ping.rawValue { c.send(Framing.encode(.pong, p)) } }
    c.onFrame = { h, d, arrival in
        if h.frameId < lastId { outOfOrder += 1 }
        lastId = max(lastId, h.frameId)
        var w = ByteWriter(); w.u32(h.frameId); c.send(Framing.encode(.ack, w.data))
        frames += 1; bytes += d.count
        let present = jb.schedule(captureNanos: h.captureNanos, arrivalNanos: arrival)
        if args.contains("--trace"), h.frameId > 300, h.frameId < 340 {
            log(String(format: "f%d cap %.1f arr %.1f present %.1f delay %.1f", h.frameId, Double(h.captureNanos % 100_000_000_000) / 1e6,
                       Double(arrival % 100_000_000_000) / 1e6, Double(present % 100_000_000_000) / 1e6, jb.delayMs))
        }
        if lastArrival != 0 { rawGaps.append(Double(arrival - lastArrival) / 1e6) }
        if lastPresent != 0 { bufGaps.append(Double(Int64(bitPattern: present &- lastPresent)) / 1e6) }
        lastArrival = arrival; lastPresent = max(lastPresent, present); delays.append(jb.delayMs)
    }
    let stats = DispatchSource.makeTimerSource(queue: c.queue)
    stats.schedule(deadline: .now() + 2, repeating: 2)
    stats.setEventHandler {
        // a "hitch" = a gap of more than 1.5 frame times between consecutive frames on screen
        let rh = rawGaps.filter { $0 > 25 }.count, bh = bufGaps.filter { $0 > 25 }.count
        totalRawHitches += rh; totalBufHitches += bh; totalFrames += frames
        let s = String(format: "%@ %d fps %.1f Mb/s | hitches: no buffer %d, with buffer %d | buffer delay %.1f ms | max gap raw %.0f buffered %.0f ms | out-of-order %d",
                       kind.rawValue, frames / 2, Double(bytes) * 8 / 2e6, rh, bh, delays.last ?? 0,
                       rawGaps.max() ?? 0, bufGaps.max() ?? 0, outOfOrder)
        log(s); c.send(Framing.encode(.jitterReport, Data(s.utf8)))
        rawGaps = []; bufGaps = []; frames = 0; bytes = 0; delays = []
    }
    stats.resume()
    c.connect()
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        log("SUMMARY \(kind.rawValue): \(totalFrames) frames, hitches no-buffer \(totalRawHitches), with buffer \(totalBufHitches)")
        c.close(); exit(0)
    }
    dispatchMain()

case "hello":
    // acts as a phone: TLS (pin optional), hello with --code / --token, prints what the host answers
    let host = opt("--host") ?? "127.0.0.1"
    let c = StreamClient(host: host, port: port, kind: .tcp, pinnedFingerprint: nil)
    c.onServerFingerprint = { fp in log("host fingerprint \(fp.map { String(format: "%02x", $0) }.joined().prefix(16))…") }
    c.onState = { st in
        log("state \(st)")
        if st == .ready {
            let h = HelloInfo(pointsWide: 951, pointsHigh: 669, scale: 2, appVersion: "bench", deviceName: "bench phone",
                              deviceID: opt("--device") ?? "bench-device", token: opt("--token"), pairingCode: opt("--code"))
            c.send(Framing.encode(.hello, try! JSONEncoder().encode(h)))
        }
        if case .failed = st { exit(1) }
        if st == .closed { exit(0) }
    }
    c.onMessage = { t, p in
        let name = MessageType(rawValue: t).map { "\($0)" } ?? "\(t)"
        log("host → \(name): \(String(data: p, encoding: .utf8)?.prefix(200) ?? "\(p.count) bytes")")
    }
    c.connect()
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { log("done"); exit(0) }
    dispatchMain()

default:
    print("usage: portkey-bench host [--port N] [--inject] | client --host H [--port N] [--kind quic|tcp] [--seconds S] [--pin HEX]")
}
