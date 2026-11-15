import UIKit
import AVFoundation
import PortkeyProtocol

/// Hosts the video layer and turns the Acer touchpad + keyboard into Mac input. Everything here was proven in the spike:
///  * primary click arrives as a synthetic *direct* touch at the cursor (radius ~44.5); the 2-finger-tap stray is ~13.3
///  * secondary click is a real indirect-pointer touch with the secondary button
///  * keys come through `pressesBegan` (iOS Full Keyboard Access must be off)
///  * the keyboard's touchpad gestures are shortcuts: pinch = ⌘ + keypad ±, 3/4-finger swipe = quick ⌘←/⌘→, rotate = junk
///  * iOS keeps ⌘Tab; ⌥Tab drives the Mac app switcher instead
final class InputView: UIView, UIPointerInteractionDelegate {
    var onInput: ((InputEvent) -> Void)?
    var onToggleControls: (() -> Void)?
    var onNote: ((String) -> Void)?
    var onPointerSeen: (() -> Void)?
    private var pointerReported = false
    var videoSize: () -> CGSize = { .zero }
    var settings: () -> (scrollScale: Double, momentum: Bool, spacesSwipe: Bool, optionTab: Bool, trigger: Store.ControlsTrigger) =
        { (1, true, true, true, .longPress) }
    let videoLayer: AVSampleBufferDisplayLayer

    init(layer: AVSampleBufferDisplayLayer) {
        videoLayer = layer
        super.init(frame: .zero)
        backgroundColor = .black
        self.layer.addSublayer(layer)
        isMultipleTouchEnabled = true
        addInteraction(UIPointerInteraction(delegate: self))
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []
        addGestureRecognizer(scroll)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() { super.layoutSubviews(); videoLayer.frame = bounds }
    override var canBecomeFirstResponder: Bool { true }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        for delay in [0.0, 0.3, 1.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.claimKeyboard() } }
    }
    func claimKeyboard() { if !isFirstResponder { _ = becomeFirstResponder() } }
    func pointerInteraction(_ i: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { .hidden() }

    // MARK: geometry
    private func norm(_ p: CGPoint) -> (Float, Float) {
        let vs = videoSize()
        let r = vs.width > 0 ? AVMakeRect(aspectRatio: vs, insideRect: bounds) : bounds
        return (Float(min(max((p.x - r.minX) / r.width, 0), 1)), Float(min(max((p.y - r.minY) / r.height, 0), 1)))
    }
    private func move(_ p: CGPoint) { let (x, y) = norm(p); onInput?(.move(x: x, y: y)) }
    private func button(_ b: UInt8, _ down: Bool, _ p: CGPoint) { let (x, y) = norm(p); onInput?(.button(button: b, down: down, x: x, y: y)) }

    // MARK: pointer
    private var lastHover: (p: CGPoint, t: CFTimeInterval)?
    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let p = g.location(in: self); lastHover = (p, CACurrentMediaTime()); move(p)
        if !pointerReported { pointerReported = true; onPointerSeen?() }
    }
    private func isTouchpadClick(_ t: UITouch) -> Bool {
        guard let h = lastHover, CACurrentMediaTime() - h.t < 5 else { return false }
        let p = t.location(in: self)
        return hypot(p.x - h.p.x, p.y - h.p.y) < 6 && t.majorRadius > 30
    }

    private var pressed: [ObjectIdentifier: (button: UInt8, start: CGPoint)] = [:]
    private var holdTimer: Timer?
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            claimKeyboard()
            let b: UInt8
            let p: CGPoint
            if t.type == .indirectPointer { b = (event?.buttonMask.contains(.secondary) ?? false) ? 1 : 0; p = t.location(in: self) }
            else if isTouchpadClick(t) { b = 0; p = lastHover!.p }
            else { continue }                                  // a finger on the glass: reserved for local pan/zoom (folded mode)
            pressed[ObjectIdentifier(t)] = (b, p)
            button(b, true, p)
            if b == 0, settings().trigger == .longPress { armHold(t, at: p) }
        }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where pressed[ObjectIdentifier(t)] != nil {
            let p = t.location(in: self)
            if let s = pressed[ObjectIdentifier(t)], hypot(p.x - s.start.x, p.y - s.start.y) > 8 { holdTimer?.invalidate() }
            move(p)
        }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        holdTimer?.invalidate()
        for t in touches { if let s = pressed.removeValue(forKey: ObjectIdentifier(t)) { button(s.button, false, t.location(in: self)) } }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { touchesEnded(touches, with: event) }

    /// Long-press trigger: a still click held for 0.6 s opens the controls (and lets go of the button on the Mac).
    private func armHold(_ t: UITouch, at p: CGPoint) {
        holdTimer?.invalidate()
        let id = ObjectIdentifier(t)
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            guard let self, let s = self.pressed.removeValue(forKey: id) else { return }
            self.button(s.button, false, s.start)
            self.onToggleControls?()
        }
    }

    // MARK: scroll (phases + phone-side momentum)
    private var lastTranslation = CGPoint.zero
    private var momentumLink: CADisplayLink?
    private var velocity = CGPoint.zero
    private func scroll(_ dx: CGFloat, _ dy: CGFloat, _ phase: ScrollPhase) {
        let k = CGFloat(settings().scrollScale)
        onInput?(.scroll(dx: Float(dx * k), dy: Float(dy * k), phase: phase))
    }
    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        switch g.state {
        case .began: stopMomentum(); lastTranslation = .zero; scroll(t.x, t.y, .began); lastTranslation = t
        case .changed: scroll(t.x - lastTranslation.x, t.y - lastTranslation.y, .changed); lastTranslation = t
        case .ended, .cancelled:
            scroll(0, 0, .ended)
            velocity = g.velocity(in: self)
            if settings().momentum, hypot(velocity.x, velocity.y) > 60 {
                scroll(0, 0, .momentumBegan)
                momentumLink = CADisplayLink(target: self, selector: #selector(momentumTick(_:)))
                momentumLink?.add(to: .main, forMode: .common)
            }
        default: break
        }
    }
    @objc private func momentumTick(_ l: CADisplayLink) {
        let dt = l.targetTimestamp - l.timestamp
        let decay = pow(0.998, dt * 1000)                          // UIScrollView .normal deceleration
        velocity.x *= decay; velocity.y *= decay
        if hypot(velocity.x, velocity.y) < 20 { stopMomentum(); return }
        scroll(velocity.x * dt, velocity.y * dt, .momentum)
    }
    private func stopMomentum() {
        guard momentumLink != nil else { return }
        momentumLink?.invalidate(); momentumLink = nil
        scroll(0, 0, .momentumEnded)
    }

    // MARK: keyboard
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

    private func flags() -> UInt32 { held.reduce(0) { $0 | (modBits[$1] ?? 0) } }
    private func key(_ hid: Int, _ down: Bool, _ f: UInt32) {
        guard let mac = hidToMac[hid] else { return }
        onInput?(.key(code: UInt16(mac), down: down, flags: f))
    }
    private func flushCmd() {
        cmdFlushTimer?.invalidate(); cmdFlushTimer = nil
        if let p = cmdPending { cmdPending = nil; key(p.code, true, flags()) }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses { if let k = p.key { keyChanged(k.keyCode.rawValue, true) } }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses { if let k = p.key { keyChanged(k.keyCode.rawValue, false) } }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { pressesEnded(presses, with: event) }

    private func keyChanged(_ hid: Int, _ down: Bool) {
        if down { guard held.insert(hid).inserted else { return } } else { guard held.remove(hid) != nil else { return } }
        let s = settings()
        let isArrowLR = hid == 79 || hid == 80, isArrowUD = hid == 81 || hid == 82
        if down {
            // ⌘ Esc opens the session controls (when chosen), never reaching the Mac
            if hid == 41, s.trigger == .commandEscape, held.contains(227) || held.contains(231) {
                swallowUps.insert(hid); cmdPending = nil; cmdFlushTimer?.invalidate(); onToggleControls?(); return
            }
            if cmdKeys.contains(hid) {
                cmdPending = (hid, CACurrentMediaTime()); inGestureBurst = false
                cmdFlushTimer = Timer.scheduledTimer(withTimeInterval: burstWindow, repeats: false) { [weak self] _ in self?.flushCmd() }
                return
            }
            if s.spacesSwipe, let p = cmdPending, CACurrentMediaTime() - p.at < burstWindow, isArrowLR || isArrowUD {
                cmdFlushTimer?.invalidate(); cmdFlushTimer = nil
                inGestureBurst = true; swallowUps.insert(hid)
                if isArrowLR {
                    let target = hid == 80 ? 79 : 80                       // fingers left → next Space, like a Mac trackpad
                    key(target, true, 0x40000); key(target, false, 0x40000)
                    onNote?(target == 79 ? "→ next Space" : "← previous Space")
                }
                return
            }
            if inGestureBurst && (isArrowLR || isArrowUD) { swallowUps.insert(hid); return }
            if s.optionTab, hid == 43, held.contains(226) || held.contains(230), !switcher {
                switcher = true
                key(held.contains(230) ? 230 : 226, false, 0)
                key(227, true, 0x100000)
            }
            if switcher {
                let f: UInt32 = 0x100000 | (held.contains(225) || held.contains(229) ? 0x20000 : 0)
                key(hid, true, f); swallowUps.insert(hid); key(hid, false, f)
                return
            }
            flushCmd()
            key(hid, true, flags())
        } else {
            if swallowUps.remove(hid) != nil { return }
            if switcher && (hid == 226 || hid == 230) { switcher = false; key(227, false, 0); return }
            if cmdKeys.contains(hid) {
                if inGestureBurst { inGestureBurst = false; cmdPending = nil; cmdFlushTimer?.invalidate(); return }
                flushCmd()
            }
            key(hid, false, flags())
        }
    }
}

