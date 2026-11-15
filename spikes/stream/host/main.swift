// Stream spike host: guarded 951×537@2x virtual display → ScreenCaptureKit → HEVC → TCP on the Tailscale address.
// One client at a time. Prints fps, bitrate, RTT and estimated glass-to-glass-minus-display latency every 2 s.
// usage: HostSpike.app --args <tailscale-ip> <port> <seconds>
import AppKit
import Network
import ScreenCaptureKit
import VideoToolbox

setvbuf(stdout, nil, _IONBF, 0)
let args = CommandLine.arguments
let bindIP = args.count > 1 ? args[1] : "127.0.0.1"
let port = UInt16(args.count > 2 ? args[2] : "7878")!
let runSeconds = Double(args.count > 3 ? args[3] : "180")!
let W = args.count > 5 ? Int(args[4])! : 951, H = args.count > 5 ? Int(args[5])! : 669
let T0 = CACurrentMediaTime()
func log(_ s: String) { print(String(format: "[%7.1f s] ", CACurrentMediaTime() - T0) + s) }
func nanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

// ---------------- guards + virtual display (same as the capture spike) ----------------
if ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool) ?? false { log("refusing: locked"); exit(5) }
if !CGPreflightScreenCaptureAccess() { log("no Screen Recording permission"); _ = CGRequestScreenCaptureAccess(); exit(6) }
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let mainID = CGMainDisplayID()
var vd: CGVirtualDisplay?
var vid: CGDirectDisplayID = 0
var armed = false
func bad() -> Bool { CGMainDisplayID() != mainID || CGDisplayIsInMirrorSet(mainID) != 0 || (vid != 0 && CGDisplayIsInMirrorSet(vid) != 0) }
func finish(_ why: String, _ code: Int32) -> Never { log("TEARDOWN: \(why)"); vd = nil; exit(code) }
func pump(_ s: Double) {
    let t = CACurrentMediaTime()
    while CACurrentMediaTime() - t < s {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        if armed && bad() { finish("watchdog: main display or mirroring changed", 2) }
    }
}
let desc = CGVirtualDisplayDescriptor()
desc.name = "Remote Mac (spike)"; desc.vendorID = 0xEEEE; desc.productID = 0x1236; desc.serialNum = 4
desc.maxPixelsWide = 4096; desc.maxPixelsHigh = 4096; desc.sizeInMillimeters = CGSize(width: 150, height: 85)
desc.queue = DispatchQueue.main
vd = CGVirtualDisplay(descriptor: desc)
guard let display = vd else { log("FAIL: virtual display"); exit(1) }
vid = display.displayID
let settings = CGVirtualDisplaySettings(); settings.hiDPI = 1
settings.modes = [CGVirtualDisplayMode(width: UInt32(W), height: UInt32(H), refreshRate: 60)]
display.apply(settings)
pump(1.2)
if CGDisplayIsOnline(vid) == 0 { finish("display never came online", 3) }
if true {  // always place it: an untouched virtual display reported no modes
    var c: CGDisplayConfigRef?; CGBeginDisplayConfiguration(&c)
    CGConfigureDisplayMirrorOfDisplay(c, vid, kCGNullDirectDisplay)
    CGConfigureDisplayMirrorOfDisplay(c, mainID, kCGNullDirectDisplay)
    CGConfigureDisplayOrigin(c, mainID, 0, 0)
    CGConfigureDisplayOrigin(c, vid, Int32(CGDisplayBounds(mainID).width), 0)
    log("guard → \(CGCompleteDisplayConfiguration(c, .forSession).rawValue)")
    pump(0.8)
    if bad() { finish("could not restore layout", 4) }
}
armed = true
var pick: CGDisplayMode?
let tm = CACurrentMediaTime()
while pick == nil && CACurrentMediaTime() - tm < 4 {
    let modes = (CGDisplayCopyAllDisplayModes(vid, [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary) as? [CGDisplayMode]) ?? []
    pick = modes.first { $0.width == W && $0.height == H && $0.pixelWidth == 2 * W }
    if pick == nil { pump(0.1) }
}
guard let mode2x = pick else {
    let modes = (CGDisplayCopyAllDisplayModes(vid, [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary) as? [CGDisplayMode]) ?? []
    let cur = CGDisplayCopyDisplayMode(vid)
    log("current: \(cur.map { "\($0.width)x\($0.height)/\($0.pixelWidth)" } ?? "nil") bounds \(CGDisplayBounds(vid))")
    log("offered: " + modes.map { "\($0.width)x\($0.height)/\($0.pixelWidth)" }.joined(separator: " "))
    finish("2x mode not offered", 7)
}
do { var c: CGDisplayConfigRef?; CGBeginDisplayConfiguration(&c); CGConfigureDisplayWithDisplayMode(c, vid, mode2x, nil)
     log("select \(W)x\(H)@2x → \(CGCompleteDisplayConfiguration(c, .forSession).rawValue)") }
pump(0.6)

// ---------------- test content: moving box + millisecond clock ----------------
guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == vid })
else { finish("no NSScreen for virtual display", 8) }
let win = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
win.level = .floating; win.backgroundColor = NSColor(calibratedRed: 0.13, green: 0.16, blue: 0.24, alpha: 1)
win.contentView!.wantsLayer = true
let box = CALayer(); box.backgroundColor = NSColor.systemOrange.cgColor; box.frame = CGRect(x: 40, y: 160, width: 120, height: 120)
win.contentView!.layer!.addSublayer(box)
let clock = CATextLayer(); clock.fontSize = 64; clock.foregroundColor = .white; clock.contentsScale = 2
clock.font = NSFont.monospacedDigitSystemFont(ofSize: 64, weight: .medium)
clock.frame = CGRect(x: 40, y: 330, width: 860, height: 80)
win.contentView!.layer!.addSublayer(clock)
win.setFrame(screen.frame, display: true); win.orderFrontRegardless()
let anim = CABasicAnimation(keyPath: "position.x"); anim.fromValue = 100; anim.toValue = CGFloat(W) - 100
anim.duration = 1.0; anim.autoreverses = true; anim.repeatCount = .infinity
box.add(anim, forKey: "move")
let clockFmt = DateFormatter(); clockFmt.dateFormat = "HH:mm:ss.SSS"
Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in
    CATransaction.begin(); CATransaction.setDisableActions(true); clock.string = clockFmt.string(from: Date()); CATransaction.commit()
}

