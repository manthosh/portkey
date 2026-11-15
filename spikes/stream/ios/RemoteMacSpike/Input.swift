import UIKit
import AVFoundation

// Phone-side input for the stream spike. Hosts the video layer and turns touchpad + keyboard input into messages:
//   30 move    f32 x, f32 y                       (normalized 0…1 within the Mac display)
//   31 button  u8 button (0 left, 1 right), u8 down, f32 x, f32 y
//   32 scroll  f32 dx, f32 dy (points), u8 phase (1 began, 2 changed, 3 ended, 4 momentum begin, 5 momentum, 6 momentum end)
//   33 key     u16 macKeyCode, u8 down, u32 flags (CGEventFlags bits — same layout as UIKeyModifierFlags)
// Remaps (from the probe): a quick ⌘ + ←/→ burst from a 3-finger swipe → ⌃←/⌃→; ⌘↑/⌘↓ inside such a burst (rotate junk) dropped.
final class InputView: UIView, UIPointerInteractionDelegate {
    var send: ((UInt8, Data) -> Void)?
    var log: ((String) -> Void)?
    var videoSize: (() -> CGSize)?
    let videoLayer: AVSampleBufferDisplayLayer

    init(layer: AVSampleBufferDisplayLayer) {
        videoLayer = layer
        super.init(frame: .zero)
        backgroundColor = .black
        layer.videoGravity = .resizeAspect
        self.layer.addSublayer(layer)
        isMultipleTouchEnabled = true

        addInteraction(UIPointerInteraction(delegate: self))           // hide the iPad-style pointer; the Mac draws its own
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        addGestureRecognizer(hover)
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []                                   // scroll events only, never finger drags
        addGestureRecognizer(scroll)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() { super.layoutSubviews(); videoLayer.frame = bounds }
    override var canBecomeFirstResponder: Bool { true }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        startKeyboard()
        // SwiftUI can hand first responder elsewhere after the connect screen goes away; keep taking it back
        for delay in [0.0, 0.3, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.claimKeyboard("appear +\(delay)s") }
        }
    }
    func claimKeyboard(_ why: String) {
        let wasKey = window?.isKeyWindow ?? false
        if isFirstResponder && wasKey { return }
        if !wasKey { window?.makeKey() }
        let ok = isFirstResponder || becomeFirstResponder()
        let wins = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
            .map { "\(type(of: $0))\($0.isKeyWindow ? "*" : "")" }.joined(separator: ",")
        print("claimKeyboard(\(why)): wasKeyWindow=\(wasKey) nowKey=\(window?.isKeyWindow ?? false) firstResponder=\(ok) windows=[\(wins)]")
        log?(ok ? "keyboard focus: ok" : "keyboard focus: FAILED")
    }
    func pointerInteraction(_ i: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { .hidden() }

    // ---------- geometry: view point → normalized point inside the aspect-fit video ----------
    private func norm(_ p: CGPoint) -> (Float, Float) {
        let vs = videoSize?() ?? .zero
        let r = vs.width > 0 ? AVMakeRect(aspectRatio: vs, insideRect: bounds) : bounds
        let x = min(max((p.x - r.minX) / r.width, 0), 1), y = min(max((p.y - r.minY) / r.height, 0), 1)
        return (Float(x), Float(y))
    }
    private func put(_ d: inout Data, _ f: Float) { var v = f.bitPattern.bigEndian; d.append(Data(bytes: &v, count: 4)) }

    private func sendMove(_ p: CGPoint) { let (x, y) = norm(p); var d = Data(); put(&d, x); put(&d, y); send?(30, d) }
    private func sendButton(_ b: UInt8, _ down: Bool, _ p: CGPoint) {
        let (x, y) = norm(p); var d = Data([b, down ? 1 : 0]); put(&d, x); put(&d, y); send?(31, d)
    }

    // ---------- pointer ----------
    private var lastHover: (p: CGPoint, t: CFTimeInterval)?
    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        if g.state == .changed || g.state == .began { let p = g.location(in: self); lastHover = (p, CACurrentMediaTime()); sendMove(p) }
    }
    // The Acer touchpad's primary click arrives as a synthetic *direct* touch at the cursor (contact radius ~44.5);
    // a two-finger tap adds a stray one with radius ~13.3. Real fingers land anywhere.
    private func isTouchpadClick(_ t: UITouch) -> Bool {
        guard let h = lastHover, CACurrentMediaTime() - h.t < 5 else { return false }
        let p = t.location(in: self)
        return hypot(p.x - h.p.x, p.y - h.p.y) < 6 && t.majorRadius > 30
    }

    private var pressed: [ObjectIdentifier: UInt8] = [:]
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            if t.type == .indirectPointer {
                claimKeyboard("pointer")
                let b: UInt8 = (event?.buttonMask.contains(.secondary) ?? false) ? 1 : 0
                pressed[ObjectIdentifier(t)] = b
                sendButton(b, true, t.location(in: self))
            } else if isTouchpadClick(t) {
                claimKeyboard("click")
                pressed[ObjectIdentifier(t)] = 0
                sendButton(0, true, lastHover!.p)
            } else {
                log?(String(format: "finger touch radius %.1f (ignored)", t.majorRadius))   // later: local pan/zoom
            }
        }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where t.type == .indirectPointer || pressed[ObjectIdentifier(t)] != nil { sendMove(t.location(in: self)) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where t.type == .indirectPointer || pressed[ObjectIdentifier(t)] != nil {
            let b = pressed.removeValue(forKey: ObjectIdentifier(t)) ?? 0
            sendButton(b, false, t.location(in: self))
        }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { touchesEnded(touches, with: event) }

    // ---------- scroll with phases + phone-side momentum ----------
    private var lastTranslation = CGPoint.zero
    private var momentum: CADisplayLink?
    private var velocity = CGPoint.zero
    private func sendScroll(_ dx: CGFloat, _ dy: CGFloat, _ phase: UInt8) {
        let k = CGFloat(UserDefaults.standard.object(forKey: "scrollScale") as? Double ?? 1.0)
        var d = Data(); put(&d, Float(dx * k)); put(&d, Float(dy * k)); d.append(phase); send?(32, d)
    }
    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            stopMomentum(sendEnd: true)
            lastTranslation = .zero
            sendScroll(t.x, t.y, 1); lastTranslation = t
        case .changed:
            sendScroll(t.x - lastTranslation.x, t.y - lastTranslation.y, 2); lastTranslation = t
        case .ended, .cancelled:
            sendScroll(0, 0, 3)
            velocity = g.velocity(in: self)
            if hypot(velocity.x, velocity.y) > 60 {
                sendScroll(0, 0, 4)
                momentum = CADisplayLink(target: self, selector: #selector(momentumTick(_:)))
                momentum?.add(to: .main, forMode: .common)
            }
        default: break
        }
    }
    @objc private func momentumTick(_ l: CADisplayLink) {
        let dt = l.targetTimestamp - l.timestamp
        let decay = pow(0.998, dt * 1000)                                  // UIScrollView .normal deceleration
        velocity.x *= decay; velocity.y *= decay
        if hypot(velocity.x, velocity.y) < 20 { stopMomentum(sendEnd: true); return }
        sendScroll(velocity.x * dt, velocity.y * dt, 5)
    }
    private func stopMomentum(sendEnd: Bool) {
        guard momentum != nil else { return }
        momentum?.invalidate(); momentum = nil
        if sendEnd { sendScroll(0, 0, 6) }
    }

    // ---------- keyboard (GameController: raw HID usages for every key, modifiers included) ----------
    private let cmdKeys: Set<Int> = [227, 231]
    private let modBits: [Int: UInt32] = [225: 0x20000, 229: 0x20000, 224: 0x40000, 228: 0x40000,
                                          226: 0x80000, 230: 0x80000, 227: 0x100000, 231: 0x100000]
    private var held: Set<Int> = []
    private var cmdPending: (code: Int, at: CFTimeInterval)?
    private var cmdFlushTimer: Timer?
    private var inGestureBurst = false
    private var switcher = false
    private var swallowUps: Set<Int> = []
    private let burstWindow: CFTimeInterval = 0.06

    func startKeyboard() { log?("keyboard: UIKit + key commands") }

    // Keys iOS keeps for itself (space, anything with ⌘ / ⌃ / ⌥) only reach us as key commands with system priority.
    private static let commandInputs: [(String, Int)] = {
        var v: [(String, Int)] = []
        for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() { v.append((String(c), 4 + i)) }
        for (i, c) in "1234567890".enumerated() { v.append((String(c), 30 + i)) }
        let punct: [(String, Int)] = [("-", 45), ("=", 46), ("[", 47), ("]", 48), ("\\", 49), (";", 51), ("'", 52), ("`", 53),
                                      (",", 54), (".", 55), ("/", 56), (" ", 44), ("\t", 43), ("\r", 40), ("\u{8}", 42)]
        v += punct
        v += [(UIKeyCommand.inputUpArrow, 82), (UIKeyCommand.inputDownArrow, 81), (UIKeyCommand.inputLeftArrow, 80),
              (UIKeyCommand.inputRightArrow, 79), (UIKeyCommand.inputEscape, 41), (UIKeyCommand.inputHome, 74),
              (UIKeyCommand.inputEnd, 77), (UIKeyCommand.inputPageUp, 75), (UIKeyCommand.inputPageDown, 78), (UIKeyCommand.inputDelete, 76)]
        return v
    }()
    private lazy var hidForInput: [String: Int] = Dictionary(Self.commandInputs.map { ($0.0, $0.1) }, uniquingKeysWith: { a, _ in a })
    override var keyCommands: [UIKeyCommand]? {
        var out: [UIKeyCommand] = []
        let combos: [UIKeyModifierFlags] = [.command, .control, .alternate, [.command, .shift], [.command, .alternate], [.command, .control],
                                            [.control, .shift], [.control, .alternate], [.alternate, .shift], [.command, .alternate, .shift],
                                            [.command, .control, .alternate]]
        for (input, _) in Self.commandInputs {
            for m in combos { out.append(command(input, m)) }
            if input == " " || input.hasPrefix("UIKeyInput") { out.append(command(input, [])); out.append(command(input, .shift)) }
        }
        return out
    }
    private func command(_ input: String, _ m: UIKeyModifierFlags) -> UIKeyCommand {
        let c = UIKeyCommand(input: input, modifierFlags: m, action: #selector(keyCommandFired(_:)))
        c.wantsPriorityOverSystemBehavior = true
        return c
    }
    private var cmdSeenAt: CFTimeInterval = 0
    @objc private func keyCommandFired(_ c: UIKeyCommand) {
        guard let input = c.input, let hid = hidForInput[input] else { print("key command: unknown input"); return }
        let f = UInt32(truncatingIfNeeded: c.modifierFlags.rawValue & 0x1E0000) & ~0x200000
        let isArrowLR = hid == 79 || hid == 80, isArrowUD = hid == 81 || hid == 82
        let sinceCmd = CACurrentMediaTime() - cmdSeenAt
        print(String(format: "key command hid %d flags %06x (%.0f ms after ⌘ press)", hid, f, sinceCmd * 1000))
        if c.modifierFlags == .command && (isArrowLR || isArrowUD) && sinceCmd < burstWindow {
            if isArrowLR {
                sendKey(hid, true, 0x40000); sendKey(hid, false, 0x40000)
                log?(hid == 80 ? "3-finger swipe → ⌃← (previous Space)" : "3-finger swipe → ⌃→ (next Space)")
            } else { log?("rotate junk dropped") }
            return
        }
        sendKey(hid, true, f); sendKey(hid, false, f)
    }

    private func flags(excluding: Int? = nil) -> UInt32 {
        held.reduce(0) { $1 == excluding ? $0 : $0 | (modBits[$1] ?? 0) }
    }
    private func sendKey(_ hid: Int, _ down: Bool, _ f: UInt32) {
        guard let mac = hidToMac[hid] else { log?("unmapped HID key \(hid)"); return }
        var d = Data(); var c = UInt16(mac).bigEndian; d.append(Data(bytes: &c, count: 2)); d.append(down ? 1 : 0)
        var fl = f.bigEndian; d.append(Data(bytes: &fl, count: 4))
        send?(33, d)
    }
    private func flushCmd() {
        cmdFlushTimer?.invalidate(); cmdFlushTimer = nil
        if let p = cmdPending { cmdPending = nil; sendKey(p.code, true, flags()) }
    }
    private func keyChanged(_ hid: Int, _ down: Bool) {
        if cmdKeys.contains(hid) && down { cmdSeenAt = CACurrentMediaTime() }
        if down { guard held.insert(hid).inserted else { return } } else { guard held.remove(hid) != nil else { return } }
        let isArrowLR = hid == 79 || hid == 80, isArrowUD = hid == 81 || hid == 82
        if down {
            if cmdKeys.contains(hid) {
                // hold ⌘ briefly: an arrow within 60 ms means a touchpad gesture, not typing
                cmdPending = (hid, CACurrentMediaTime()); inGestureBurst = false
                cmdFlushTimer = Timer.scheduledTimer(withTimeInterval: burstWindow, repeats: false) { [weak self] _ in self?.flushCmd() }
                return
            }
            if let p = cmdPending, CACurrentMediaTime() - p.at < burstWindow, isArrowLR || isArrowUD {
                cmdFlushTimer?.invalidate(); cmdFlushTimer = nil
                inGestureBurst = true; swallowUps.insert(hid)
                if isArrowLR {
                    let target = hid == 80 ? 79 : 80                     // invert: fingers left → next Space (like a Mac trackpad)
                    sendKey(target, true, 0x40000); sendKey(target, false, 0x40000)
                    log?(target == 79 ? "3-finger swipe → ⌃→ (next Space)" : "3-finger swipe → ⌃← (previous Space)")
                } else { log?("rotate junk dropped") }
                return
            }
            if inGestureBurst && (isArrowLR || isArrowUD) { swallowUps.insert(hid); return }
            // iOS keeps ⌘Tab; ⌥Tab drives the Mac app switcher instead (⌘ held for as long as ⌥ is)
            let altHeld = held.contains(226) || held.contains(230)
            if hid == 43 && altHeld && !switcher {
                switcher = true
                sendKey(held.contains(230) ? 230 : 226, false, 0)              // let go of ⌥ on the Mac
                sendKey(227, true, 0x100000)                                    // and hold ⌘ instead
                log?("⌥Tab → ⌘Tab (app switcher)")
            }
            if switcher {
                let f: UInt32 = 0x100000 | (held.contains(225) || held.contains(229) ? 0x20000 : 0)
                sendKey(hid, true, f); swallowUps.insert(hid); sendKey(hid, false, f)
                return
            }
            flushCmd()
            sendKey(hid, true, flags())
        } else {
            if swallowUps.remove(hid) != nil { return }
            if switcher && (hid == 226 || hid == 230) {                         // releasing ⌥ picks the app
                switcher = false
                sendKey(227, false, 0)
                return
            }
            if cmdKeys.contains(hid) {
                if inGestureBurst { inGestureBurst = false; cmdPending = nil; cmdFlushTimer?.invalidate(); return }
                flushCmd()
            }
            sendKey(hid, false, flags())
        }
    }
    // UIKit presses: fallback for keys GameController doesn't report; duplicates are filtered in keyChanged.
    // Not passed to super, so iOS doesn't act on them (system shortcuts like ⌘Space still win).
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses { print(String(format: "UIKit press began %d mods %d at %.3f", p.key?.keyCode.rawValue ?? -1, p.key?.modifierFlags.rawValue ?? 0, CACurrentMediaTime())); if let k = p.key { keyChanged(k.keyCode.rawValue, true) } }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses { print(String(format: "UIKit press ended %d at %.3f", p.key?.keyCode.rawValue ?? -1, CACurrentMediaTime())); if let k = p.key { keyChanged(k.keyCode.rawValue, false) } }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses { print(String(format: "UIKit press CANCELLED %d at %.3f", p.key?.keyCode.rawValue ?? -1, CACurrentMediaTime())); if let k = p.key { keyChanged(k.keyCode.rawValue, false) } }
    }
}

