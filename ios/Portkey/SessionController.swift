import Foundation
import AVFoundation
import CoreMedia
import UIKit
import Combine
import PortkeyProtocol
import PortkeyTransport

/// One connection to a Mac: transport, pairing, decode-and-present with the jitter buffer, input out.
@MainActor
final class SessionController: ObservableObject {
    enum Phase: Equatable { case connecting, pairing, live, ended(String) }
    @Published private(set) var phase: Phase = .connecting
    @Published private(set) var stats = ""
    @Published private(set) var videoSize = CGSize.zero
    /// the Mac's tap-to-drag style, so double-tap-drag on the phone behaves like the Mac's own trackpad
    private(set) var dragStyle = (tapToDrag: false, lock: false)
    /// the Mac asked for a fresh session (it was unlocked during a lock-screen session)
    @Published private(set) var reconnectRequested = false
    /// the Mac's front app and its menu commands, for the shortcut panel
    @Published private(set) var menuShortcuts: MenuShortcuts?
    func pressMenu(_ id: Int) {
        guard let g = menuShortcuts?.generation else { return }
        client?.send(Framing.encode(.menuPress, (try? JSONEncoder().encode(MenuPress(generation: g, id: id))) ?? Data()))
    }

    let layer = AVSampleBufferDisplayLayer()
    private(set) var mac: SavedMac
    private let store: Store
    private let pairingCode: String?
    private var client: StreamClient?
    private var seenFingerprint: Data?

    // network-queue state (StreamClient delivers on its own queue)
    nonisolated(unsafe) private var net: StreamClient?            // same object as `client`, for sends from the network queue
    nonisolated(unsafe) private var format: CMVideoFormatDescription?
    nonisolated(unsafe) private var jitter = JitterBuffer()
    nonisolated(unsafe) private var waitingForKeyframe = true
    nonisolated(unsafe) private var frames = 0, bytes = 0, decodeErrors = 0, lastStats = CACurrentMediaTime()
    nonisolated(unsafe) private var lastArrival: UInt64 = 0, lastCapture: UInt64 = 0, lateness: [Double] = []
    nonisolated private let timebaseInfo: mach_timebase_info_data_t = { var i = mach_timebase_info_data_t(); mach_timebase_info(&i); return i }()

    let startWithTouchControls: Bool
    init(mac: SavedMac, store: Store, pairingCode: String? = nil, touchControls: Bool = false) {
        self.mac = mac; self.store = store; self.pairingCode = pairingCode; startWithTouchControls = touchControls
        layer.videoGravity = .resizeAspect
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        if let tb { CMTimebaseSetTime(tb, time: CMClockGetTime(CMClockGetHostTimeClock())); CMTimebaseSetRate(tb, rate: 1); layer.controlTimebase = tb }
    }

    func connect() {
        var jc = JitterBuffer.Config(); jc.maxDelayMs = store.smoothness.maxDelayMs
        jitter = JitterBuffer(config: jc)
        let pinned = mac.fingerprint.flatMap(unhex)
        let c = StreamClient(host: mac.host, port: mac.port, kind: .tcp, pinnedFingerprint: pinned)
        client = c; net = c
        phase = pairingCode == nil ? .connecting : .pairing
        c.onServerFingerprint = { [weak self] fp in Task { @MainActor in self?.seenFingerprint = fp } }
        c.onState = { [weak self] st in Task { @MainActor in self?.stateChanged(st) } }
        c.onMessage = { [weak self] t, p in self?.message(t, p) }
        c.onFrame = { [weak self] h, d, arrival in self?.frame(h, d, arrival) }
        c.connect()
    }

    func disconnect(_ why: String = "Disconnected") {
        client?.close(); client = nil; net = nil
        layer.sampleBufferRenderer.flush()
        if case .ended = phase {} else { phase = .ended(why) }
    }

    func send(_ e: InputEvent) { client?.send(e.message) }
    /// Half-fold: ask the Mac for its smallest desktop size; otherwise back to the phone's own size.
    func requestHalfFoldSize(_ on: Bool) {
        let r = on ? SizeRequest.halfFold : SizeRequest(pointsWide: 0, pointsHigh: 0)
        client?.send(Framing.encode(.requestSize, (try? JSONEncoder().encode(r)) ?? Data()))
    }

    private func stateChanged(_ st: StreamClient.State) {
        switch st {
        case .ready:
            let win = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first
            let size = win?.bounds.size ?? UIScreen.main.bounds.size
            let hello = HelloInfo(pointsWide: Double(max(size.width, size.height)), pointsHigh: Double(min(size.width, size.height)),
                                  scale: Double(win?.screen.scale ?? 2), appVersion: "0.1", deviceName: store.deviceName,
                                  deviceID: store.deviceID, token: store.token(for: mac), pairingCode: pairingCode)
            client?.send(Framing.encode(.hello, (try? JSONEncoder().encode(hello)) ?? Data()))
        case .failed(let e):
            if mac.fingerprint != nil, let seen = seenFingerprint, hex(seen) != mac.fingerprint {
                phase = .ended("This Mac's identity changed. If you reinstalled Portkey Host on it, remove and pair it again.")
            } else { phase = .ended(Self.friendly(e)) }
        case .closed: if case .ended = phase {} else { phase = .ended("Connection closed") }
        default: break
        }
    }