// ---------------- network ----------------
final class Link {
    var conn: NWConnection?
    var rttMs: Double = .nan
    var sentBytes = 0, sentFrames = 0, acks: [Double] = [], needKey = true
    var captureTimes: [UInt32: UInt64] = [:]
    let q = DispatchQueue(label: "net")

    func send(_ type: UInt8, _ payload: Data) {
        guard let c = conn else { return }
        var m = Data([type]); var len = UInt32(payload.count).bigEndian
        m.append(Data(bytes: &len, count: 4)); m.append(payload)
        sentBytes += m.count
        c.send(content: m, completion: .contentProcessed { _ in })
    }
    func readLoop(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] h, _, done, err in
            guard let self, let h, h.count == 5, err == nil, !done else { self?.drop("receive ended"); return }
            let type = h[h.startIndex]
            let len = Int(h.subdata(in: h.startIndex + 1 ..< h.startIndex + 5).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            c.receive(minimumIncompleteLength: len, maximumLength: len) { p, _, _, _ in
                let p = p ?? Data()
                let now = nanos()
                if type == 10, p.count >= 4 {
                    let id = p.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
                    if let cap = self.captureTimes.removeValue(forKey: id) {
                        let ms = Double(now - cap) / 1e6 - (self.rttMs.isNaN ? 0 : self.rttMs / 2)
                        self.acks.append(ms)
                    }
                } else if type == 21 {
                    log("phone jitter: " + (String(data: p, encoding: .utf8) ?? "?"))
                } else if type == 20 {
                    log("phone says: " + (String(data: p, encoding: .utf8) ?? "?"))
                } else if type == 12, p.count >= 8 {
                    let sent = p.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
                    self.rttMs = Double(now - sent) / 1e6
                }
                self.readLoop(c)
            }
        }
    }
    func drop(_ why: String) {
        q.async { if self.conn != nil { log("client gone: \(why)") }; self.conn?.cancel(); self.conn = nil; self.captureTimes = [:] }
    }
}
let link = Link()
let params = NWParameters.tcp
(params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
// Binding the listener to the Tailscale address (requiredLocalEndpoint) made every accepted connection fail with
// EADDRINUSE, so listen on the port and accept only peers from the tailnet range (100.64.0.0/10) or this Mac.
func allowed(_ e: NWEndpoint) -> Bool {
    guard case .hostPort(let h, _) = e else { return false }
    let s = "\(h)".split(separator: "%").first.map(String.init) ?? ""
    if s == bindIP || s == "127.0.0.1" || s == "::1" { return true }
    let o = s.split(separator: ".").compactMap { Int($0) }
    return o.count == 4 && o[0] == 100 && (64 ... 127).contains(o[1])
}
let interactiveVideo = args.count > 6 && args[6] == "iv"
if interactiveVideo { params.serviceClass = .interactiveVideo }
log("service class: \(interactiveVideo ? "interactiveVideo" : "default")")
let listener = try! NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
listener.newConnectionHandler = { c in
    link.q.async {
        guard allowed(c.endpoint) else { log("rejecting non-tailnet peer \(c.endpoint)"); c.cancel(); return }
        if link.conn != nil { log("rejecting second client"); c.cancel(); return }
        link.conn = c; link.needKey = true; link.acks = []
        c.stateUpdateHandler = { st in
            log("conn state: \(st)")
            switch st {
            case .ready: log("client connected: \(c.endpoint)"); link.readLoop(c)
            case .failed(let e): link.drop("failed \(e)")
            case .cancelled: break
            default: break
            }
        }
        c.start(queue: link.q)
    }
}
listener.stateUpdateHandler = { st in log("listener: \(st)") }
listener.start(queue: link.q)
let pingEvery = args.count > 7 ? Double(args[7])! : 0.5
log("ping every \(pingEvery) s")
Timer.scheduledTimer(withTimeInterval: pingEvery, repeats: true) { _ in
    var n = nanos().bigEndian
    link.q.async { link.send(4, Data(bytes: &n, count: 8)) }
}

// ---------------- encoder ----------------
var sessionOut: VTCompressionSession?
let pxW = Int32(2 * W), pxH = Int32(2 * H)
VTCompressionSessionCreate(allocator: nil, width: pxW, height: pxH, codecType: kCMVideoCodecType_HEVC,
                           encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
                           imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &sessionOut)
guard let enc = sessionOut else { finish("no HEVC encoder", 9) }
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AverageBitRate, value: 15_000_000 as CFNumber)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 600 as CFNumber)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
VTCompressionSessionPrepareToEncodeFrames(enc)