// HID usage (UIKeyboardHIDUsage) → macOS virtual key code (kVK_*)
let hidToMac: [Int: Int] = {
    var m: [Int: Int] = [:]
    let letters: [Int] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]   // a…z
    for (i, k) in letters.enumerated() { m[4 + i] = k }
    let digits: [Int] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]                                                      // 1…9, 0
    for (i, k) in digits.enumerated() { m[30 + i] = k }
    let fkeys: [Int] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]                                       // F1…F12
    for (i, k) in fkeys.enumerated() { m[58 + i] = k }
    let rest: [Int: Int] = [
        40: 36, 41: 53, 42: 51, 43: 48, 44: 49, 45: 27, 46: 24, 47: 33, 48: 30, 49: 42, 51: 41, 52: 39, 53: 50, 54: 43,
        55: 47, 56: 44, 57: 57, 74: 115, 75: 116, 76: 117, 77: 119, 78: 121, 79: 124, 80: 123, 81: 125, 82: 126,
        224: 59, 225: 56, 226: 58, 227: 55, 228: 62, 229: 60, 230: 61, 231: 54, 100: 10,
        // keypad; the Acer touchpad's pinch sends ⌘ + keypad +/−, so send those as ⌘= / ⌘− (zoom works almost everywhere)
        87: 24, 86: 27, 84: 75, 85: 67, 88: 76, 89: 83, 90: 84, 91: 85, 92: 86, 93: 87, 94: 88, 95: 89, 96: 91, 97: 92, 98: 82, 99: 65,
    ]
    m.merge(rest) { $1 }
    return m
}()
