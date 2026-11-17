// PortkeyDisplayHelper — owns the phone-sized virtual display for one session.
//
// Launched by Portkey Host:  PortkeyDisplayHelper <pointsWide> <pointsHigh> <mirror|extend> [altW altH]…
// stdout: one JSON object per line   {"event":"ready","displayID":N,"pointsWide":…,"pointsHigh":…,"pixelsWide":…,"pixelsHigh":…}
//                                     {"event":"error","message":"…"}  {"event":"log","message":"…"}  {"event":"ended","reason":"…"}
// stdin:  "mode W H" switches to one of the registered sizes (→ {"event":"resized",…});
//         "quit" — or EOF (the app went away) — restores the layout and exits.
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
// extra sizes must be in the mode list from the start: applySettings with a new list is ignored once a mode is selected
var sizes: [(Int, Int)] = [(W, H)]
var ai = 4
while ai + 1 < args.count, let w = Int(args[ai]), let h = Int(args[ai + 1]) { sizes.append((w, h)); ai += 2 }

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
        // restoring the layout while locked fails (1014) and can leave the real display mirroring nothing:
        // keep the display until the Mac is unlocked, then restore
        if vid != 0 && isLocked() {
            log("locked: keeping the display until unlock")
            while isLocked() { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 1)) }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.0))
        }
        if vid != 0 && !isLocked() {
            if mirrored { mirrored = false; _ = placeBeside() } else { _ = placeBeside() }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
        }
        emit(["event": "ended", "reason": reason])
    }
    vd = nil
    exit(code)
}

var loggedLocked = false
func pump(_ seconds: Double) {
    let until = Date(timeIntervalSinceNow: seconds)
    while Date() < until {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        if armed && layoutBroken() { end("display layout changed unexpectedly", code: 2) }
        if armed && isLocked() { if !loggedLocked { loggedLocked = true; log("session locked; keeping the display as is") } }
        else if !isLocked() { loggedLocked = false }
    }
}

// quit on "quit" or when the app's end of the pipe closes; also on SIGTERM / SIGINT
signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN); signal(SIGPIPE, SIG_IGN)
let signalSources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { end("signal \(sig)", code: 0) }
    s.resume(); return s
}
var stdinBuffer = ""
FileHandle.standardInput.readabilityHandler = { h in
    let d = h.availableData
    if d.isEmpty { h.readabilityHandler = nil; DispatchQueue.main.async { end("app went away", code: 0) }; return }
    stdinBuffer += String(decoding: d, as: UTF8.self)
    while let nl = stdinBuffer.firstIndex(of: "\n") {
        let line = String(stdinBuffer[..<nl]).trimmingCharacters(in: .whitespaces)
        stdinBuffer.removeSubrange(...nl)
        let parts = line.split(separator: " ")
        if line == "quit" { h.readabilityHandler = nil; DispatchQueue.main.async { end("quit", code: 0) }; return }
        if parts.count == 3, parts[0] == "mode", let w = Int(parts[1]), let ht = Int(parts[2]) {
            DispatchQueue.main.async { switchMode(w, ht) }
        }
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
settings.modes = sizes.map { CGVirtualDisplayMode(width: UInt32($0.0), height: UInt32($0.1), refreshRate: 60) }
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

func find2x(_ w: Int, _ h: Int) -> CGDisplayMode? {
    ((CGDisplayCopyAllDisplayModes(vid, opts) as? [CGDisplayMode]) ?? []).first { $0.width == w && $0.height == h && $0.pixelWidth == 2 * w }
}
/// Switch to another registered size (fold ↔ half-fold). Mirroring follows the virtual display's mode.
func switchMode(_ w: Int, _ h: Int) {
    guard !ending else { return }
    guard !isLocked() else { log("locked; not resizing"); return }
    guard let m = find2x(w, h) else { log("mode \(w)x\(h) not available"); return }
    armed = false
    let ok = configure("mode \(w)x\(h)") { CGConfigureDisplayWithDisplayMode($0, vid, m, nil) }
    pump(0.5)
    if mirrored && layoutBroken() {          // re-assert mirroring if the mode change disturbed it
        _ = configure("re-mirror") { c in for d in others() { CGConfigureDisplayMirrorOfDisplay(c, d, vid) } }
        pump(0.5)
    }
    armed = true
    let nb = CGDisplayBounds(vid)
    emit(["event": ok ? "resized" : "log", "message": ok ? "" : "resize failed", "displayID": Int(vid),
          "pointsWide": Int(nb.width), "pointsHigh": Int(nb.height), "pixelsWide": Int(nb.width) * 2, "pixelsHigh": Int(nb.height) * 2])
}

let b = CGDisplayBounds(vid)
emit(["event": "ready", "displayID": Int(vid), "pointsWide": Int(b.width), "pointsHigh": Int(b.height),
      "pixelsWide": CGDisplayPixelsWide(vid) * (mode2x.pixelWidth / max(mode2x.width, 1)),
      "pixelsHigh": CGDisplayPixelsHigh(vid) * (mode2x.pixelHeight / max(mode2x.height, 1)),
      "mirrored": mirrored])

while true { pump(1.0) }
