import Foundation
import Network
import PortkeyProtocol

public enum TransportKind: String, Sendable { case quic, tcp }

let alpn = "portkey/1"

func quicOptions(direction: NWProtocolQUIC.Options.Direction = .bidirectional) -> NWProtocolQUIC.Options {
    let q = NWProtocolQUIC.Options(alpn: [alpn])
    q.direction = direction
    if ProcessInfo.processInfo.environment["RM_DEFAULT_QUIC"] != nil { return q }
    q.idleTimeout = 15_000
    q.initialMaxData = 64 << 20
    q.initialMaxStreamDataUnidirectional = 8 << 20
    q.initialMaxStreamDataBidirectionalLocal = 4 << 20
    q.initialMaxStreamDataBidirectionalRemote = 4 << 20
    q.initialMaxStreamsUnidirectional = 1024
    q.initialMaxStreamsBidirectional = 16
    return q
}

func interactive(_ p: NWParameters) -> NWParameters {
    if ProcessInfo.processInfo.environment["RM_NO_SC"] == nil { p.serviceClass = .interactiveVideo }
    return p
}

// MARK: - host side

/// One connected phone, as seen by the host.
public final class HostSession: @unchecked Sendable {
    public let kind: TransportKind
    public let remote: NWEndpoint
    public var onMessage: ((UInt8, Data) -> Void)?
    public var onClose: ((String) -> Void)?
    public let queue: DispatchQueue

    private var control: NWConnection?
    private let group: NWConnectionGroup?
    private var decoder = MessageDecoder()
    private var closed = false
    private var liveStreams: [(UInt64, NWConnection)] = []

    init(kind: TransportKind, control: NWConnection, group: NWConnectionGroup?, queue: DispatchQueue) {
        self.kind = kind; self.control = control; self.group = group; self.queue = queue; remote = control.endpoint
    }

    public func send(_ message: Data) {
        control?.send(content: message, completion: .contentProcessed { [weak self] e in if let e { self?.close("send: \(e)") } })
    }

    /// Video frame: on QUIC its own unidirectional stream (no head-of-line blocking behind other frames or input);
    /// on TCP a `.frame` message on the shared stream.
    public func sendFrame(_ header: FrameHeader, _ nal: Data) {
        var payload = header.encoded(); payload.append(nal)
        guard kind == .quic, let group else { send(Framing.encode(.frame, payload)); return }
        guard let s = NWConnection(from: group, using: quicOptions(direction: .unidirectional)) else { close("cannot open stream"); return }
        s.start(queue: queue)
        s.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        let now = monotonicNanos()
        liveStreams.append((now, s))
        // streams are tiny and short-lived; drop our references (and cancel stragglers) after a few seconds
        while let first = liveStreams.first, now - first.0 > 3_000_000_000 { first.1.cancel(); liveStreams.removeFirst() }
    }

    public var onLog: ((String) -> Void)?
    func start() {
        var reading = false
        control?.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            self.onLog?("control stream: \(st)")
            switch st {
            case .ready: if !reading { reading = true; self.read() }      // read only once the stream is ready
            case .failed(let e): self.close("failed: \(e)")
            case .cancelled: self.close("cancelled")
            default: break
            }
        }
        control?.start(queue: queue)
    }

    private func read() {
        control?.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] d, _, done, err in
            guard let self else { return }
            if let d, !d.isEmpty {
                guard let msgs = self.decoder.feed(d) else { self.close("protocol error"); return }
                for (t, p) in msgs { self.onMessage?(t, p) }
            }
            if done || err != nil { self.close(err.map { "\($0)" } ?? "closed by phone"); return }
            self.read()
        }
    }

    public func close(_ why: String = "closed") {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            self.control?.cancel(); self.group?.cancel()
            self.liveStreams.forEach { $0.1.cancel() }; self.liveStreams = []
            self.onClose?(why)
        }
    }
}

/// Listens for phones on one port. QUIC and TCP (both TLS, same identity) can run side by side on the same port number.
public final class HostListener: @unchecked Sendable {
    public var onSession: ((HostSession) -> Void)?
    public var onLog: ((String) -> Void)?
    /// Return false to refuse a peer (e.g. not on the tailnet).
    public var allowPeer: (NWEndpoint) -> Bool = { _ in true }
    public let queue = DispatchQueue(label: "portkey.host", qos: .userInteractive)
    private var listeners: [NWListener] = []
    private let identity: TLSIdentity

    public init(identity: TLSIdentity) { self.identity = identity }

    public func start(port: UInt16, kinds: [TransportKind] = [.quic, .tcp]) throws {
        let p = NWEndpoint.Port(rawValue: port)!
        if kinds.contains(.quic) {
            let q = quicOptions()
            sec_protocol_options_set_local_identity(q.securityProtocolOptions, identity.secIdentity)
            let l = try NWListener(using: interactive(NWParameters(quic: q)), on: p)
            l.newConnectionGroupHandler = { [weak self] group in self?.acceptQUIC(group) }
            l.stateUpdateHandler = { [weak self] st in self?.onLog?("quic listener: \(st)") }
            l.start(queue: queue); listeners.append(l)
        }
        if kinds.contains(.tcp) {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity.secIdentity)
            let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
            let l = try NWListener(using: interactive(NWParameters(tls: tls, tcp: tcp)), on: p)
            l.newConnectionHandler = { [weak self] c in self?.acceptTCP(c) }
            l.stateUpdateHandler = { [weak self] st in self?.onLog?("tcp listener: \(st)") }
            l.start(queue: queue); listeners.append(l)
        }
    }

    public func stop() { listeners.forEach { $0.cancel() }; listeners = [] }

    private func acceptTCP(_ c: NWConnection) {
        guard allowPeer(c.endpoint) else { onLog?("refused \(c.endpoint)"); c.cancel(); return }
        let s = HostSession(kind: .tcp, control: c, group: nil, queue: queue)
        onSession?(s); s.start()
    }

    private func acceptQUIC(_ group: NWConnectionGroup) {
        var session: HostSession?
        group.newConnectionHandler = { [weak self] stream in
            guard let self else { return }
            // the phone's first bidirectional stream is the control stream
            guard session == nil else { stream.cancel(); return }
            guard self.allowPeer(stream.endpoint) else { self.onLog?("refused \(stream.endpoint)"); stream.cancel(); group.cancel(); return }
            let s = HostSession(kind: .quic, control: stream, group: group, queue: self.queue)
            session = s; s.onLog = self.onLog
            self.onSession?(s); s.start()
        }
        group.stateUpdateHandler = { [weak self] st in
            if case .failed(let e) = st { session?.close("group failed: \(e)"); self?.onLog?("quic group failed: \(e)") }
            if case .cancelled = st { session?.close("group cancelled") }
        }
        group.start(queue: queue)
    }
}

