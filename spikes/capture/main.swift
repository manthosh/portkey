// Capture spike: phone-sized virtual display (guarded, same identity as the display spike) → ScreenCaptureKit → VideoToolbox HEVC.
// Runs ~6 s of an animated test window on the virtual display, prints capture fps, encode latency and bitrate, saves one frame.
import AppKit
import ScreenCaptureKit
import VideoToolbox
import CoreImage

setvbuf(stdout, nil, _IONBF, 0)
let W = 951, H = 537                        // points; backing is 2x
let T0 = CACurrentMediaTime()
func ms() -> String { String(format: "%6.0f ms", (CACurrentMediaTime() - T0) * 1000) }
func log(_ s: String) { print("[\(ms())] \(s)") }
let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSTemporaryDirectory())

// ---------- guards ----------
func locked() -> Bool {
    let d = CGSessionCopyCurrentDictionary() as? [String: Any]
    return (d?["CGSSessionScreenIsLocked"] as? Bool) ?? false
}
if locked() { log("refusing: screen is locked"); exit(5) }
if !CGPreflightScreenCaptureAccess() {
    log("no Screen Recording permission — requesting (allow it in System Settings, then run again)")
    _ = CGRequestScreenCaptureAccess()
    exit(6)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let mainID = CGMainDisplayID()
var vd: CGVirtualDisplay?
var vid: CGDirectDisplayID = 0
var armed = false

func bad() -> Bool { CGMainDisplayID() != mainID || CGDisplayIsInMirrorSet(mainID) != 0 || (vid != 0 && CGDisplayIsInMirrorSet(vid) != 0) }
func finish(_ why: String, _ code: Int32) -> Never {
    log("TEARDOWN: \(why)"); vd = nil; exit(code)          // process exit removes the display
}
func pump(_ s: Double) {
    let t = CACurrentMediaTime()
    while CACurrentMediaTime() - t < s {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        if armed && bad() { finish("watchdog: main display or mirroring changed", 2) }
    }
}

// ---------- virtual display ----------
let d = CGVirtualDisplayDescriptor()
d.name = "Remote Mac (spike)"; d.vendorID = 0xEEEE; d.productID = 0x1236; d.serialNum = 4
d.maxPixelsWide = 4096; d.maxPixelsHigh = 4096; d.sizeInMillimeters = CGSize(width: 150, height: 85)
d.queue = DispatchQueue.main
vd = CGVirtualDisplay(descriptor: d)
guard let display = vd else { log("FAIL: virtual display init"); exit(1) }
vid = display.displayID
let s = CGVirtualDisplaySettings(); s.hiDPI = 1
s.modes = [CGVirtualDisplayMode(width: UInt32(W), height: UInt32(H), refreshRate: 60)]
display.apply(s)
pump(1.2)
if CGDisplayIsOnline(vid) == 0 { finish("display never came online", 3) }
if bad() {
    var c: CGDisplayConfigRef?; CGBeginDisplayConfiguration(&c)
    CGConfigureDisplayMirrorOfDisplay(c, vid, kCGNullDirectDisplay)
    CGConfigureDisplayMirrorOfDisplay(c, mainID, kCGNullDirectDisplay)
    CGConfigureDisplayOrigin(c, mainID, 0, 0)
    CGConfigureDisplayOrigin(c, vid, Int32(CGDisplayBounds(mainID).width), 0)
    log("guard → \(CGCompleteDisplayConfiguration(c, .forSession).rawValue)")
    pump(0.8)
    if bad() { finish("could not restore main / break mirror", 4) }
}
armed = true
let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
var modes: [CGDisplayMode] = []
var pick: CGDisplayMode?
let tm = CACurrentMediaTime()
while CACurrentMediaTime() - tm < 4 {
    modes = (CGDisplayCopyAllDisplayModes(vid, opts) as? [CGDisplayMode]) ?? []
    pick = modes.first(where: { $0.width == W && $0.height == H && $0.pixelWidth == 2 * W })
    if pick != nil { break }
    pump(0.1)
}
log("modes after \(Int((CACurrentMediaTime() - tm) * 1000)) ms: \(modes.map { "\($0.width)x\($0.height)/\($0.pixelWidth)" }.joined(separator: " "))")
if let m = pick {
    var c: CGDisplayConfigRef?; CGBeginDisplayConfiguration(&c)
    CGConfigureDisplayWithDisplayMode(c, vid, m, nil)
    log("select \(W)x\(H)@2x → \(CGCompleteDisplayConfiguration(c, .forSession).rawValue)")
} else { finish("2x mode not offered", 7) }
pump(0.6)
let b = CGDisplayBounds(vid)
log("virtual display \(vid): \(Int(b.width))x\(Int(b.height)) pt at \(Int(b.minX)),\(Int(b.minY)); px \(CGDisplayPixelsWide(vid))x\(CGDisplayPixelsHigh(vid))")

// ---------- animated test content on the virtual display ----------
guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == vid })
else { finish("no NSScreen for the virtual display", 8) }
let win = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
win.level = .floating; win.backgroundColor = NSColor(calibratedRed: 0.13, green: 0.16, blue: 0.24, alpha: 1)
win.contentView!.wantsLayer = true
let box = CALayer(); box.backgroundColor = NSColor.systemOrange.cgColor; box.frame = CGRect(x: 40, y: 200, width: 140, height: 140)
win.contentView!.layer!.addSublayer(box)
let text = CATextLayer(); text.string = "Remote Mac capture spike"; text.fontSize = 36; text.foregroundColor = .white
text.frame = CGRect(x: 40, y: 420, width: 800, height: 50); text.contentsScale = 2
win.contentView!.layer!.addSublayer(text)
win.setFrame(screen.frame, display: true); win.orderFrontRegardless()
let anim = CABasicAnimation(keyPath: "position.x"); anim.fromValue = 110; anim.toValue = CGFloat(W) - 110
anim.duration = 1.0; anim.autoreverses = true; anim.repeatCount = .infinity
box.add(anim, forKey: "move")

