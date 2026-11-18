import ScreenCaptureKit
import IOKit.pwr_mgt
import AppKit
import Combine
import Network
import PortkeyProtocol
import PortkeyTransport

/// Owns the listener and at most one phone session. Everything the UI shows comes from here.
@MainActor
final class HostService: ObservableObject {
    enum Status: Equatable { case off, listening, connecting(String), live(String), error(String) }

    @Published private(set) var status: Status = .off
    @Published private(set) var stats = ""
    @Published var lastEvent = ""
    @Published var allowConnections: Bool { didSet { UserDefaults.standard.set(allowConnections, forKey: "allowConnections"); restartListener() } }
    @Published var tailnetOnly: Bool { didSet { UserDefaults.standard.set(tailnetOnly, forKey: "tailnetOnly"); tailnetOnlyFlag = tailnetOnly } }
    nonisolated(unsafe) private var tailnetOnlyFlag = true       // read from the network queue
    @Published var awdlOffDuringSession: Bool { didSet { UserDefaults.standard.set(awdlOffDuringSession, forKey: "awdlOff") } }

    let pairing: PairingStore
    let port: UInt16 = 7878
    private let identity: TLSIdentity?
    private var listener: HostListener?
    private var session: PhoneSession?

    static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Portkey", isDirectory: true)
    }

    init() {
        let d = UserDefaults.standard
        allowConnections = d.object(forKey: "allowConnections") as? Bool ?? true
        let tail = d.object(forKey: "tailnetOnly") as? Bool ?? true
        tailnetOnly = tail
        tailnetOnlyFlag = tail
        awdlOffDuringSession = d.object(forKey: "awdlOff") as? Bool ?? true
        pairing = PairingStore(directory: Self.supportDirectory)
        identity = try? TLSIdentity.loadOrCreate(in: Self.supportDirectory)
        restartListener()
    }

    var fingerprint: String { identity?.fingerprintHex ?? "" }

    func restartListener() {
        listener?.stop(); listener = nil
        guard allowConnections else { session?.end("connections turned off"); status = .off; return }
        guard let identity else { status = .error("Could not create the TLS identity"); HostLog.write("no TLS identity"); return }
        let l = HostListener(identity: identity)
        l.allowPeer = { [weak self] ep in self?.peerAllowed(ep) ?? false }       // called on the network queue
        l.onLog = { [weak self] s in HostLog.write("listener: \(s)"); Task { @MainActor in self?.lastEvent = s } }
        l.onSession = { [weak self] s in Task { @MainActor in self?.accept(s) } }
        do { try l.start(port: port, kinds: [.tcp]); listener = l; status = .listening; HostLog.write("listening on \(port)") }
        catch { status = .error("Could not listen on port \(port): \(error.localizedDescription)"); HostLog.write("listen failed: \(error)") }
    }

    nonisolated private func peerAllowed(_ ep: NWEndpoint) -> Bool {
        guard case .hostPort(let h, _) = ep else { return false }
        let s = "\(h)".split(separator: "%").first.map(String.init) ?? ""
        if s == "127.0.0.1" || s == "::1" { return true }
        let o = s.split(separator: ".").compactMap { Int($0) }
        let tailnet = o.count == 4 && o[0] == 100 && (64 ... 127).contains(o[1])
        return tailnet || !tailnetOnlyFlag
    }

    private func accept(_ s: HostSession) {
        HostLog.write("connection from \(s.remote)\(session != nil ? " (busy)" : "")")
        if session != nil {
            s.send(Framing.encode(.refused, Data("Another phone is connected to this Mac.".utf8))); s.close("busy"); return
        }
        status = .connecting("\(s.remote)")
        let ps = PhoneSession(transport: s, service: self)
        session = ps
        ps.start()
    }

    // called by PhoneSession
    func sessionLive(_ name: String) { status = .live(name) }
    func sessionStats(_ s: String) { stats = s }
    func sessionEnded(_ why: String) {
        HostLog.write("session ended: \(why)")
        session = nil
        lastEvent = why
        stats = ""
        status = allowConnections ? .listening : .off
    }
    func disconnect() { session?.end("disconnected from the Mac") }
}