    static func friendly(_ e: String) -> String {
        if e.contains("connection abort") || e.contains("Connection reset") { return "The connection dropped. Portkey was in the background, or the network changed." }
        if e.contains("Connection refused") { return "Portkey Host isn't running on that Mac, or connections are off." }
        if e.contains("timed out") || e.contains("Operation timed out") { return "Couldn't reach the Mac. Is Tailscale on, on both devices?" }
        return e
    }

    nonisolated private func message(_ t: UInt8, _ p: Data) {
        switch MessageType(rawValue: t) {
        case .ping: net?.send(Framing.encode(.pong, p))
        case .videoConfig: makeFormat(p)
        case .sessionInfo:
            if let s = try? JSONDecoder().decode(SessionInfo.self, from: p) {
                Task { @MainActor in
                    self.dragStyle = (s.tapToDrag ?? false, s.dragLock ?? false)
                    self.videoSize = CGSize(width: s.pixelsWide, height: s.pixelsHigh); self.phase = .live
                }
            }
        case .paired:
            if let r = try? JSONDecoder().decode(PairResult.self, from: p) {
                Task { @MainActor in
                    self.store.setToken(r.token, for: self.mac)
                    self.mac.fingerprint = self.seenFingerprint.map(hex)
                    self.mac.name = r.hostName
                    self.store.upsert(self.mac)
                }
            }
        case .menuShortcuts:
            if let m = try? JSONDecoder().decode(MenuShortcuts.self, from: p) { Task { @MainActor in self.menuShortcuts = m } }
        case .reconnect:
            Task { @MainActor in self.reconnectRequested = true; self.client?.close() }
        case .refused:
            let why = String(data: p, encoding: .utf8) ?? "Refused"
            Task { @MainActor in self.phase = .ended(why); self.client?.close() }
        default: break
        }
    }

    nonisolated private func makeFormat(_ p: Data) {
        var r = ByteReader(p), sets: [Data] = []
        while let n = r.u32(), let d = r.bytes(Int(n)) { sets.append(d) }
        guard sets.count >= 3 else { return }
        let ptrs = sets.map { d -> UnsafePointer<UInt8> in
            let m = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count); d.copyBytes(to: m, count: d.count); return UnsafePointer(m) }
        defer { ptrs.forEach { UnsafeMutablePointer(mutating: $0).deallocate() } }
        var fd: CMVideoFormatDescription?
        if CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                                                              parameterSetSizes: sets.map { $0.count }, nalUnitHeaderLength: 4,
                                                              extensions: nil, formatDescriptionOut: &fd) == noErr { format = fd }
    }

    nonisolated private func frame(_ h: FrameHeader, _ nal: Data, _ arrival: UInt64) {
        guard let fd = format else { return }
        if waitingForKeyframe { guard h.isKeyframe else { return }; waitingForKeyframe = false }
        var bb: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: nal.count, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: nal.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &bb) == noErr, let bb else { return }
        nal.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: nal.count) }

        // when to show it: capture time mapped onto the phone clock + adaptive delay (0 in "lowest latency")
        let presentNanos = jitter.config.maxDelayMs > 0 ? jitter.schedule(captureNanos: h.captureNanos, arrivalNanos: arrival) : arrival
        let ticks = presentNanos * UInt64(timebaseInfo.denom) / UInt64(timebaseInfo.numer)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockMakeHostTimeFromSystemUnits(ticks), decodeTimeStamp: .invalid)
        var size = nal.count
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: fd, sampleCount: 1, sampleTimingEntryCount: 1,
                                        sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr,
              let sb else { return }
        if jitter.config.maxDelayMs == 0, let a = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(a) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(a, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush(); decodeErrors += 1; waitingForKeyframe = true
            net?.send(Framing.encode(.requestKeyframe))
            return
        }
        renderer.enqueue(sb)

        var w = ByteWriter(); w.u32(h.frameId)
        net?.send(Framing.encode(.ack, w.data))

        frames += 1; bytes += nal.count
        if lastArrival != 0, h.captureNanos > lastCapture {
            lateness.append((Double(arrival &- lastArrival) - Double(h.captureNanos - lastCapture)) / 1e6)
        }
        lastArrival = arrival; lastCapture = h.captureNanos
        let now = CACurrentMediaTime()
        if now - lastStats >= 1 {
            let late = lateness.filter { $0 > 16 }.count, worst = lateness.max() ?? 0
            let s = String(format: "%d fps · %.1f Mb/s · buffer %.0f ms · late frames %d (worst %.0f ms) · errors %d",
                           frames, Double(bytes) * 8 / 1e6, jitter.delayMs, late, worst, decodeErrors)
            frames = 0; bytes = 0; lateness = []; lastStats = now
            net?.send(Framing.encode(.jitterReport, Data(s.utf8)))
            Task { @MainActor in self.stats = s }
        }
    }
}