// ---------- encoder ----------
final class Stats { var frames = 0, encoded = 0, bytes = 0, keyframes = 0; var encodeMs: [Double] = []; var lagMs: [Double] = []; var first: CVPixelBuffer? }
let stats = Stats()
var session: VTCompressionSession?
let pxW = Int32(2 * W), pxH = Int32(2 * H)
VTCompressionSessionCreate(allocator: nil, width: pxW, height: pxH, codecType: kCMVideoCodecType_HEVC,
                           encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
                           imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                           compressionSessionOut: &session)
guard let enc = session else { finish("could not create HEVC encoder", 9) }
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AverageBitRate, value: 15_000_000 as CFNumber)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 240 as CFNumber)
VTCompressionSessionPrepareToEncodeFrames(enc)

// ---------- capture ----------
final class Out: NSObject, SCStreamOutput {
    let enc: VTCompressionSession
    init(_ e: VTCompressionSession) { enc = e }
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let px = CMSampleBufferGetImageBuffer(sb) else { return }
        stats.frames += 1
        if let dt = att[.displayTime] as? UInt64 {
            var tb = mach_timebase_info(); mach_timebase_info(&tb)
            let lag = Double(Int64(bitPattern: mach_absolute_time() &- dt)) * Double(tb.numer) / Double(tb.denom) / 1e6
            stats.lagMs.append(lag)
        }
        if stats.first == nil { stats.first = px }
        let t = CACurrentMediaTime()
        VTCompressionSessionEncodeFrame(enc, imageBuffer: px, presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sb),
                                        duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { status, _, out in
            guard status == noErr, let out = out else { return }
            stats.encodeMs.append((CACurrentMediaTime() - t) * 1000)
            stats.encoded += 1; stats.bytes += CMSampleBufferGetTotalSampleSize(out)
            let notSync = ((CMSampleBufferGetSampleAttachmentsArray(out, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            if !notSync { stats.keyframes += 1 }
        }
    }
}
let out = Out(enc)
var stream: SCStream?
var done = false
Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scd = content.displays.first(where: { $0.displayID == vid }) else { log("FAIL: SCK can't see display \(vid)"); done = true; return }
        let cfg = SCStreamConfiguration()
        cfg.width = Int(pxW); cfg.height = Int(pxH)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        cfg.queueDepth = 4; cfg.showsCursor = true
        let st = SCStream(filter: SCContentFilter(display: scd, excludingWindows: []), configuration: cfg, delegate: nil)
        try st.addStreamOutput(out, type: .screen, sampleHandlerQueue: DispatchQueue(label: "capture"))
        try await st.startCapture()
        stream = st
        log("capture started: \(cfg.width)x\(cfg.height) HEVC 15 Mb/s target")
    } catch { log("FAIL: \(error)"); done = true }
}

pump(1.5)                     // warm-up
let f0 = stats.frames, e0 = stats.encoded, b0 = stats.bytes, t0 = CACurrentMediaTime()
pump(5.0)
let secs = CACurrentMediaTime() - t0
func pct(_ a: [Double], _ p: Double) -> Double { a.isEmpty ? .nan : a.sorted()[min(a.count - 1, Int(Double(a.count) * p))] }
let enc5 = Array(stats.encodeMs.suffix(stats.encoded - e0)), lag5 = Array(stats.lagMs.suffix(stats.frames - f0))
log(String(format: "RESULT capture %.1f fps | encoded %.1f fps | encode p50 %.1f ms p95 %.1f ms | capture lag p50 %.1f ms p95 %.1f ms | %.1f Mb/s | keyframes %d",
           Double(stats.frames - f0) / secs, Double(stats.encoded - e0) / secs, pct(enc5, 0.5), pct(enc5, 0.95),
           pct(lag5, 0.5), pct(lag5, 0.95), Double(stats.bytes - b0) * 8 / secs / 1e6, stats.keyframes))

if let px = stats.first {
    let ci = CIImage(cvPixelBuffer: px)
    let url = outDir.appendingPathComponent("capture-frame.png")
    try? CIContext().writePNGRepresentation(of: ci, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    log("saved first frame → \(url.path)")
}
let sem = DispatchSemaphore(value: 0)
Task { try? await stream?.stopCapture(); sem.signal() }
pump(0.3); _ = sem.wait(timeout: .now() + 2)
win.orderOut(nil)
VTCompressionSessionInvalidate(enc)
finish("done", 0)