/// One phone: authentication → display helper → capture/encode → input. Torn down in reverse on any failure.
@MainActor
final class PhoneSession {
    private let transport: HostSession
    private weak var service: HostService?
    private let helper = DisplayHelperClient()
    private var capture: CaptureEncoder?
    private let injector = InputInjector()
    private let menus = MenuReader()
    private let awdl = AWDLControl()
    private var activity: NSObjectProtocol?
    private var statsTimer: Timer?
    private var ended = false
    private var deviceName = "iPhone"
    private var baseSize = (951, 669)
    private var currentSize = (0, 0)
    private var authenticated = false

    // network-queue state, guarded by stateLock
    nonisolated(unsafe) private var rttMs = Double.nan
    nonisolated(unsafe) private var captureTimes: [UInt32: UInt64] = [:]
    nonisolated(unsafe) private var latencies: [Double] = []
    nonisolated(unsafe) private var sentFrames = 0
    nonisolated(unsafe) private var sentBytes = 0
    nonisolated(unsafe) private var phoneReport = ""
    // congestion control (network queue / capture queue state, guarded by stateLock): frames are acked by the phone as
    // they arrive; if the oldest unacked frame is too old the link is backed up, so frames are skipped (then a keyframe
    // restarts the picture) and the bitrate is lowered every tick until it fits; it climbs back while the link is clear
    nonisolated(unsafe) private var droppedFrames = 0
    nonisolated(unsafe) private var rawLatencies: [Double] = []           // capture → ack, no RTT correction
    nonisolated(unsafe) private var graceUntil: UInt64 = 0                // startup: the first keyframe is big
    nonisolated(unsafe) private var lastForcedKey: UInt64 = 0
    // after a burst of motion (Space switch, scrolling a whole page) the low-bitrate picture is smeared and only
    // sharpens slowly; once frames go quiet again, send one fresh keyframe so the still picture is crisp at once
    nonisolated(unsafe) private var lastBigFrame: UInt64 = 0
    nonisolated(unsafe) private var refreshPending = false
    nonisolated(unsafe) private var skipping = false
    private var bitrate = 4_000_000          // start low and climb (×1.3 per 2 s): a fast start on a slow link queues seconds of video
    private var recentP50: [Double] = []
    private static let minBitrate = 1_200_000, maxBitrate = 20_000_000
    nonisolated(unsafe) private var lastHeard = monotonicNanos()        // any message from the phone
    private var live = false
    nonisolated private let stateLock = NSLock()

    init(transport: HostSession, service: HostService) { self.transport = transport; self.service = service }

