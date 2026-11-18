import Foundation

// Wire format shared by the Mac host and the iPhone client.
//
// Control (one reliable bidirectional stream, opened by the phone): `u8 type | u32 length | payload`, big-endian.
// Video (QUIC): one unidirectional stream per frame, opened by the host, payload = FrameHeader + AVCC NAL data, then FIN.
// Video (TCP fallback): sent on the control stream as `.frame` messages.

public enum MessageType: UInt8, Sendable {
    // phone → host
    case hello = 1            // HelloInfo (JSON): screen size, scale, app version, device key
    case ack = 10             // u32 frameId — frame enqueued for display
    case pong = 12            // u64 echoed host nanos
    case jitterReport = 21    // UTF-8 text, diagnostics
    case requestKeyframe = 22 // empty
    case requestSize = 23     // SizeRequest (JSON): switch the Mac display to this point size (e.g. half-fold)
    case pointerMove = 30     // f32 x, f32 y (0…1 within the Mac display)
    case pointerButton = 31   // u8 button (0 left, 1 right), u8 down, f32 x, f32 y
    case scroll = 32          // f32 dx, f32 dy (points), u8 phase (ScrollPhase)
    case key = 33             // u16 macKeyCode, u8 down, u32 CGEventFlags bits
    case menuPress = 34       // MenuPress (JSON): run one of the front app's menu commands

    // host → phone
    case videoConfig = 50     // repeated (u32 len | HEVC parameter set): VPS, SPS, PPS
    case frame = 51           // FrameHeader + AVCC data (TCP fallback only)
    case ping = 52            // u64 host nanos
    case sessionInfo = 53     // SessionInfo (JSON): display size, scale, mode
    case paired = 54          // PairResult (JSON): the token this phone uses from now on
    case refused = 55         // UTF-8 reason (bad code, unknown device, locked, busy…); the host then closes
    case reconnect = 56       // UTF-8 reason; the host is ending this session and the phone should connect again
                              // right away (e.g. the Mac was unlocked: the lock-screen session gives way to a normal one)
    case menuShortcuts = 57   // MenuShortcuts (JSON): the front app's menu commands, for the phone's shortcut panel
}

/// The front app's menu commands that have keyboard shortcuts (read through Accessibility on the Mac).
public struct MenuShortcut: Codable, Sendable, Equatable {
    public var id: Int, title: String, keys: String
    public init(id: Int, title: String, keys: String) { self.id = id; self.title = title; self.keys = keys }
}
public struct MenuShortcuts: Codable, Sendable, Equatable {
    public var app: String, generation: Int, items: [MenuShortcut]
    public init(app: String, generation: Int, items: [MenuShortcut]) { self.app = app; self.generation = generation; self.items = items }
}
public struct MenuPress: Codable, Sendable {
    public var generation: Int, id: Int
    public init(generation: Int, id: Int) { self.generation = generation; self.id = id }
}

public enum ScrollPhase: UInt8, Sendable {
    case began = 1, changed = 2, ended = 3, momentumBegan = 4, momentum = 5, momentumEnded = 6
}

public struct FrameHeader: Equatable, Sendable {
    public static let size = 13
    public var frameId: UInt32
    public var captureNanos: UInt64   // host clock (CLOCK_UPTIME_RAW); only differences are meaningful on the phone
    public var isKeyframe: Bool
    public init(frameId: UInt32, captureNanos: UInt64, isKeyframe: Bool) {
        self.frameId = frameId; self.captureNanos = captureNanos; self.isKeyframe = isKeyframe
    }
    public func encoded() -> Data {
        var w = ByteWriter(); w.u32(frameId); w.u64(captureNanos); w.u8(isKeyframe ? 1 : 0); return w.data
    }
    public init?(_ d: Data) {
        var r = ByteReader(d)
        guard let id = r.u32(), let t = r.u64(), let k = r.u8() else { return nil }
        frameId = id; captureNanos = t; isKeyframe = k == 1
    }
}

public struct HelloInfo: Codable, Sendable {
    public var pointsWide: Double, pointsHigh: Double   // the app window, in points
    public var scale: Double                            // pixels per point on that screen
    public var foldedPointsWide: Double?                // outer screen, when known
    public var foldedPointsHigh: Double?
    public var appVersion: String
    public var deviceName: String
    public var deviceID: String               // stable per install (UUID)
    public var token: String?                 // from an earlier pairing
    public var pairingCode: String?           // 6 digits shown on the Mac, first time only
    public init(pointsWide: Double, pointsHigh: Double, scale: Double, foldedPointsWide: Double? = nil, foldedPointsHigh: Double? = nil,
                appVersion: String, deviceName: String, deviceID: String = "", token: String? = nil, pairingCode: String? = nil) {
        self.pointsWide = pointsWide; self.pointsHigh = pointsHigh; self.scale = scale
        self.foldedPointsWide = foldedPointsWide; self.foldedPointsHigh = foldedPointsHigh
        self.appVersion = appVersion; self.deviceName = deviceName
        self.deviceID = deviceID; self.token = token; self.pairingCode = pairingCode
    }
}

public struct SizeRequest: Codable, Sendable {
    public var pointsWide: Int, pointsHigh: Int
    public init(pointsWide: Int, pointsHigh: Int) { self.pointsWide = pointsWide; self.pointsHigh = pointsHigh }
    /// Smallest point size macOS accepts as a desktop at 2x (probed on macOS 27: 800×568 usable, 760×540 not).
    public static let halfFold = SizeRequest(pointsWide: 800, pointsHigh: 568)
}

public struct PairResult: Codable, Sendable {
    public var token: String
    public var hostName: String
    public init(token: String, hostName: String) { self.token = token; self.hostName = hostName }
}