var frameId: UInt32 = 0
var encodeMs: [Double] = []
var capGap: [Double] = []
var lastCaptured: UInt64 = 0
func emit(_ sb: CMSampleBuffer, captured: UInt64, id: UInt32) {
    let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]])?.first
    let isKey = !((att?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
    guard let bb = CMSampleBufferGetDataBuffer(sb) else { return }
    var len = 0; var ptr: UnsafeMutablePointer<CChar>?
    CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr)
    let nal = Data(bytes: ptr!, count: len)
    var cfg = Data()
    if isKey, let fd = CMSampleBufferGetFormatDescription(sb) {
        var count = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        for i in 0 ..< count {
            var p: UnsafePointer<UInt8>?; var n = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            var l = UInt32(n).bigEndian; cfg.append(Data(bytes: &l, count: 4)); cfg.append(p!, count: n)
        }
    }
    link.q.async {
        guard link.conn != nil else { return }
        if link.needKey && !isKey { return }
        if isKey { link.send(1, cfg); link.needKey = false }
        var p = Data(); var i = id.bigEndian; var t = captured.bigEndian; var k: UInt8 = isKey ? 1 : 0
        p.append(Data(bytes: &i, count: 4)); p.append(Data(bytes: &t, count: 8)); p.append(Data(bytes: &k, count: 1)); p.append(nal)
        link.captureTimes[id] = captured
        link.send(2, p); link.sentFrames += 1
    }
}