    func start() {
        transport.onMessage = { [weak self] t, p in self?.received(t, p) }      // network queue
        transport.onClose = { [weak self] why in Task { @MainActor in self?.end(why) } }
        // nothing happens until a valid hello arrives; drop silent peers
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            MainActor.assumeIsolated { if let self, !self.authenticated { self.end("no hello from the phone") } }
        }
        // a session that hasn't started streaming within 20 s is stuck (display or capture never came up)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            MainActor.assumeIsolated { if let self, self.authenticated, !self.live { self.end("display or capture didn't start in time") } }
        }
    }

    nonisolated private func received(_ type: UInt8, _ p: Data) {
        stateLock.lock(); lastHeard = monotonicNanos(); stateLock.unlock()
        switch MessageType(rawValue: type) {
        case .hello:
            if let h = try? JSONDecoder().decode(HelloInfo.self, from: p) { Task { @MainActor in self.hello(h) } }
        case .pointerMove, .pointerButton, .scroll, .key:
            if let e = InputEvent(type: type, payload: p) { Task { @MainActor in if self.authenticated { self.injector.handle(e) } } }
        case .ack:
            var r = ByteReader(p)
            if let id = r.u32() {
                stateLock.lock()
                if let c = captureTimes.removeValue(forKey: id) {
                    latencies.append(Double(monotonicNanos() - c) / 1e6 - (rttMs.isNaN ? 0 : rttMs / 2))
                    rawLatencies.append(Double(monotonicNanos() - c) / 1e6)
                }
                // frames arrive in order: anything older than an acked frame will never be acked (the phone skips
                // acks for frames it couldn't use), so it mustn't count as backlog
                for k in captureTimes.keys where k < id && id &- k < 1_000_000 { captureTimes.removeValue(forKey: k) }
                stateLock.unlock()
            }
        case .pong:
            var r = ByteReader(p)
            if let n = r.u64() { stateLock.lock(); rttMs = Double(monotonicNanos() - n) / 1e6; stateLock.unlock() }
        case .requestKeyframe:
            Task { @MainActor in self.capture?.requestKeyframe() }
        case .requestSize:
            if let r = try? JSONDecoder().decode(SizeRequest.self, from: p) { Task { @MainActor in self.requestSize(r) } }
        case .menuPress:
            if let m = try? JSONDecoder().decode(MenuPress.self, from: p) { Task { @MainActor in if self.authenticated { self.menus.press(m) } } }
        case .jitterReport:
            stateLock.lock(); phoneReport = String(data: p, encoding: .utf8) ?? ""; stateLock.unlock()
        default: break
        }
    }

    private func refuse(_ why: String) {
        transport.send(Framing.encode(.refused, Data(why.utf8)))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in MainActor.assumeIsolated { self?.end(why) } }
    }

    private func hello(_ h: HelloInfo) {
        guard !authenticated, let service else { return }
        deviceName = h.deviceName
        switch service.pairing.check(deviceID: h.deviceID, name: h.deviceName, token: h.token, code: h.pairingCode) {
        case .refused(let why): refuse(why); return
        case .paired(let token):
            let r = PairResult(token: token, hostName: Host.current().localizedName ?? "Mac")
            transport.send(Framing.encode(.paired, (try? JSONEncoder().encode(r)) ?? Data()))
        case .known: break
        }
        authenticated = true
        HostLog.write("phone authenticated: \(h.deviceName) \(Int(h.pointsWide))×\(Int(h.pointsHigh)) pt")
        guard CGPreflightScreenCaptureAccess() else { refuse("Screen Recording isn't allowed for Portkey Host on this Mac."); return }
        if !InputInjector.isTrusted { service.sessionStats("Accessibility not allowed: the phone can watch but not control") }
        // phone window size in points, kept even and within what macOS accepts
        let w = Int(h.pointsWide.rounded()) & ~1, ht = Int(h.pointsHigh.rounded()) & ~1
        baseSize = (max(w, 800), max(ht, 568))
        if Self.screenLocked() { startLocked(); return }
        startVirtualDisplay()
    }

    /// the phone-sized virtual display, mirrored by the real ones (the normal, unlocked path)
    private func startVirtualDisplay() {
        helper.onLog = { [weak service] s in HostLog.write("display helper: \(s)"); Task { @MainActor in service?.lastEvent = "display: \(s)" } }
        helper.onEnded = { [weak self] why in Task { @MainActor in self?.end("display: \(why)") } }
        helper.onReady = { [weak self] r in Task { @MainActor in self?.displayReady(r) } }
        helper.onResized = { [weak self] r in Task { @MainActor in self?.displayResized(r) } }
        let alt = SizeRequest.halfFold
        do { try helper.start(pointsWide: baseSize.0, pointsHigh: baseSize.1, mirror: true,
                              alternates: baseSize == (alt.pointsWide, alt.pointsHigh) ? [] : [(alt.pointsWide, alt.pointsHigh)]) }
        catch { refuse(error.localizedDescription) }
    }

    // MARK: locked Mac
    // The app keeps running in the logged-in session while the Mac is locked, and can still capture the screen and
    // inject input there (spike 2026-11-17). So a locked Mac streams its real main display — no virtual display, no
    // display changes of any kind while locked — and once it's unlocked the same session switches to the phone-sized display.
    nonisolated static func screenLocked() -> Bool {
        ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
    private var lockedMode = false
    private var pendingSize: SizeRequest?          // a half-fold request that arrived while locked
    private var userActivity: IOPMAssertionID = 0
    /// counts as user activity: wakes the display and keeps the lock screen from turning it off
    private func pokeDisplay() {
        _ = IOPMAssertionDeclareUserActivity("Portkey lock-screen session" as CFString, kIOPMUserActiveLocal, &userActivity)
    }
    private func startLocked() {
        lockedMode = true
        HostLog.write("Mac is locked: streaming the lock screen")
        Task { @MainActor in
            for _ in 0 ..< 16 {
                guard !self.ended else { return }
                self.pokeDisplay()
                let main = CGMainDisplayID()
                let shareable = (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true))?.displays ?? []
                if CGDisplayIsAsleep(main) == 0, shareable.contains(where: { $0.displayID == main }), let r = Self.realDisplay(main) {
                    self.displayReady(r); return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            self.refuse("The Mac is locked and its display didn't wake up.")
        }
    }
    /// a real display at its current mode, the stream capped to a size the phone can use
    nonisolated static func realDisplay(_ id: CGDirectDisplayID) -> DisplayHelperClient.Ready? {
        guard let m = CGDisplayCopyDisplayMode(id) else { return nil }
        // the lock screen only needs to be readable: cap the stream at 1920×1200. A 5K-backed ultrawide (5120×2160)
        // at 3200 px wide froze the phone's picture; the lock screen's moving wallpaper also costs ~20 Mb/s at 3K
        var pw = m.pixelWidth, ph = m.pixelHeight
        let scale = min(1, min(1920 / Double(pw), 1200 / Double(ph)))
        pw = Int(Double(pw) * scale); ph = Int(Double(ph) * scale)
        return .init(displayID: id, pointsWide: m.width, pointsHigh: m.height, pixelsWide: pw & ~1, pixelsHigh: ph & ~1)
    }

    private func displayReady(_ r: DisplayHelperClient.Ready) {
        guard !ended, let service else { return }
        HostLog.write("display ready: \(r.pointsWide)×\(r.pointsHigh) pt, \(r.pixelsWide)×\(r.pixelsHigh) px")
        injector.displayID = r.displayID
        if live {
            // already streaming (the lock screen): switch the picture over to the new display in this session
            menus.refresh()
            Task { @MainActor in
                await self.startCapture(r)
                if let p = self.pendingSize { self.pendingSize = nil; self.requestSize(p) }
            }
            return
        }
        Task { @MainActor in
            guard await self.startCapture(r) else { return }
            self.activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                                                                   reason: "Portkey session")
            let awdlOff = service.awdlOffDuringSession && self.awdl.disableForSession()
            self.live = true
            self.menus.onUpdate = { [transport] m in transport.send(Framing.encode(.menuShortcuts, (try? JSONEncoder().encode(m)) ?? Data())) }
            self.menus.start()
            HostLog.write("streaming (AWDL \(awdlOff ? "off" : "unchanged"))")
            service.sessionLive(self.deviceName)
            self.statsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        }
    }

    /// System Settings › Trackpad › Point & Click › Dragging style (com.apple.AppleMultitouchTrackpad)
    nonisolated static func trackpadPref(_ key: String) -> Bool {
        for domain in ["com.apple.AppleMultitouchTrackpad", "com.apple.driver.AppleBluetoothMultitouch.trackpad"] {
            if let v = CFPreferencesCopyValue(key as CFString, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Int { return v != 0 }
            if let v = CFPreferencesCopyAppValue(key as CFString, domain as CFString) as? Int { return v != 0 }
        }
        return false
    }
    /// (Re)starts capture + encoding at the display's current size and tells the phone.
    @discardableResult
    private func startCapture(_ r: DisplayHelperClient.Ready) async -> Bool {
        capture?.stop()
        currentSize = (r.pointsWide, r.pointsHigh)
        let enc = CaptureEncoder(displayID: r.displayID, pixelsWide: r.pixelsWide, pixelsHigh: r.pixelsHigh)
        enc.onConfig = { [transport] cfg in transport.send(Framing.encode(.videoConfig, cfg)) }
        enc.bitrate = bitrate
        graceUntil = monotonicNanos() + 3_000_000_000
        enc.onFrame = { [weak self, transport, weak enc] h, nal in
            guard let self else { return }
            self.stateLock.lock()
            let now = monotonicNanos()
            let oldest = self.captureTimes.values.min()
            let limit: UInt64 = now < self.graceUntil ? 1_500_000_000 : 400_000_000
            let backedUp = oldest.map { now &- $0 > limit } ?? false
            if backedUp || (self.skipping && !h.isKeyframe) {
                // don't add to the pile; once it drains, restart from a keyframe (the phone can't decode across a gap)
                if !self.skipping { self.skipping = true }
                self.droppedFrames += 1
                let drained = !backedUp
                self.stateLock.unlock()
                // restart from a keyframe, but at most one every 2 s: each keyframe is big and a burst of them
                // backs the link up again
                if drained, now &- self.lastForcedKey > 2_000_000_000 { self.lastForcedKey = now; enc?.requestKeyframe() }
                return
            }
            self.skipping = false
            let typical = max(8_000, (enc?.bitrate ?? 4_000_000) / 8 / 60)                  // bytes in an average frame
            if !h.isKeyframe, nal.count > typical * 4 { self.lastBigFrame = now; self.refreshPending = true }
            if h.isKeyframe { self.refreshPending = false }
            if self.refreshPending, now &- self.lastBigFrame > 350_000_000, nal.count < typical * 2,
               now &- self.lastForcedKey > 1_000_000_000 {
                self.refreshPending = false; self.lastForcedKey = now; enc?.requestKeyframe()
            }
            self.captureTimes[h.frameId] = h.captureNanos
            if self.captureTimes.count > 600 { self.captureTimes.removeAll() }
            self.sentFrames += 1; self.sentBytes += nal.count
            self.stateLock.unlock()
            transport.sendFrame(h, nal)
        }
        capture = enc
        let info = SessionInfo(pointsWide: r.pointsWide, pointsHigh: r.pointsHigh, pixelsWide: r.pixelsWide, pixelsHigh: r.pixelsHigh,
                               mode: lockedMode ? "locked" : "mirror", transport: transport.kind.rawValue,
                               tapToDrag: Self.trackpadPref("Dragging"), dragLock: Self.trackpadPref("DragLock"))
        transport.send(Framing.encode(.sessionInfo, (try? JSONEncoder().encode(info)) ?? Data()))
        do { try await enc.start(); return true }
        catch { refuse("Capture failed: \(error.localizedDescription)"); return false }
    }

    private func requestSize(_ r: SizeRequest) {
        guard live, !ended else { return }
        guard !lockedMode, !Self.screenLocked() else { pendingSize = r; HostLog.write("resize deferred: the Mac is locked"); return }
        // only the sizes registered with the helper: the phone's own size, or the half-fold minimum
        let want = (r.pointsWide, r.pointsHigh) == (SizeRequest.halfFold.pointsWide, SizeRequest.halfFold.pointsHigh)
            ? (r.pointsWide, r.pointsHigh) : baseSize
        guard want != currentSize else { return }
        HostLog.write("resize requested: \(want.0)×\(want.1) pt")
        helper.setMode(want.0, want.1)
    }

    private func displayResized(_ r: DisplayHelperClient.Ready) {
        guard !ended else { return }
        HostLog.write("display resized: \(r.pointsWide)×\(r.pointsHigh) pt")
        Task { @MainActor in await self.startCapture(r) }
    }

    // TCP retransmits for this app (nettop), logged every 30 s: tells whether QUIC would help on this path. TCP only
    // hurts when segments are retransmitted (every frame behind a lost one waits); ~0 retransmits = QUIC buys nothing
    private var tickCount = 0
    private var lastTCP: (out: Int, retx: Int)?
    private func logRetransmits() {
        let pid = ProcessInfo.processInfo.processIdentifier
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
            p.arguments = ["-P", "-L", "1", "-n", "-x", "-p", "\(pid)", "-J", "bytes_out,re-tx"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            // header ",bytes_out,re-tx," then "Portkey Host.<pid>,<out>,<retx>,"
            guard let line = String(decoding: data, as: UTF8.self).split(separator: "\n").last(where: { $0.contains(".\(pid),") }) else { return }
            let f = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3, let out = Int(f[1]), let retx = Int(f[2]) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                if let l = self.lastTCP, out > l.out {
                    let dOut = out - l.out, dRe = max(0, retx - l.retx)
                    HostLog.write(String(format: "tcp: %d KB sent, %d KB retransmitted (%.2f%%) in the last 30 s",
                                         dOut / 1024, dRe / 1024, Double(dRe) * 100 / Double(dOut)))
                }
                self.lastTCP = (out, retx)
            }
        }
    }

    private func tick() {
        tickCount += 1
        if tickCount % 15 == 1 { logRetransmits() }
        var w = ByteWriter(); w.u64(monotonicNanos()); transport.send(Framing.encode(.ping, w.data))
        stateLock.lock()
        let silentFor = Double(monotonicNanos() - lastHeard) / 1e9
        stateLock.unlock()
        // the phone answers pings and acks frames; 6 s of silence = it's gone (backgrounded, out of range, half-open TCP)
        if silentFor > 6 { end(String(format: "no word from the phone for %.0f s", silentFor)); return }
        if lockedMode {
            if !Self.screenLocked() {
                // unlocked: bring up the phone-sized display; the lock-screen stream keeps going until it's ready
                HostLog.write("Mac unlocked: switching to the phone-sized display")
                lockedMode = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    MainActor.assumeIsolated { if let self, !self.ended, !Self.screenLocked() { self.startVirtualDisplay() } else { self?.lockedMode = true } }
                }
            } else {
                pokeDisplay()
            }
        }
        stateLock.lock()
        let lat = latencies.sorted(); latencies = []
        let raw = rawLatencies.sorted(); rawLatencies = []
        let inGrace = monotonicNanos() < graceUntil
        let fps = Double(sentFrames) / 2, mbps = Double(sentBytes) * 8 / 2e6; sentFrames = 0; sentBytes = 0
        let rtt = rttMs, report = phoneReport
        stateLock.unlock()
        let p50 = lat.isEmpty ? Double.nan : lat[lat.count / 2], p95 = lat.isEmpty ? Double.nan : lat[min(lat.count - 1, lat.count * 95 / 100)]
        stateLock.lock(); let dropped = droppedFrames; droppedFrames = 0; stateLock.unlock()
        if !inGrace {
            adaptBitrate(dropped: dropped, p50: raw.isEmpty ? .nan : raw[raw.count / 2],
                         p95: raw.isEmpty ? .nan : raw[min(raw.count - 1, raw.count * 95 / 100)])
        }
        let encode = (capture?.drainEncodeStats() ?? []).sorted()
        let e50 = encode.isEmpty ? Double.nan : encode[encode.count / 2]
        service?.sessionStats(String(format: "%.0f fps · %.1f of %.1f Mb/s · RTT %.0f ms · latency %.0f / %.0f ms · encode %.0f ms",
                                     fps, mbps, Double(bitrate) / 1e6, rtt, p50, p95, e50) + (report.isEmpty ? "" : "\n" + report))
    }

    /// lower the bitrate fast when frames had to be skipped or latency climbs; raise it slowly while the link keeps up
    private func adaptBitrate(dropped: Int, p50: Double, p95: Double) {
        let before = bitrate
        // judge capture→ack delay against this path's own normal (5G/guest Wi-Fi + Tailscale ≈ 130–160 ms when
        // fine, home Wi-Fi ≈ 15 ms): the 25th percentile of the last ~30 s of p50s, so one lucky reading can't drag
        // the normal down and pin the bitrate at the minimum
        if !p50.isNaN, p50 > 0 { recentP50.append(p50); if recentP50.count > 15 { recentP50.removeFirst() } }
        let sortedP50 = recentP50.sorted()
        let floor = sortedP50.isEmpty ? 0 : sortedP50[sortedP50.count / 4]
        let slack = max(80, floor * 0.5)
        if dropped > 3 || (!p50.isNaN && p50 > floor + slack) {
            bitrate = max(Self.minBitrate, bitrate * 3 / 5)
        } else if !p95.isNaN && p95 < floor + slack / 2 && dropped == 0 {
            bitrate = min(Self.maxBitrate, bitrate * 13 / 10)
        }
        if bitrate != before {
            capture?.bitrate = bitrate
            if dropped > 0 || bitrate < before {
                HostLog.write(String(format: "link: %d frames skipped, latency p50 %.0f ms (floor %.0f) → bitrate %.1f Mb/s", dropped, p50, floor, Double(bitrate) / 1e6))
            }
        }
    }

    func end(_ why: String) {
        guard !ended else { return }
        ended = true
        statsTimer?.invalidate()
        injector.releaseAll()
        menus.stop()
        capture?.stop(); capture = nil
        helper.stop()
        awdl.restore()
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        transport.close(why)
        service?.sessionEnded(why)
    }
}