// MARK: - phone side

public final class StreamClient: @unchecked Sendable {
    public enum State: Equatable { case idle, connecting, ready, failed(String), closed }
    public let kind: TransportKind
    public var onState: ((State) -> Void)?
    public var onMessage: ((UInt8, Data) -> Void)?
    /// A complete frame: header, AVCC data, local arrival time.
    public var onFrame: ((FrameHeader, Data, UInt64) -> Void)?
    /// Called during TLS with the host's certificate fingerprint (for trust-on-first-use pairing).
    public var onServerFingerprint: ((Data) -> Void)?
    public var onLog: ((String) -> Void)?
    public let queue = DispatchQueue(label: "portkey.client", qos: .userInteractive)

    private let host: String, port: UInt16, pinned: Data?
    private var group: NWConnectionGroup?
    private var control: NWConnection?
    private var decoder = MessageDecoder()
    private var state: State = .idle

    public init(host: String, port: UInt16, kind: TransportKind, pinnedFingerprint: Data?) {
        self.host = host; self.port = port; self.kind = kind; pinned = pinnedFingerprint
    }

    public func connect() {
        set(.connecting)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
        switch kind {
        case .tcp:
            let tls = NWProtocolTLS.Options()
            clientTLSVerify(tls.securityProtocolOptions, pinned: pinned) { [weak self] fp in self?.onServerFingerprint?(fp) }
            let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
            let c = NWConnection(to: endpoint, using: interactive(NWParameters(tls: tls, tcp: tcp)))
            control = c
            c.stateUpdateHandler = { [weak self] st in self?.controlState(st) }
            c.start(queue: queue)
        case .quic:
            let q = quicOptions()
            clientTLSVerify(q.securityProtocolOptions, pinned: pinned) { [weak self] fp in self?.onServerFingerprint?(fp) }
            let g = NWConnectionGroup(with: NWMultiplexGroup(to: endpoint), using: interactive(NWParameters(quic: q)))
            group = g
            g.newConnectionHandler = { [weak self] stream in self?.receiveFrameStream(stream) }
            g.stateUpdateHandler = { [weak self] st in
                guard let self else { return }
                switch st {
                case .ready:
                    guard let c = NWConnection(from: g) else { self.set(.failed("cannot open control stream")); return }
                    self.control = c
                    c.stateUpdateHandler = { [weak self] st in self?.controlState(st) }
                    c.start(queue: self.queue)
                case .failed(let e): self.set(.failed("\(e)"))
                case .waiting(let e): self.onLog?("quic group waiting: \(e)")
                case .cancelled: self.set(.closed)
                default: self.onLog?("quic group: \(st)")
                }
            }
            g.start(queue: queue)
        }
    }

    public func send(_ message: Data) { control?.send(content: message, completion: .contentProcessed { _ in }) }
    public func close() { control?.cancel(); group?.cancel(); set(.closed) }

    private func set(_ s: State) {
        guard s != state else { return }
        state = s; onState?(s)
    }
    private func controlState(_ st: NWConnection.State) {
        switch st {
        case .ready: set(.ready); read()
        case .failed(let e): set(.failed("\(e)"))
        case .waiting(let e): onLog?("control waiting: \(e)")
        case .cancelled: set(.closed)
        default: onLog?("control: \(st)")
        }
    }
    private func read() {
        control?.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] d, _, done, err in
            guard let self else { return }
            if let d, !d.isEmpty {
                guard let msgs = self.decoder.feed(d) else { self.set(.failed("protocol error")); self.close(); return }
                for (t, p) in msgs {
                    if t == MessageType.frame.rawValue { self.deliverFrame(p) } else { self.onMessage?(t, p) }
                }
            }
            if done || err != nil { self.set(err.map { .failed("\($0)") } ?? .closed); return }
            self.read()
        }
    }
    private func receiveFrameStream(_ s: NWConnection) {
        var buf = Data()
        func next() {
            s.receive(minimumIncompleteLength: 1, maximumLength: 8 << 20) { [weak self] d, _, done, err in
                if let d { buf.append(d) }
                if done { self?.deliverFrame(buf); s.cancel(); return }
                if err != nil { s.cancel(); return }
                next()
            }
        }
        s.start(queue: queue)
        next()
    }
    private func deliverFrame(_ p: Data) {
        let arrival = monotonicNanos()
        guard p.count >= FrameHeader.size, let h = FrameHeader(p) else { return }
        onFrame?(h, p.subdata(in: p.startIndex + FrameHeader.size ..< p.endIndex), arrival)
    }
}
