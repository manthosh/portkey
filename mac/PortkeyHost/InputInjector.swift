import AppKit
import PortkeyProtocol

/// Plays the phone's input back as real macOS events on the phone display.
/// Lessons from the spike: arrows need keypad + fn flags (system hotkeys like ⌃↑ and ⌃←/→ only match with them),
/// modifiers travel as flagsChanged, scroll uses pixel units with explicit phases, click count is tracked here.
final class InputInjector {
    private let src = CGEventSource(stateID: .hidSystemState)
    private var down = [false, false]
    private var lastDown: (t: CFTimeInterval, p: CGPoint, b: Int)?
    private var clicks = 1
    private var carry = CGPoint.zero
    /// Modifier keys the phone is holding right now. Mouse and scroll events carry exactly these: left alone they pick
    /// up the HID system's modifier state, which a ⌃-flagged shortcut (e.g. the 3-finger ⌃→) can leave set — and a
    /// click with ⌃ is a right click.
    private var heldModifiers = Set<UInt16>()
    private static let modifierFlag: [UInt16: UInt64] = [55: 0x100000, 54: 0x100000, 56: 0x20000, 60: 0x20000,
                                                         58: 0x80000, 61: 0x80000, 59: 0x40000, 62: 0x40000, 63: 0x800000]
    /// Replaces only the modifier bits (device-independent 0xFF0000 and the per-side device bits), keeping the rest
    /// of what the event source set (e.g. non-coalesced) so clicks still look like a real mouse's.
    private func applyModifiers(_ e: CGEvent?) {
        guard let e else { return }
        let modifierBits: UInt64 = 0xFF0000 | 0x7F | 0x2000
        let held = heldModifiers.reduce(UInt64(0)) { $0 | (Self.modifierFlag[$1] ?? 0) }
        e.flags = CGEventFlags(rawValue: (e.flags.rawValue & ~modifierBits) | held)
    }
    var displayID: CGDirectDisplayID = 0
    var invertScroll = false

    static var isTrusted: Bool { AXIsProcessTrusted() }
    static func requestTrust() { _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }

    func handle(_ e: InputEvent) {
        switch e {
        case let .move(x, y): move(x, y)
        case let .button(b, d, x, y): button(Int(min(b, 1)), d, x, y)
        case let .scroll(dx, dy, p): scroll(dx, dy, p)
        case let .key(c, d, f): key(c, d, f)
        }
    }

    /// Releases anything still held (buttons, modifiers) — call when a session ends mid-gesture.
    func releaseAll() {
        stopRepeat()
        for b in 0 ..< 2 where down[b] { button(b, false, 0.5, 0.5) }
        for code: UInt16 in [55, 56, 58, 59, 54, 60, 61, 62] { key(code, false, 0) }
    }

    private func point(_ x: Float, _ y: Float) -> CGPoint {
        let b = CGDisplayBounds(displayID)
        return CGPoint(x: b.minX + CGFloat(min(max(x, 0), 1)) * (b.width - 1), y: b.minY + CGFloat(min(max(y, 0), 1)) * (b.height - 1))
    }
    private func move(_ x: Float, _ y: Float) {
        let type: CGEventType = down[0] ? .leftMouseDragged : down[1] ? .rightMouseDragged : .mouseMoved
        guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: point(x, y), mouseButton: down[1] && !down[0] ? .right : .left) else { return }
        applyModifiers(e)
        e.post(tap: .cghidEventTap)
    }
    private func button(_ b: Int, _ isDown: Bool, _ x: Float, _ y: Float) {
        let p = point(x, y)
        if isDown {
            let now = CACurrentMediaTime()
            if let l = lastDown, l.b == b, now - l.t < NSEvent.doubleClickInterval, hypot(l.p.x - p.x, l.p.y - p.y) < 5 { clicks += 1 } else { clicks = 1 }
            lastDown = (now, p, b)
        }
        down[b] = isDown
        let type: CGEventType = b == 0 ? (isDown ? .leftMouseDown : .leftMouseUp) : (isDown ? .rightMouseDown : .rightMouseUp)
        let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: b == 0 ? .left : .right)
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        applyModifiers(e)
        e?.post(tap: .cghidEventTap)
    }
    private func scroll(_ dx: Float, _ dy: Float, _ phase: ScrollPhase) {
        let sx = CGFloat(invertScroll ? -dx : dx) + carry.x, sy = CGFloat(invertScroll ? -dy : dy) + carry.y
        let ix = sx.rounded(.towardZero), iy = sy.rounded(.towardZero)
        carry = CGPoint(x: sx - ix, y: sy - iy)
        guard let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: Int32(iy), wheel2: Int32(ix), wheel3: 0) else { return }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        applyModifiers(e)
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(sy))
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(sx))
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(iy))
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(ix))
        switch phase {                                     // CGScrollPhase / CGMomentumScrollPhase values
        case .began: e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 1)
        case .changed: e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
        case .ended: e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 4); carry = .zero
        case .momentumBegan: e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 1)
        case .momentum: e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2)
        case .momentumEnded: e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 3); carry = .zero
        }
        e.post(tap: .cghidEventTap)
    }
    private static let fnKeys: Set<UInt16> = [115, 116, 117, 119, 121, 122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
    // Key repeat: macOS only auto-repeats keys from real keyboards, so a held key is repeated here,
    // with the Mac's own Key Repeat / Delay settings. Like a real keyboard, only the last key pressed repeats.
    private var repeatTimer: Timer?
    private var repeatCode: UInt16?
    private func startRepeat(_ code: UInt16, _ flags: UInt32) {
        stopRepeat()
        repeatCode = code
        let interval = max(NSEvent.keyRepeatInterval, 0.015)
        let t = Timer(fire: Date().addingTimeInterval(NSEvent.keyRepeatDelay), interval: interval, repeats: true) { [weak self] _ in
            self?.post(code, true, flags, autorepeat: true)
        }
        RunLoop.main.add(t, forMode: .common)
        repeatTimer = t
    }
    private func stopRepeat() { repeatTimer?.invalidate(); repeatTimer = nil; repeatCode = nil }

    private func key(_ code: UInt16, _ isDown: Bool, _ flags: UInt32) {
        let isModifier = (54 ... 63).contains(code)
        if isModifier { if isDown { heldModifiers.insert(code) } else { heldModifiers.remove(code) } }
        if isDown && !isModifier { startRepeat(code, flags) }
        else if !isDown && code == repeatCode { stopRepeat() }
        post(code, isDown, flags, autorepeat: false)
    }

    private func post(_ code: UInt16, _ isDown: Bool, _ flags: UInt32, autorepeat: Bool) {
        guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: isDown) else { return }
        if autorepeat { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        if (54 ... 63).contains(code) { e.type = .flagsChanged }
        var f = UInt64(flags) & 0x1F0000
        if (123 ... 126).contains(code) { f |= 0x200000 | 0x800000 }
        if Self.fnKeys.contains(code) { f |= 0x800000 }
        e.flags = CGEventFlags(rawValue: f)
        e.post(tap: .cghidEventTap)
    }
}
