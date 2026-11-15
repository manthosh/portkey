// PortkeyDisplayHelper — owns the phone-sized virtual display for one session.
//
// Launched by Portkey Host:  PortkeyDisplayHelper <pointsWide> <pointsHigh> <mirror|extend>
// stdout: one JSON object per line   {"event":"ready","displayID":N,"pointsWide":…,"pointsHigh":…,"pixelsWide":…,"pixelsHigh":…}
//                                     {"event":"error","message":"…"}  {"event":"log","message":"…"}  {"event":"ended","reason":"…"}
// stdin:  "quit" — or EOF (the app went away) — restores the layout and exits.
//
// The display lives exactly as long as this process (macOS removes it when the process exits). Rules from the spikes:
//  * never create or reconfigure while the session is locked (fails with 1014, and a takeover can't be undone until unlock)
//  * a new virtual display reports no modes until a configuration transaction touches it → always place it explicitly
//  * select the W×H @ 2W×2H mode explicitly (hiDPI = 1, mode requested in points)
//  * watchdog: if main display / mirroring changes behind our back, restore and exit
//  * mirroring changes only at start and end (this Mac once panicked after repeated mirror/unmirror churn)
import AppKit

setvbuf(stdout, nil, _IONBF, 0)
func emit(_ obj: [String: Any]) {
    if let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) { print(s) }
}
func log(_ s: String) { emit(["event": "log", "message": s]) }

let args = CommandLine.arguments
guard args.count >= 3, let W = Int(args[1]), let H = Int(args[2]), W >= 320, H >= 240, W <= 2048, H <= 2048 else {
    emit(["event": "error", "message": "usage: PortkeyDisplayHelper <pointsWide> <pointsHigh> [mirror|extend]"]); exit(64)
}
let mirrorMode = (args.count > 3 ? args[3] : "mirror") == "mirror"

func isLocked() -> Bool { ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool) ?? false }
if isLocked() { emit(["event": "error", "message": "locked"]); exit(5) }

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

let originalMain = CGMainDisplayID()
var vd: CGVirtualDisplay?
var vid: CGDirectDisplayID = 0
var mirrored = false
var armed = false
var ending = false

func onlineDisplays() -> [CGDirectDisplayID] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
    CGGetOnlineDisplayList(16, &ids, &n)
    return Array(ids.prefix(Int(n)))
}
func others() -> [CGDirectDisplayID] { onlineDisplays().filter { $0 != vid } }

func layoutBroken() -> Bool {
    if mirrored { return CGMainDisplayID() != vid || others().contains { CGDisplayMirrorsDisplay($0) != vid } }
    return CGMainDisplayID() != originalMain || CGDisplayIsInMirrorSet(originalMain) != 0 || (vid != 0 && CGDisplayIsInMirrorSet(vid) != 0)
}

func configure(_ what: String, _ body: (CGDisplayConfigRef?) -> Void) -> Bool {
    var c: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&c) == .success else { log("\(what): begin failed"); return false }
    body(c)
    let r = CGCompleteDisplayConfiguration(c, .forSession)
    if r != .success { log("\(what) → \(r.rawValue)") }
    return r == .success
}

/// Real display main at (0,0), virtual display to its right, no mirroring.
func placeBeside() -> Bool {
    configure("place beside") { c in
        CGConfigureDisplayMirrorOfDisplay(c, vid, kCGNullDirectDisplay)
        for d in others() { CGConfigureDisplayMirrorOfDisplay(c, d, kCGNullDirectDisplay) }
        CGConfigureDisplayOrigin(c, originalMain, 0, 0)
        CGConfigureDisplayOrigin(c, vid, Int32(CGDisplayBounds(originalMain).width), 0)
    }
}

func end(_ reason: String, code: Int32) -> Never {
    if !ending {
        ending = true
        armed = false
        if vid != 0 && !isLocked() {
            if mirrored { mirrored = false; _ = placeBeside() } else { _ = placeBeside() }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
        }
        emit(["event": "ended", "reason": reason])
    }
    vd = nil
    exit(code)
}