public struct SessionInfo: Codable, Sendable {
    public var pointsWide: Int, pointsHigh: Int, pixelsWide: Int, pixelsHigh: Int
    public var mode: String            // "mirror"
    public var transport: String       // "quic" | "tcp"
    /// the Mac's Trackpad › Dragging style: tap to drag on, and whether it uses drag lock (nil from older hosts)
    public var tapToDrag: Bool?
    public var dragLock: Bool?
    public init(pointsWide: Int, pointsHigh: Int, pixelsWide: Int, pixelsHigh: Int, mode: String, transport: String,
                tapToDrag: Bool? = nil, dragLock: Bool? = nil) {
        self.pointsWide = pointsWide; self.pointsHigh = pointsHigh; self.pixelsWide = pixelsWide; self.pixelsHigh = pixelsHigh
        self.mode = mode; self.transport = transport; self.tapToDrag = tapToDrag; self.dragLock = dragLock
    }
}

// MARK: - framing

public enum Framing {
    public static let headerSize = 5
    public static func encode(_ type: MessageType, _ payload: Data = Data()) -> Data {
        var w = ByteWriter(); w.u8(type.rawValue); w.u32(UInt32(payload.count)); var d = w.data; d.append(payload); return d
    }
    /// Parses the 5-byte header; returns (rawType, payloadLength).
    public static func header(_ d: Data) -> (UInt8, Int)? {
        guard d.count >= headerSize else { return nil }
        var r = ByteReader(d); guard let t = r.u8(), let n = r.u32() else { return nil }
        return (t, Int(n))
    }
}

/// Accumulates bytes from a stream and yields complete messages.
public struct MessageDecoder {
    private var buffer = Data()
    public let maxMessage: Int
    public init(maxMessage: Int = 8 << 20) { self.maxMessage = maxMessage }
    public mutating func feed(_ d: Data) -> [(UInt8, Data)]? {
        buffer.append(d)
        var out: [(UInt8, Data)] = []
        while let (t, n) = Framing.header(buffer) {
            guard n <= maxMessage else { return nil }                 // protocol error
            guard buffer.count >= Framing.headerSize + n else { break }
            let start = buffer.startIndex + Framing.headerSize
            out.append((t, buffer.subdata(in: start ..< start + n)))
            buffer.removeSubrange(buffer.startIndex ..< start + n)
        }
        return out
    }
}

// MARK: - input payloads

public enum InputEvent: Equatable, Sendable {
    case move(x: Float, y: Float)
    case button(button: UInt8, down: Bool, x: Float, y: Float)
    case scroll(dx: Float, dy: Float, phase: ScrollPhase)
    case key(code: UInt16, down: Bool, flags: UInt32)

    public var message: Data {
        var w = ByteWriter()
        switch self {
        case let .move(x, y): w.f32(x); w.f32(y); return Framing.encode(.pointerMove, w.data)
        case let .button(b, down, x, y): w.u8(b); w.u8(down ? 1 : 0); w.f32(x); w.f32(y); return Framing.encode(.pointerButton, w.data)
        case let .scroll(dx, dy, p): w.f32(dx); w.f32(dy); w.u8(p.rawValue); return Framing.encode(.scroll, w.data)
        case let .key(c, down, f): w.u16(c); w.u8(down ? 1 : 0); w.u32(f); return Framing.encode(.key, w.data)
        }
    }
    public init?(type: UInt8, payload: Data) {
        var r = ByteReader(payload)
        switch MessageType(rawValue: type) {
        case .pointerMove: guard let x = r.f32(), let y = r.f32() else { return nil }; self = .move(x: x, y: y)
        case .pointerButton:
            guard let b = r.u8(), let d = r.u8(), let x = r.f32(), let y = r.f32() else { return nil }
            self = .button(button: b, down: d == 1, x: x, y: y)
        case .scroll:
            guard let dx = r.f32(), let dy = r.f32(), let p = r.u8(), let ph = ScrollPhase(rawValue: p) else { return nil }
            self = .scroll(dx: dx, dy: dy, phase: ph)
        case .key:
            guard let c = r.u16(), let d = r.u8(), let f = r.u32() else { return nil }
            self = .key(code: c, down: d == 1, flags: f)
        default: return nil
        }
    }
}

// MARK: - big-endian helpers

public struct ByteWriter {
    public private(set) var data = Data()
    public init() {}
    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    public mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    public mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    public mutating func f32(_ v: Float) { u32(v.bitPattern) }
    public mutating func bytes(_ d: Data) { data.append(d) }
}

public struct ByteReader {
    private let d: Data
    private var i: Int
    public init(_ d: Data) { self.d = d; i = d.startIndex }
    public var remaining: Data { d.subdata(in: i ..< d.endIndex) }
    private mutating func take<T: FixedWidthInteger>(_: T.Type) -> T? {
        let n = MemoryLayout<T>.size
        guard i + n <= d.endIndex else { return nil }
        let v = d.subdata(in: i ..< i + n).withUnsafeBytes { $0.loadUnaligned(as: T.self) }
        i += n; return T(bigEndian: v)
    }
    public mutating func u8() -> UInt8? { take(UInt8.self) }
    public mutating func u16() -> UInt16? { take(UInt16.self) }
    public mutating func u32() -> UInt32? { take(UInt32.self) }
    public mutating func u64() -> UInt64? { take(UInt64.self) }
    public mutating func f32() -> Float? { u32().map { Float(bitPattern: $0) } }
    public mutating func bytes(_ n: Int) -> Data? {
        guard i + n <= d.endIndex else { return nil }
        defer { i += n }; return d.subdata(in: i ..< i + n)
    }
}

public func monotonicNanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