/// HID usage (UIKeyboardHIDUsage) → macOS virtual key code (kVK_*).
let hidToMac: [Int: Int] = {
    var m: [Int: Int] = [:]
    let letters = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]   // a…z
    for (i, k) in letters.enumerated() { m[4 + i] = k }
    for (i, k) in [18, 19, 20, 21, 23, 22, 26, 28, 25, 29].enumerated() { m[30 + i] = k }                       // 1…9, 0
    for (i, k) in [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111].enumerated() { m[58 + i] = k }       // F1…F12
    m.merge([40: 36, 41: 53, 42: 51, 43: 48, 44: 49, 45: 27, 46: 24, 47: 33, 48: 30, 49: 42, 51: 41, 52: 39, 53: 50, 54: 43,
             55: 47, 56: 44, 57: 57, 74: 115, 75: 116, 76: 117, 77: 119, 78: 121, 79: 124, 80: 123, 81: 125, 82: 126,
             224: 59, 225: 56, 226: 58, 227: 55, 228: 62, 229: 60, 230: 61, 231: 54, 100: 10,
             // keypad; the touchpad's pinch is ⌘ + keypad ± → send ⌘= / ⌘− (zoom works almost everywhere)
             87: 24, 86: 27, 84: 75, 85: 67, 88: 76, 89: 83, 90: 84, 91: 85, 92: 86, 93: 87, 94: 88, 95: 89, 96: 91, 97: 92, 98: 82, 99: 65]) { $1 }
    return m
}()