func pump(_ seconds: Double) {
    let until = Date(timeIntervalSinceNow: seconds)
    while Date() < until {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        if armed && layoutBroken() { end("display layout changed unexpectedly", code: 2) }
        if armed && isLocked() { log("session locked; keeping the display as is") }
    }
}

// quit on "quit" or when the app's end of the pipe closes; also on SIGTERM / SIGINT
signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN); signal(SIGPIPE, SIG_IGN)
let signalSources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { end("signal \(sig)", code: 0) }
    s.resume(); return s
}
FileHandle.standardInput.readabilityHandler = { h in
    let d = h.availableData
    if d.isEmpty || String(data: d, encoding: .utf8)?.contains("quit") == true {
        h.readabilityHandler = nil
        DispatchQueue.main.async { end(d.isEmpty ? "app went away" : "quit", code: 0) }
    }
}

// ---- create ----
let desc = CGVirtualDisplayDescriptor()
desc.name = "Portkey"
desc.vendorID = 0xEEEE; desc.productID = 0x1236; desc.serialNum = 4      // one stable identity, so macOS remembers its placement
desc.maxPixelsWide = 4096; desc.maxPixelsHigh = 4096
desc.sizeInMillimeters = CGSize(width: Double(W) * 0.16, height: Double(H) * 0.16)
desc.queue = DispatchQueue.main
desc.terminationHandler = { _, _ in DispatchQueue.main.async { end("display terminated by the system", code: 3) } }
guard let display = CGVirtualDisplay(descriptor: desc) else { emit(["event": "error", "message": "could not create virtual display"]); exit(1) }
vd = display
vid = display.displayID
let settings = CGVirtualDisplaySettings()
settings.hiDPI = 1
settings.modes = [CGVirtualDisplayMode(width: UInt32(W), height: UInt32(H), refreshRate: 60)]
display.apply(settings)
pump(1.2)
if CGDisplayIsOnline(vid) == 0 { end("display never came online", code: 3) }

// a new virtual display has no modes until a configuration touches it — and this also undoes any first-time takeover
guard placeBeside() else { end("could not place the display", code: 4) }
pump(0.6)
if layoutBroken() { end("could not restore the real display as main", code: 4) }

// ---- 2x mode ----
var pick: CGDisplayMode?
let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
let tm = Date()
while pick == nil && Date().timeIntervalSince(tm) < 4 {
    pick = ((CGDisplayCopyAllDisplayModes(vid, opts) as? [CGDisplayMode]) ?? []).first { $0.width == W && $0.height == H && $0.pixelWidth == 2 * W }
    if pick == nil { pump(0.1) }
}
guard let mode2x = pick, configure("select 2x", { CGConfigureDisplayWithDisplayMode($0, vid, mode2x, nil) }) else { end("2x mode not offered", code: 7) }
pump(0.5)
armed = true

// ---- mirror ----
if mirrorMode {
    armed = false
    guard configure("mirror", { c in
        CGConfigureDisplayOrigin(c, vid, 0, 0)
        for d in others() { CGConfigureDisplayMirrorOfDisplay(c, d, vid) }
    }) else { end("could not enter mirror mode", code: 10) }
    pump(1.0)
    mirrored = true
    if layoutBroken() { end("mirror layout did not stick", code: 11) }
    armed = true
}

let b = CGDisplayBounds(vid)
emit(["event": "ready", "displayID": Int(vid), "pointsWide": Int(b.width), "pointsHigh": Int(b.height),
      "pixelsWide": CGDisplayPixelsWide(vid) * (mode2x.pixelWidth / max(mode2x.width, 1)),
      "pixelsHigh": CGDisplayPixelsHigh(vid) * (mode2x.pixelHeight / max(mode2x.height, 1)),
      "mirrored": mirrored])

while true { pump(1.0) }