// ---------------- capture ----------------
final class Out: NSObject, SCStreamOutput {
    let enc: VTCompressionSession
    init(_ e: VTCompressionSession) { enc = e }
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete, let px = CMSampleBufferGetImageBuffer(sb) else { return }
        let captured = nanos()
        if lastCaptured != 0 { capGap.append(Double(captured - lastCaptured) / 1e6) }
        lastCaptured = captured
        var force: CFDictionary?
        let wantKey = link.q.sync { link.conn != nil && link.needKey }
        if wantKey { force = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary }
        frameId &+= 1; let id = frameId
        VTCompressionSessionEncodeFrame(enc, imageBuffer: px, presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sb),
                                        duration: .invalid, frameProperties: force, infoFlagsOut: nil) { status, _, out in
            guard status == noErr, let out else { return }
            encodeMs.append(Double(nanos() - captured) / 1e6)
            emit(out, captured: captured, id: id)
        }
    }
}
let out = Out(enc)
var stream: SCStream?
Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scd = content.displays.first(where: { $0.displayID == vid }) else { log("FAIL: SCK can't see display"); return }
        let cfg = SCStreamConfiguration()
        cfg.width = Int(pxW); cfg.height = Int(pxH); cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange; cfg.queueDepth = 4; cfg.showsCursor = true
        let st = SCStream(filter: SCContentFilter(display: scd, excludingWindows: []), configuration: cfg, delegate: nil)
        try st.addStreamOutput(out, type: .screen, sampleHandlerQueue: DispatchQueue(label: "capture"))
        try await st.startCapture()
        stream = st
        log("capturing 1902x1074; listening on \(bindIP):\(port) for \(Int(runSeconds)) s")
    } catch { log("FAIL capture: \(error)") }
}

// ---------------- stats loop ----------------
func pct(_ a: [Double], _ p: Double) -> Double { a.isEmpty ? .nan : a.sorted()[min(a.count - 1, Int(Double(a.count) * p))] }
var lastBytes = 0, lastFrames = 0
let endAt = CACurrentMediaTime() + runSeconds
while CACurrentMediaTime() < endAt {
    pump(2.0)
    let (bytes, frames, acks, rtt, connected) = link.q.sync { () -> (Int, Int, [Double], Double, Bool) in
        let r = (link.sentBytes, link.sentFrames, link.acks, link.rttMs, link.conn != nil); link.acks = []; return r }
    let enc2 = encodeMs; encodeMs = []
    if connected {
        let capGaps = capGap; capGap = []
        log(String(format: "host: encode p95 %.1f max %.1f, >30ms %d | capture gap max %.1f ms, >30ms %d",
                   pct(enc2, 0.95), enc2.max() ?? .nan, enc2.filter { $0 > 30 }.count, capGaps.max() ?? .nan, capGaps.filter { $0 > 30 }.count))
        log(String(format: "sent %.1f fps %.1f Mb/s | encode p50 %.1f ms | RTT %.1f ms | latency to phone display p50 %.1f p95 %.1f ms (%d acks)",
                   Double(frames - lastFrames) / 2, Double(bytes - lastBytes) * 8 / 2 / 1e6, pct(enc2, 0.5), rtt,
                   pct(acks, 0.5), pct(acks, 0.95), acks.count))
    }
    lastBytes = bytes; lastFrames = frames
}
listener.cancel()
let sem = DispatchSemaphore(value: 0)
Task { try? await stream?.stopCapture(); sem.signal() }
pump(0.3); _ = sem.wait(timeout: .now() + 2)
finish("time up", 0)
