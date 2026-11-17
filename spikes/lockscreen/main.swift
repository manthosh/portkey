// Lock-screen spike: can a process in the logged-in user's session capture the screen and inject input while locked?
// Usage: lockspike <outdir> <seconds>. Every 2 s: log lock state, grab the main display with ScreenCaptureKit (PNG).
// The first time it sees the screen locked it posts one mouse move and one "x" key (no other keys) and grabs again.
import AppKit
import ScreenCaptureKit
import CoreGraphics

let out = URL(fileURLWithPath: CommandLine.arguments[1]); let total = Double(CommandLine.arguments[2]) ?? 60
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
func locked() -> Bool { ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool) ?? false }
func log(_ s: String) { let l = "\(Date()) \(s)"; print(l); fflush(stdout) }

func grab(_ tag: String) async {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ids = content.displays.map { "\($0.displayID):\($0.width)x\($0.height)" }.joined(separator: ",")
        guard let d = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { log("\(tag): no displays"); return }
        let f = SCContentFilter(display: d, excludingWindows: [])
        let c = SCStreamConfiguration(); c.width = d.width; c.height = d.height; c.showsCursor = true
        let img = try await SCScreenshotManager.captureImage(contentFilter: f, configuration: c)
        let rep = NSBitmapImageRep(cgImage: img)
        let url = out.appendingPathComponent("\(tag).png")
        try rep.representation(using: .png, properties: [:])?.write(to: url)
        // crude "is it black" check: average of a few sample pixels
        var lum = 0.0; var n = 0.0
        for y in stride(from: 0, to: rep.pixelsHigh, by: max(1, rep.pixelsHigh / 20)) { for x in stride(from: 0, to: rep.pixelsWide, by: max(1, rep.pixelsWide / 20)) {
            if let c = rep.colorAt(x: x, y: y) { lum += Double(c.redComponent + c.greenComponent + c.blueComponent) / 3; n += 1 } } }
        log("\(tag): locked=\(locked()) displays=[\(ids)] main=\(d.displayID) saved \(url.lastPathComponent) avgLum=\(String(format: "%.3f", lum / max(n, 1)))")
    } catch { log("\(tag): locked=\(locked()) capture failed: \(error.localizedDescription)") }
}

Task {
    log("start, locked=\(locked()) accessibility=\(AXIsProcessTrusted())")
    var injected = false; var i = 0
    let start = Date()
    while Date().timeIntervalSince(start) < total {
        let l = locked()
        await grab(String(format: "%03d-%@", i, l ? "locked" : "unlocked"))
        if l && !injected {
            injected = true
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let b = CGDisplayBounds(CGMainDisplayID())
            let src = CGEventSource(stateID: .hidSystemState)
            CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: b.midX + 120, y: b.midY - 80), mouseButton: .left)?.post(tap: .cghidEventTap)
            CGEvent(keyboardEventSource: src, virtualKey: 7, keyDown: true)?.post(tap: .cghidEventTap)   // "x"
            CGEvent(keyboardEventSource: src, virtualKey: 7, keyDown: false)?.post(tap: .cghidEventTap)
            log("posted mouse move + one 'x' key while locked")
            try? await Task.sleep(nanoseconds: 700_000_000)
            await grab(String(format: "%03d-after-inject", i))
        }
        i += 1
        try? await Task.sleep(nanoseconds: 2_000_000_000)
    }
    log("done"); exit(0)
}
RunLoop.main.run()
