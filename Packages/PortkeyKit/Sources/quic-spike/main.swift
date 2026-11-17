// QUIC spike (2026-11-17): does the macOS/iOS 26 Swift Network API (NetworkListener / NetworkConnection<QUIC>) do what
// the old NWConnectionGroup path couldn't on macOS 27 — several streams plus unreliable datagrams on one connection?
// Usage: quic-spike server <port> | quic-spike client <host> <port>
// The client opens a control stream (echo, measures RTT), a second stream, and sends datagrams the server echoes.
import Foundation
import Network
import Security
import PortkeyTransport

let args = Array(CommandLine.arguments.dropFirst())
let alpn = ["portkey-spike"]
func log(_ s: String) { print("\(String(format: "%.3f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000))) \(s)"); fflush(stdout) }
func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

@available(macOS 26.0, *)
func server(port: UInt16) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quic-spike-id")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let id = try TLSIdentity.loadOrCreate(in: dir)
    guard let secID = sec_identity_create(id.identity) else { throw NSError(domain: "spike", code: 1) }
    let listener = try NetworkListener(using: .parameters {
        QUIC(alpn: alpn).tls.localIdentity(secID).maxDatagramFrameSize(65535).idleTimeout(30_000)
    }.localPort(NWEndpoint.Port(rawValue: port)!))
    listener.onStateUpdate { _, s in log("listener: \(s)") }
    try await listener.run { conn in
        log("connection: alpn=\(conn.negotiatedALPN ?? "-")")
        try await withThrowingTaskGroup(of: Void.self) { g in
            g.addTask {
                try await conn.inboundStreams { stream in
                    log("inbound stream id=\(stream.streamID)")
                    while true {
                        let m = try await stream.receive(atLeast: 1, atMost: 65536)
                        try await stream.send(m.content)
                    }
                }
            }
            g.addTask {
                let dg = try await conn.datagrams
                while true { let m = try await dg.receive(); try await dg.send(m.content) }
            }
            try await g.waitForAll()
        }
    }
}

@available(macOS 26.0, *)
func client(host: String, port: UInt16) async throws {
    try await withNetworkConnection(to: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!), using: .parameters {
        QUIC(alpn: alpn).tls.certificateValidator { _, _ in true }.maxDatagramFrameSize(65535).idleTimeout(30_000)
    }) { conn in
        log("connected, alpn=\(conn.negotiatedALPN ?? "-") dgram=\(conn.usableDatagramFrameSize)")
        let a = try await conn.openStream(), b = try await conn.openStream()
        log("streams open: \(a.streamID), \(b.streamID)")
        var rtts: [Double] = []
        for i in 0 ..< 50 {
            var t = now(); let d = withUnsafeBytes(of: &t) { Data($0) }
            try await a.send(d + Data(count: 8))
            let r = try await a.receive(exactly: 16)
            let sent = r.content.prefix(8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
            rtts.append(Double(now() - sent) / 1e6)
            if i == 0 { try await b.send(Data("second stream".utf8)); let e = try await b.receive(atLeast: 1, atMost: 100); log("stream b echo: \(String(decoding: e.content, as: UTF8.self))") }
        }
        rtts.sort(); log(String(format: "stream RTT p50 %.2f ms p95 %.2f ms", rtts[rtts.count / 2], rtts[rtts.count * 95 / 100]))
        let dg = try await conn.datagrams
        var got = 0
        for _ in 0 ..< 20 { try await dg.send(Data(repeating: 7, count: 1200)) }
        for _ in 0 ..< 20 {
            let r = try await withThrowingTaskGroup(of: Bool.self) { g -> Bool in
                g.addTask { _ = try await dg.receive(); return true }
                g.addTask { try await Task.sleep(nanoseconds: 500_000_000); return false }
                let v = try await g.next()!; g.cancelAll(); return v
            }
            if r { got += 1 } else { break }
        }
        log("datagrams echoed: \(got)/20")
    }
}

if #available(macOS 26.0, *) {
    Task {
        do {
            switch args.first {
            case "server": try await server(port: UInt16(args[1])!)
            case "client": try await client(host: args[1], port: UInt16(args[2])!); exit(0)
            default: print("usage: quic-spike server <port> | client <host> <port>"); exit(2)
            }
        } catch { log("error: \(error)"); exit(1) }
    }
    RunLoop.main.run()
}
