import UIKit
import AVFoundation
import PortkeyProtocol

/// Hosts the video layer and turns the Acer touchpad + keyboard into Mac input. Everything here was proven in the spike:
///  * primary click arrives as a synthetic *direct* touch at the cursor (radius ~44.5); the 2-finger-tap stray is ~13.3
///  * secondary click is a real indirect-pointer touch with the secondary button
///  * keys come through `pressesBegan` (iOS Full Keyboard Access must be off)
///  * the keyboard's touchpad gestures are shortcuts: pinch = ⌘ + keypad ±, 3/4-finger swipe = quick ⌘←/⌘→, rotate = junk
///  * iOS keeps ⌘Tab and ⌘Space; ⌥Tab drives the Mac app switcher and ⌥Space opens the Mac's Spotlight instead
final class InputView: UIView, UIPointerInteractionDelegate, UIScrollViewDelegate {
    var onInput: ((InputEvent) -> Void)?
    var onToggleControls: (() -> Void)?
    var onNote: ((String) -> Void)?
    var onPointerSeen: (() -> Void)?
    private var pointerReported = false

    /// Touch mode: the screen is a trackpad (drag = move, tap = click, two-finger tap = right click,
    /// two-finger drag = scroll, touch-pause-drag = drag). For when the Acer keyboard isn't around.
    var touchMode = false { didSet { resetFingers(); setNeedsLayout(); reportSplit() } }

    /// Half-fold laptop layout (iOS 27.1 hinge API): in portrait with touch controls on and the hinge partially open,
    /// the Mac goes in the top half and the bottom half is a touchpad surface.
    var onSplitChange: ((Bool) -> Void)?
    private(set) var hingeStatus = "unknown"
    private var halfFolded = false { didSet { if halfFolded != oldValue { setNeedsLayout(); reportSplit() } } }
    var isSplit: Bool { touchMode && halfFolded && bounds.height > bounds.width }
    private var lastReportedSplit = false
    private func reportSplit() { let s = isSplit; if s != lastReportedSplit { lastReportedSplit = s; onSplitChange?(s) } }
    private let padView: UIView = {
        let v = UIView(); v.isUserInteractionEnabled = false; v.isHidden = true
        v.backgroundColor = UIColor(white: 1, alpha: 0.06); v.layer.cornerRadius = 22; v.layer.cornerCurve = .continuous
        v.layer.borderColor = UIColor(white: 1, alpha: 0.12).cgColor; v.layer.borderWidth = 1
        let l = UILabel(); l.text = "Touchpad"; l.textColor = UIColor(white: 1, alpha: 0.35); l.font = .preferredFont(forTextStyle: .footnote)
        l.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(l)
        NSLayoutConstraint.activate([l.centerXAnchor.constraint(equalTo: v.centerXAnchor), l.topAnchor.constraint(equalTo: v.topAnchor, constant: 12)])
        return v
    }()
    private let softKeyboard = SoftKeyboardView()
    private lazy var inlineKeyRow: UIView = softKeyboard.makeKeyRow()
    private var lastLayoutSize = CGSize.zero
    var softKeyboardVisible: Bool { softKeyboard.isFirstResponder }
    var onSoftKeyboardChange: ((Bool) -> Void)?
    func showSoftKeyboard(_ show: Bool) {
        if show { panelShown = false; _ = softKeyboard.becomeFirstResponder() } else { _ = softKeyboard.resignFirstResponder(); claimKeyboard() }
        onSoftKeyboardChange?(show)
    }
    var videoSize: () -> CGSize = { .zero }
    var settings: () -> (scrollScale: Double, momentum: Bool, spacesSwipe: Bool, optionTab: Bool, trigger: Store.ControlsTrigger) =
        { (1, true, true, true, .longPress) }
    let videoLayer: AVSampleBufferDisplayLayer

    init(layer: AVSampleBufferDisplayLayer) {
        videoLayer = layer
        super.init(frame: .zero)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrameChanged(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrameChanged(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
        backgroundColor = .black
        clipLayer.masksToBounds = true
        clipLayer.addSublayer(layer)
        self.layer.addSublayer(clipLayer)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pinch.cancelsTouchesInView = false
        addGestureRecognizer(pinch)
        isMultipleTouchEnabled = true
        addInteraction(UIPointerInteraction(delegate: self))
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []
        addGestureRecognizer(scroll)
        addSubview(padView)
        if #available(iOS 27.1, *) {
            addInteraction(UIHingeInteraction { [weak self] _, update in
                guard let self, let h = update.hinge else { return }
                switch h.status {
                case .partiallyOpen: self.hingeStatus = String(format: "half-open %.0f°", h.angle)
                case .fullyOpen: self.hingeStatus = "open"
                case .closed: self.hingeStatus = "closed"
                default: self.hingeStatus = "unknown"
                }
                self.halfFolded = h.status == .partiallyOpen
            })
        }
        softKeyboard.frame = CGRect(x: 0, y: 0, width: 1, height: 1); softKeyboard.alpha = 0.01
        addSubview(softKeyboard)
        softKeyboard.onKey = { [weak self] hid, flags in
            guard let self, let mac = hidToMac[hid] else { return }
            let f = flags | self.flags()
            self.onInput?(.key(code: UInt16(mac), down: true, flags: f)); self.onInput?(.key(code: UInt16(mac), down: false, flags: f))
        }
        softKeyboard.onHardwarePress = { [weak self] hid, down in self?.keyChanged(hid, down) }
        softKeyboard.onDone = { [weak self] in self?.showSoftKeyboard(false) }
    }
    required init?(coder: NSCoder) { fatalError() }
    // MARK: zoom & pan (pinch on the glass; the view follows the Mac cursor)
    private let clipLayer = CALayer()
    private var zoom: CGFloat = 1
    private var viewCenter = CGPoint(x: 0.5, y: 0.5)       // normalized point of the Mac screen at the middle of the view
    private var pinchStart: (zoom: CGFloat, anchor: CGPoint)?
    private var pinchEngaged = false

    private func layoutVideo() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let a = clipLayer.bounds
        let vs = videoSize()
        let base = vs.width > 0 ? AVMakeRect(aspectRatio: vs, insideRect: a) : a
        let w = base.width * zoom, h = base.height * zoom
        func axis(_ size: CGFloat, _ avail: CGFloat, _ c: CGFloat, _ baseOrigin: CGFloat) -> CGFloat {
            if size <= avail + 0.5 { return zoom <= 1.001 ? baseOrigin : (avail - size) / 2 }
            return min(0, max(avail - size, avail / 2 - c * size))
        }
        let x = axis(w, a.width, viewCenter.x, base.minX), y = axis(h, a.height, viewCenter.y, base.minY)
        videoLayer.frame = CGRect(x: x, y: y, width: w, height: h)
        CATransaction.commit()
    }
    /// keeps the cursor inside the middle of the view while zoomed
    private func follow() {
        guard zoom > 1.01 else { return }
        let f = videoLayer.frame, a = clipLayer.bounds
        let p = CGPoint(x: f.minX + cursor.x * f.width, y: f.minY + cursor.y * f.height)
        let mx = a.width * 0.15, my = a.height * 0.15
        var dx: CGFloat = 0, dy: CGFloat = 0
        if p.x < mx { dx = p.x - mx } else if p.x > a.width - mx { dx = p.x - (a.width - mx) }
        if p.y < my { dy = p.y - my } else if p.y > a.height - my { dy = p.y - (a.height - my) }
        guard dx != 0 || dy != 0 else { return }
        viewCenter.x = min(max(viewCenter.x + dx / f.width, 0), 1); viewCenter.y = min(max(viewCenter.y + dy / f.height, 0), 1)
        layoutVideo()
    }
    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        let loc = g.location(in: self)
        switch g.state {
        case .began:
            let r = videoRect
            pinchStart = (zoom, CGPoint(x: (loc.x - r.minX) / r.width, y: (loc.y - r.minY) / r.height))
            pinchEngaged = false
        case .changed:
            guard let st = pinchStart else { return }
            if !pinchEngaged {
                guard abs(log(g.scale)) > 0.08 else { return }        // small changes stay a two-finger scroll
                pinchEngaged = true
                if touchScrolling { scroll(0, 0, .ended); touchScrolling = false }
            }
            zoom = min(max(st.zoom * g.scale, 1), 4)
            // keep the point under the fingers where it is
            let a = clipLayer.frame
            let base = videoSize().width > 0 ? AVMakeRect(aspectRatio: videoSize(), insideRect: CGRect(origin: .zero, size: a.size)) : CGRect(origin: .zero, size: a.size)
            let w = base.width * zoom, h = base.height * zoom
            let local = CGPoint(x: loc.x - a.minX, y: loc.y - a.minY)
            viewCenter.x = min(max(st.anchor.x + (a.width / 2 - local.x) / w, 0), 1)
            viewCenter.y = min(max(st.anchor.y + (a.height / 2 - local.y) / h, 0), 1)
            layoutVideo()
        default:
            if zoom < 1.08 { zoom = 1; viewCenter = CGPoint(x: 0.5, y: 0.5); layoutVideo(); if panMode { setPanMode(false) } }
            pinchStart = nil
            DispatchQueue.main.async { self.pinchEngaged = false }
        }
    }

    /// top of the on-screen keyboard (incl. its key row) in view coordinates; nil when it's hidden
    private var keyboardTop: CGFloat?
    @objc private func keyboardFrameChanged(_ n: Notification) {
        var top: CGFloat? = nil
        if n.name != UIResponder.keyboardWillHideNotification, softKeyboard.isFirstResponder,
           let f = (n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue, let w = window {
            let r = convert(w.convert(f, from: nil), from: w)
            if r.height > 0, r.minY < bounds.maxY { top = r.minY }
        }
        if top != keyboardTop { keyboardTop = top; setNeedsLayout() }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if isSplit {
            let hinge = bounds.midY
            clipLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: hinge - 4)
            if let kb = keyboardTop, kb < hinge + 140 {
                // the keyboard covers the touchpad: its extra keys go in the bottom screen above it, and the Mac's
                // half becomes the touchpad (touch mode reads fingers anywhere)
                if inlineKeyRow.superview == nil { addSubview(inlineKeyRow); inlineKeyRow.translatesAutoresizingMaskIntoConstraints = true }
                let rowY = max(hinge + 6, min(kb - 50, hinge + 20))
                let rowW = min(bounds.width - 20, SoftKeyboardView.rowMaxWidth)
                inlineKeyRow.frame = CGRect(x: (bounds.width - rowW) / 2, y: rowY, width: rowW, height: 40)
                inlineKeyRow.isHidden = false
                padView.isHidden = true
                shortcutBar.isHidden = true
            } else {
                inlineKeyRow.isHidden = true
                clipLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: hinge - 4)
                let bottomInset = max(safeAreaInsets.bottom, 12)
                // shortcut bar across the top of the bottom half; the touchpad gets the rest
                if shortcutBar.superview == nil { addSubview(shortcutBar) }
                let barW = min(bounds.width - 28, 560)
                shortcutBar.frame = CGRect(x: (bounds.width - barW) / 2, y: hinge + 12, width: barW, height: 52)
                shortcutBar.isHidden = !showHalfFoldBar
                let padTop = showHalfFoldBar ? shortcutBar.frame.maxY + 10 : hinge + 14
                padView.frame = CGRect(x: 14, y: padTop, width: bounds.width - 28, height: bounds.maxY - padTop - bottomInset - 56)
                padView.isHidden = false
            }
        } else {
            inlineKeyRow.isHidden = true
            shortcutBar.isHidden = true
            clipLayer.frame = keyboardTop.map { CGRect(x: 0, y: 0, width: bounds.width, height: max($0 - 4, 100)) } ?? bounds
            padView.isHidden = true
        }
        CATransaction.commit()
        layoutPanel()
        layoutSwitcherBar()
        softKeyboard.useAccessory = !isSplit
        // iOS drops the keyboard's accessory row when the window changes size with the keyboard up (fold/unfold,
        // rotation); reload it so the key row comes back
        if bounds.size != lastLayoutSize {
            lastLayoutSize = bounds.size
            if softKeyboard.isFirstResponder { DispatchQueue.main.async { [weak self] in self?.softKeyboard.reloadInputViews() } }
        }
        layoutVideo()
        reportSplit()
    }
    /// Where the Mac's picture is, in view coordinates (zoomed and panned inside the clipping area).
    private var videoRect: CGRect { videoLayer.frame.offsetBy(dx: clipLayer.frame.minX, dy: clipLayer.frame.minY) }
    /// call when the Mac's picture size changes (e.g. half-fold resize)
    func videoSizeChanged() { layoutVideo() }
    override var canBecomeFirstResponder: Bool { true }
    /// no iOS 3-finger undo/redo/copy/paste: three fingers belong to the Mac
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        for delay in [0.0, 0.3, 1.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.claimKeyboard() } }
    }
    func claimKeyboard() { if !isFirstResponder && !softKeyboard.isFirstResponder { _ = becomeFirstResponder() } }
    func pointerInteraction(_ i: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { .hidden() }

    // MARK: geometry
    private func norm(_ p: CGPoint) -> (Float, Float) {
        let r = videoRect
        return (Float(min(max((p.x - r.minX) / r.width, 0), 1)), Float(min(max((p.y - r.minY) / r.height, 0), 1)))
    }
    private var cursor = CGPoint(x: 0.5, y: 0.5)                    // normalized, last position sent
    private func move(_ p: CGPoint) { let (x, y) = norm(p); cursor = CGPoint(x: CGFloat(x), y: CGFloat(y)); onInput?(.move(x: x, y: y)); follow() }
    private func moveBy(_ d: CGPoint) {
        let r = videoRect
        let speed: CGFloat = 1.6
        cursor.x = min(max(cursor.x + d.x * speed / r.width, 0), 1); cursor.y = min(max(cursor.y + d.y * speed / r.height, 0), 1)
        onInput?(.move(x: Float(cursor.x), y: Float(cursor.y)))
        follow()
    }
    private func buttonAtCursor(_ b: UInt8, _ down: Bool) { onInput?(.button(button: b, down: down, x: Float(cursor.x), y: Float(cursor.y))); clickedDuringSwitcher(down) }
    private func button(_ b: UInt8, _ down: Bool, _ p: CGPoint) { let (x, y) = norm(p); onInput?(.button(button: b, down: down, x: x, y: y)); clickedDuringSwitcher(down) }
    private func clickedDuringSwitcher(_ down: Bool) {
        guard switcherActive, !down else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.switcherEnd(cancel: false) }
    }

    // MARK: pointer
    private var lastHover: (p: CGPoint, t: CFTimeInterval)?
    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let p = g.location(in: self); lastHover = (p, CACurrentMediaTime())
        // Acer touchpad: while a click/tap-drag touch is held the synthetic touch can stay put and only the pointer
        // moves, so movement is judged from the hover too
        for (id, s) in pressed where !pressMoved.contains(id) && hypot(p.x - s.start.x, p.y - s.start.y) > 8 {
            pressMoved.insert(id); holdTimer?.invalidate(); if s.button == 0 { tapDragMoved() }
        }
        if pressed.isEmpty {
            // Acer touchpad: the pointer moving with no touch down. After a tap, that's just moving (let go of the
            // pending click); during a paused tap-drag it continues the drag, so keep the no-lock grace alive
            if tapDrag == .pending, let a = lastPressPoint, hypot(p.x - a.x, p.y - a.y) > 4 { tapDragCancel() }
            if tapDrag == .lifted, !dragStyle().lock {
                tapDragAfter(0.8) { [weak self] in
                    guard let self, self.tapDrag == .lifted else { return }
                    self.tapDrag = .idle; self.buttonAtCursor(0, false)
                }
            }
        }
        move(p)
        if !pointerReported { pointerReported = true; onPointerSeen?() }
    }
    private func isTouchpadClick(_ t: UITouch) -> Bool {
        guard let h = lastHover, CACurrentMediaTime() - h.t < 5 else { return false }
        let p = t.location(in: self)
        return hypot(p.x - h.p.x, p.y - h.p.y) < 6 && t.majorRadius > 30
    }

    private var pressed: [ObjectIdentifier: (button: UInt8, start: CGPoint)] = [:]
    private var pressTimes: [ObjectIdentifier: CFTimeInterval] = [:]
    private var pressMoved = Set<ObjectIdentifier>()
    private var lastPressPoint: CGPoint?
    private var holdTimer: Timer?
    /// In touch mode, Acer touchpad clicks also arrive as direct touches (at the hover point, radius ≈ 44.5, plus a
    /// stray radius ≈ 13 tap) — keep those out of the finger gestures so a click isn't read as a two-finger tap.
    private var pointerTouches = Set<ObjectIdentifier>()
    private func isFinger(_ t: UITouch) -> Bool { t.type == .direct && !pointerTouches.contains(ObjectIdentifier(t)) }
    private func isStrayTouchpadTap(_ t: UITouch) -> Bool {
        guard let h = lastHover, CACurrentMediaTime() - h.t < 2 else { return false }
        return t.majorRadius < 16
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if panelShown, !switcherActive { setPanel(false) }
        if touchMode {
            for t in touches where t.type == .direct && (isTouchpadClick(t) || isStrayTouchpadTap(t)) { pointerTouches.insert(ObjectIdentifier(t)) }
            // iOS can swallow touches (e.g. its own 3-finger editing gesture) without an ended/cancelled callback;
            // drop any finger that isn't actually on the glass any more, so a stale count can't wedge the pointer
            let live = Set((event?.allTouches ?? touches).filter { $0.phase != .ended && $0.phase != .cancelled }.map(ObjectIdentifier.init))
            if fingers.keys.contains(where: { !live.contains($0) }) {
                let stillDown = fingers.filter { live.contains($0.key) }
                if stillDown.isEmpty { resetFingers() } else { fingers = stillDown }
            }
            fingersBegan(touches.filter(isFinger))
        }
        for t in touches {
            if touchMode && isFinger(t) { continue }
            if touchMode && isStrayTouchpadTap(t) && !isTouchpadClick(t) { continue }
            claimKeyboard()
            let b: UInt8
            let p: CGPoint
            if t.type == .indirectPointer { b = (event?.buttonMask.contains(.secondary) ?? false) ? 1 : 0; p = t.location(in: self) }
            else if isTouchpadClick(t) { b = 0; p = lastHover!.p }
            else { panTouch = (ObjectIdentifier(t), t.location(in: self)); continue }   // finger on the glass: pans when zoomed
            pressed[ObjectIdentifier(t)] = (b, p)
            pressTimes[ObjectIdentifier(t)] = CACurrentMediaTime(); lastPressPoint = p
            if b == 0, tapDragTouchBegan() { continue }                // second tap of a tap-drag: button already down
            button(b, true, p)
            if b == 0, settings().trigger == .longPress { armHold(t, at: p) }
        }
    }
    private var panTouch: (id: ObjectIdentifier, last: CGPoint)?
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if touchMode { fingersMoved(touches.filter(isFinger)) }
        if !touchMode, zoom > 1.01, !pinchEngaged, let pt = panTouch, let t = touches.first(where: { ObjectIdentifier($0) == pt.id }) {
            let p = t.location(in: self), f = videoLayer.frame
            viewCenter.x = min(max(viewCenter.x - (p.x - pt.last.x) / f.width, 0), 1)
            viewCenter.y = min(max(viewCenter.y - (p.y - pt.last.y) / f.height, 0), 1)
            panTouch = (pt.id, p); layoutVideo()
        }
        for t in touches where pressed[ObjectIdentifier(t)] != nil {
            let p = t.location(in: self)
            if let s = pressed[ObjectIdentifier(t)], hypot(p.x - s.start.x, p.y - s.start.y) > 8 {
                holdTimer?.invalidate(); pressMoved.insert(ObjectIdentifier(t)); if s.button == 0 { tapDragMoved() }
            }
            move(p)
        }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if touchMode { fingersEnded(touches.filter(isFinger)) }
        defer { for t in touches { pointerTouches.remove(ObjectIdentifier(t)) } }
        if let pt = panTouch, touches.contains(where: { ObjectIdentifier($0) == pt.id }) { panTouch = nil }
        holdTimer?.invalidate()
        for t in touches {
            let id = ObjectIdentifier(t)
            guard let s = pressed.removeValue(forKey: id) else { continue }
            let quick = CACurrentMediaTime() - (pressTimes.removeValue(forKey: id) ?? 0) < 0.3
            let moved = pressMoved.remove(id) != nil
            if s.button == 0 {
                move(t.location(in: self))
                if quick && !moved, tapDragTap(alreadyDown: true) { continue }      // tap: maybe a tap-drag follows
                if case .armed = tapDrag, !quick { tapDragMoved() }                // held long enough to be a drag
                if moved || !quick, tapDragLifted() { continue }                   // tap-drag: button stays held
                if tapDrag != .idle { tapDragCancel(); continue }
            }
            button(s.button, false, t.location(in: self))
        }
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

    // MARK: tap to drag — mirrors the Mac's Trackpad › Dragging style (sent by the Mac at session start)
    var dragStyle: () -> (tapToDrag: Bool, lock: Bool) = { (false, false) }
    private enum TapDrag: Equatable {
        case idle
        case pending                 // a tap pressed the button; waiting a moment to see if a drag follows
        case armed(resume: Bool)     // a touch came down while pending (resume = while a drag was paused)
        case dragging                // tap-drag in progress, button held
        case lifted                  // finger up mid-drag, button still held (drag lock, or the short grace without it)
    }
    private var tapDrag = TapDrag.idle
    private var tapDragTimer: Timer?
    private func tapDragAfter(_ s: TimeInterval, _ f: @escaping () -> Void) {
        tapDragTimer?.invalidate()
        tapDragTimer = Timer.scheduledTimer(withTimeInterval: s, repeats: false) { _ in f() }
    }
    /// A still tap ended. Returns true when tap-to-drag took it (the caller must not click).
    private func tapDragTap(alreadyDown: Bool) -> Bool {
        switch tapDrag {
        case .armed(resume: false):                       // tap, tap = double click
            tapDragTimer?.invalidate(); tapDrag = .idle
            buttonAtCursor(0, false); buttonAtCursor(0, true); buttonAtCursor(0, false)
            return true
        case .armed(resume: true), .lifted, .dragging:    // a tap ends a held drag
            tapDragTimer?.invalidate(); tapDrag = .idle
            buttonAtCursor(0, false)
            return true
        case .pending:
            return true
        case .idle:
            guard dragStyle().tapToDrag else { return false }
            if !alreadyDown { buttonAtCursor(0, true) }
            tapDrag = .pending
            tapDragAfter(0.28) { [weak self] in
                guard let self, self.tapDrag == .pending else { return }
                self.tapDrag = .idle; self.buttonAtCursor(0, false)
            }
            return true
        }
    }
    /// One finger came down. Returns true when it continues a tap-drag (the button is already down on the Mac).
    private func tapDragTouchBegan() -> Bool {
        switch tapDrag {
        case .pending: tapDragTimer?.invalidate(); tapDrag = .armed(resume: false); return true
        case .lifted: tapDragTimer?.invalidate(); tapDrag = .armed(resume: true); return true
        default: return false
        }
    }
    private func tapDragMoved() { if case .armed = tapDrag { tapDrag = .dragging } }
    /// The finger lifted after moving. Returns true when the button stays held (drag lock, or a short grace without it).
    private func tapDragLifted() -> Bool {
        guard tapDrag == .dragging else { return false }
        tapDrag = .lifted
        if !dragStyle().lock {
            tapDragAfter(0.8) { [weak self] in
                guard let self, self.tapDrag == .lifted else { return }
                self.tapDrag = .idle; self.buttonAtCursor(0, false)
            }
        }
        return true
    }
    private func tapDragCancel() {
        tapDragTimer?.invalidate()
        if tapDrag != .idle { tapDrag = .idle; buttonAtCursor(0, false) }
    }

    // MARK: shortcut bar (half-fold) — Touch Bar-style buttons for the Mac's everyday shortcuts
    private lazy var shortcutBar: UIStackView = makeShortcutStack(labels: true, keys: false)
    /// the user's shortcuts (Settings › Shortcut bar), in order
    var shortcuts: [ShortcutDef] = ShortcutDef.defaultIDs.compactMap { id in ShortcutDef.builtIn.first { $0.id == id } } {
        didSet { if shortcuts != oldValue { fillShortcutStack(shortcutBar, labels: true, keys: false); fillShortcutStack(panelShortcuts, labels: false, keys: true) } }
    }
    var showHalfFoldBar = true { didSet { setNeedsLayout() } }
    var showPanel = true { didSet { if !showPanel { panelShown = false }; setNeedsLayout() } }
    /// `labels` adds a caption under each icon, `keys` adds a button that opens the keyboard
    private func makeShortcutStack(labels: Bool, keys: Bool) -> UIStackView {
        let stack = UIStackView(); stack.axis = .horizontal; stack.distribution = .fillEqually; stack.spacing = 6
        fillShortcutStack(stack, labels: labels, keys: keys)
        stack.isHidden = true
        return stack
    }
    private func fillShortcutStack(_ stack: UIStackView, labels: Bool, keys: Bool) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var items: [(String, String, String, Bool, () -> Void)] = shortcuts.map { d in
            (d.symbol, d.caption, d.name, false, { [weak self] in
                if d.special == "appSwitcher" { self?.appSwitcherTap() } else { self?.combo(d.key, d.flags) }
            })
        }
        if keys { items.append(("keyboard", "Keys", "Keyboard", true, { [weak self] in self?.setPanel(false); self?.showSoftKeyboard(true) })) }
        for (symbol, caption, label, accent, action) in items {
            var c = UIButton.Configuration.gray(); c.cornerStyle = .large
            c.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: labels ? 18 : 17, weight: .medium))
            if labels {
                var t = AttributedString(caption); t.font = .systemFont(ofSize: 10); c.attributedTitle = t
                c.imagePlacement = .top; c.imagePadding = 3
            }
            c.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)
            c.baseForegroundColor = .white
            c.background.backgroundColor = accent ? .systemBlue : UIColor(white: 1, alpha: 0.12)
            let b = UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in action(); self?.panelTouched() })
            b.accessibilityLabel = label
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            stack.addArrangedSubview(b)
        }
    }

    // MARK: floating shortcut panel (everything but half-fold): a grabber at the bottom edge opens it; it holds the
    // front app's menu commands (from the Mac) above the fixed shortcuts, and hides itself after a few idle seconds
    var onMenuPress: ((Int) -> Void)?
    var menu: MenuShortcuts? { didSet { if menu != oldValue { rebuildMenuRow() } } }
    private var panelShown = false
    private var panelTimer: Timer?
    private lazy var grabber: UIButton = {
        var c = UIButton.Configuration.plain()
        c.image = UIImage(systemName: "chevron.compact.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold))
        c.baseForegroundColor = UIColor(white: 1, alpha: 0.75)
        c.background.backgroundColor = UIColor(white: 0.12, alpha: 0.7); c.cornerStyle = .capsule
        let b = UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in self?.setPanel(!(self?.panelShown ?? false)) })
        b.accessibilityLabel = "Shortcuts"
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(grabberSwiped(_:)))
        b.addGestureRecognizer(swipe)
        return b
    }()
    @objc private func grabberSwiped(_ g: UIPanGestureRecognizer) {
        if g.state == .changed, g.translation(in: self).y < -16, !panelShown { setPanel(true) }
    }
    private lazy var panel: UIVisualEffectView = {
        let v = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterialDark))
        v.layer.cornerRadius = 22; v.layer.cornerCurve = .continuous; v.clipsToBounds = true
        v.contentView.addSubview(menuScroll); v.contentView.addSubview(panelShortcuts)
        v.isHidden = true
        return v
    }()
    private lazy var panelShortcuts: UIStackView = { let s = makeShortcutStack(labels: false, keys: true); s.isHidden = false; return s }()
    private lazy var menuScroll: UIScrollView = { let v = UIScrollView(); v.showsHorizontalScrollIndicator = false; v.delegate = self; return v }()
    // scrolling the commands row holds the panel open; the idle timer restarts once it settles
    func scrollViewWillBeginDragging(_ s: UIScrollView) { panelTimer?.invalidate() }
    func scrollViewDidEndDragging(_ s: UIScrollView, willDecelerate d: Bool) { if !d { panelTouched() } }
    func scrollViewDidEndDecelerating(_ s: UIScrollView) { panelTouched() }
    private let menuStack: UIStackView = { let s = UIStackView(); s.axis = .horizontal; s.spacing = 6; s.alignment = .fill; return s }()
    private func rebuildMenuRow() {
        if menuStack.superview == nil {
            menuScroll.addSubview(menuStack); menuStack.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                menuStack.leadingAnchor.constraint(equalTo: menuScroll.contentLayoutGuide.leadingAnchor),
                menuStack.trailingAnchor.constraint(equalTo: menuScroll.contentLayoutGuide.trailingAnchor),
                menuStack.topAnchor.constraint(equalTo: menuScroll.contentLayoutGuide.topAnchor),
                menuStack.bottomAnchor.constraint(equalTo: menuScroll.contentLayoutGuide.bottomAnchor),
                menuStack.heightAnchor.constraint(equalTo: menuScroll.frameLayoutGuide.heightAnchor),
            ])
        }
        menuStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let m = menu, !m.items.isEmpty else { setNeedsLayout(); return }
        let name = UILabel(); name.text = m.app; name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.textColor = UIColor(white: 1, alpha: 0.6); name.setContentHuggingPriority(.required, for: .horizontal)
        menuStack.addArrangedSubview(name)
        for item in m.items {
            var c = UIButton.Configuration.gray(); c.cornerStyle = .medium
            var t = AttributedString(item.title); t.font = .systemFont(ofSize: 14, weight: .medium); c.attributedTitle = t
            var k = AttributedString(item.keys); k.font = .systemFont(ofSize: 11); k.foregroundColor = UIColor(white: 1, alpha: 0.55)
            c.attributedSubtitle = k; c.titleAlignment = .center
            c.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12)
            c.baseForegroundColor = .white; c.background.backgroundColor = UIColor(white: 1, alpha: 0.12)
            let id = item.id
            let b = UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                self?.onMenuPress?(id); self?.panelTouched()
            })
            b.titleLabel?.numberOfLines = 1
            menuStack.addArrangedSubview(b)
        }
        menuScroll.contentOffset = .zero
        setNeedsLayout()
    }
    func setPanel(_ on: Bool) {
        panelShown = on
        panelTimer?.invalidate()
        if on { panelTouched() }
        UIView.animate(withDuration: 0.18) { self.setNeedsLayout(); self.layoutIfNeeded() }
    }
    /// any use of the panel keeps it open a little longer
    private func panelTouched() {
        guard panelShown else { return }
        panelTimer?.invalidate()
        if switcherActive || menuScroll.isDragging || menuScroll.isDecelerating { return }
        panelTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in self?.setPanel(false) }
    }
    private func layoutPanel() {
        let floating = showPanel && !isSplit && !softKeyboard.isFirstResponder
        if grabber.superview == nil { addSubview(grabber); addSubview(panel) }
        bringSubviewToFront(grabber); bringSubviewToFront(panel)
        let bottom = bounds.maxY - max(safeAreaInsets.bottom, 6)
        grabber.frame = CGRect(x: bounds.midX - 36, y: bottom - 26, width: 72, height: 26)
        grabber.isHidden = !floating || panelShown
        let hasMenu = !(menu?.items.isEmpty ?? true)
        let w = min(bounds.width - 20, 660), pad: CGFloat = 8
        let h = pad + (hasMenu ? 44 + 6 : 0) + 50 + pad
        panel.frame = CGRect(x: bounds.midX - w / 2, y: bottom - h - 4, width: w, height: h)
        menuScroll.frame = CGRect(x: pad, y: pad, width: w - 2 * pad, height: 44)
        menuScroll.isHidden = !hasMenu
        panelShortcuts.frame = CGRect(x: pad, y: h - pad - 50, width: w - 2 * pad, height: 50)
        panel.isHidden = !(floating && panelShown)
        panel.alpha = panel.isHidden ? 0 : 1
    }

    /// a Mac shortcut: the key with its modifier held (⌘ shortcuts get a real ⌘ press around them, like a keyboard)
    private func combo(_ key: UInt16, _ flags: UInt32) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let cmd = flags & 0x100000 != 0
        if cmd { onInput?(.key(code: 55, down: true, flags: 0x100000)) }
        onInput?(.key(code: key, down: true, flags: flags)); onInput?(.key(code: key, down: false, flags: flags))
        if cmd { onInput?(.key(code: 55, down: false, flags: 0)) }
    }
    /// App switcher: first tap holds ⌘ and presses Tab (switcher opens on the next app), each further tap moves on
    /// one app; ⌘ is let go 1.2 s after the last tap, which switches — like holding ⌘ and tapping Tab
    /// App switcher: the first tap holds ⌘ and presses Tab, and the switcher stays open with a small bar:
    /// ← / → move, Switch picks, Cancel closes. Clicking an app in the switcher also picks it.
    private var switcherActive = false
    private func appSwitcherTap() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if !switcherActive {
            switcherActive = true
            onInput?(.key(code: 55, down: true, flags: 0x100000))
            panelTimer?.invalidate()
            setNeedsLayout()
        }
        switcherStep(forward: true)
    }
    private func switcherStep(forward: Bool) {
        let f: UInt32 = forward ? 0x100000 : 0x120000                     // ⌘Tab / ⌘⇧Tab
        onInput?(.key(code: 48, down: true, flags: f)); onInput?(.key(code: 48, down: false, flags: f))
    }
    private func switcherEnd(cancel: Bool) {
        guard switcherActive else { return }
        switcherActive = false
        if cancel { onInput?(.key(code: 53, down: true, flags: 0x100000)); onInput?(.key(code: 53, down: false, flags: 0x100000)) }
        onInput?(.key(code: 55, down: false, flags: 0))
        panelTouched()
        setNeedsLayout()
    }
    private lazy var switcherBar: UIStackView = {
        let stack = UIStackView(); stack.axis = .horizontal; stack.spacing = 8; stack.distribution = .fillEqually
        let items: [(String?, String?, UIColor, () -> Void)] = [
            ("chevron.left", nil, UIColor(white: 1, alpha: 0.16), { [weak self] in self?.switcherStep(forward: false) }),
            ("chevron.right", nil, UIColor(white: 1, alpha: 0.16), { [weak self] in self?.switcherStep(forward: true) }),
            (nil, "Switch", .systemBlue, { [weak self] in self?.switcherEnd(cancel: false) }),
            (nil, "Cancel", UIColor(white: 1, alpha: 0.16), { [weak self] in self?.switcherEnd(cancel: true) }),
        ]
        for (symbol, title, bg, action) in items {
            var c = UIButton.Configuration.filled(); c.cornerStyle = .large; c.baseBackgroundColor = bg; c.baseForegroundColor = .white
            if let symbol { c.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)) }
            if let title { var t = AttributedString(title); t.font = .systemFont(ofSize: 15, weight: .semibold); c.attributedTitle = t }
            let b = UIButton(configuration: c, primaryAction: UIAction { _ in UIImpactFeedbackGenerator(style: .light).impactOccurred(); action() })
            b.accessibilityLabel = title ?? (symbol == "chevron.left" ? "Previous app" : "Next app")
            stack.addArrangedSubview(b)
        }
        stack.isHidden = true
        return stack
    }()
    private func layoutSwitcherBar() {
        if switcherBar.superview == nil { addSubview(switcherBar) }
        bringSubviewToFront(switcherBar)
        switcherBar.isHidden = !switcherActive
        guard switcherActive else { return }
        let w = min(bounds.width - 28, 420)
        let y: CGFloat
        if isSplit { y = bounds.midY + 12 }                                          // over the half-fold bar
        else if panelShown && !panel.isHidden { y = panel.frame.minY - 60 }
        else { y = bounds.maxY - max(safeAreaInsets.bottom, 6) - 90 }
        switcherBar.frame = CGRect(x: bounds.midX - w / 2, y: y, width: w, height: 52)
    }

    // MARK: pan mode — while zoomed in touch mode, two-finger drags move the view instead of scrolling the Mac
    private var panMode = false
    private lazy var panChip: UILabel = {
        let l = UILabel(); l.text = "  Pan · 3-finger tap to scroll again  "; l.font = .preferredFont(forTextStyle: .caption1)
        l.textColor = .white; l.backgroundColor = UIColor(white: 0, alpha: 0.55); l.layer.cornerRadius = 10; l.clipsToBounds = true
        l.isHidden = true; l.isUserInteractionEnabled = false
        return l
    }()
    private func setPanMode(_ on: Bool) {
        if on && zoom <= 1.01 { onNote?("Pinch to zoom in first, then 3-finger tap to pan"); return }
        panMode = on
        if panChip.superview == nil { addSubview(panChip) }
        panChip.sizeToFit(); panChip.frame.size.height = 24
        panChip.frame.origin = CGPoint(x: (bounds.width - panChip.frame.width) / 2, y: max(safeAreaInsets.top, 8) + 4)
        panChip.isHidden = !on
        if on { onNote?("Pan mode: two fingers move the view") }
    }

    // MARK: touch mode (screen as a trackpad)
    private var fingers: [ObjectIdentifier: CGPoint] = [:]
    private var maxFingers = 0
    private var gestureMoved = false
    private var touchDragging = false
    private var touchScrolling = false
    private var dragTimer: Timer?
    private var threeDelta = CGPoint.zero
    private var threeFired = false
    /// 3-finger swipe → the Mac's own shortcuts: left/right = next/previous Space, up = Mission Control, down = App Exposé
    private func threeFingerSwipe(_ d: CGPoint) {
        let horizontal = abs(d.x) > abs(d.y)
        let (code, label): (UInt16, String) = horizontal
            ? (d.x < 0 ? (124, "→ next Space") : (123, "← previous Space"))       // fingers left = Space to the right
            : (d.y < 0 ? (126, "Mission Control") : (125, "App Exposé"))
        onInput?(.key(code: code, down: true, flags: 0x40000)); onInput?(.key(code: code, down: false, flags: 0x40000))
        onNote?(label)
    }
    private func resetFingers() {
        tapDragCancel()
        if touchDragging { buttonAtCursor(0, false) }
        if touchScrolling { scroll(0, 0, .ended) }
        fingers = [:]; maxFingers = 0; gestureMoved = false; touchDragging = false; touchScrolling = false; dragTimer?.invalidate()
        threeDelta = .zero; threeFired = false
    }
    private func fingersBegan(_ ts: Set<UITouch>) {
        guard !ts.isEmpty else { return }
        for t in ts { fingers[ObjectIdentifier(t)] = t.location(in: self) }
        maxFingers = max(maxFingers, fingers.count)
        if fingers.count == 1 && maxFingers == 1, tapDragTouchBegan() {
            dragTimer?.invalidate()                                              // second touch of a tap-drag
        } else if fingers.count == 1 && maxFingers == 1 {
            dragTimer?.invalidate()
            dragTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
                guard let self, !self.gestureMoved, self.fingers.count == 1 else { return }
                self.touchDragging = true; self.buttonAtCursor(0, true)          // touch, pause, then drag
            }
        } else {
            dragTimer?.invalidate()
            if case .armed = tapDrag { tapDragCancel() }                         // a second finger: not a tap-drag
        }
    }
    private func fingersMoved(_ ts: Set<UITouch>) {
        var d = CGPoint.zero, n: CGFloat = 0
        for t in ts {
            let id = ObjectIdentifier(t), p = t.location(in: self)
            guard let last = fingers[id] else { continue }
            d.x += p.x - last.x; d.y += p.y - last.y; n += 1; fingers[id] = p
        }
        guard n > 0, !pinchEngaged else { return }
        d.x /= n; d.y /= n
        if maxFingers >= 3 {
            // three fingers: never move the cursor or scroll; fire once when the swipe is long enough
            if touchScrolling { scroll(0, 0, .ended); touchScrolling = false }
            dragTimer?.invalidate()
            threeDelta.x += d.x; threeDelta.y += d.y
            if hypot(threeDelta.x, threeDelta.y) > 12 { gestureMoved = true }
            if !threeFired, hypot(threeDelta.x, threeDelta.y) > 70 { threeFired = true; threeFingerSwipe(threeDelta) }
            return
        }
        if !gestureMoved, hypot(d.x, d.y) > 2 { gestureMoved = true; dragTimer?.invalidate() }
        guard gestureMoved else { return }
        if fingers.count >= 2, panMode, zoom > 1.01 {
            let f = videoLayer.frame
            viewCenter.x = min(max(viewCenter.x - d.x / f.width, 0), 1)
            viewCenter.y = min(max(viewCenter.y - d.y / f.height, 0), 1)
            layoutVideo()
        } else if fingers.count >= 2 {
            if !touchScrolling { touchScrolling = true; scroll(d.x, d.y, .began) } else { scroll(d.x, d.y, .changed) }
        } else {
            tapDragMoved()
            moveBy(d)
        }
    }
    private func fingersEnded(_ ts: Set<UITouch>) {
        for t in ts { fingers[ObjectIdentifier(t)] = nil }
        guard fingers.isEmpty else { return }
        dragTimer?.invalidate()
        if touchDragging { buttonAtCursor(0, false) }
        else if touchScrolling { scroll(0, 0, .ended) }
        else if !gestureMoved && !pinchEngaged {
            if maxFingers == 1 {
                if !tapDragTap(alreadyDown: false) { buttonAtCursor(0, true); buttonAtCursor(0, false) }   // tap = click
            } else if maxFingers == 2 {
                tapDragCancel(); buttonAtCursor(1, true); buttonAtCursor(1, false)                         // two-finger tap = right click
            } else if maxFingers == 3, !threeFired {
                setPanMode(!panMode)                                                                       // three-finger tap = pan mode
            }
        } else if maxFingers == 1 {
            _ = tapDragLifted()
        } else {
            tapDragCancel()
        }
        maxFingers = 0; gestureMoved = false; touchDragging = false; touchScrolling = false
        threeDelta = .zero; threeFired = false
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

    func flags() -> UInt32 { held.reduce(0) { $0 | (modBits[$1] ?? 0) } }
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

    func keyChanged(_ hid: Int, _ down: Bool) {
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
            // iOS keeps ⌘Space (the phone's Spotlight), so ⌥Space opens the Mac's Spotlight instead
            if s.optionTab, hid == 44, held.contains(226) || held.contains(230), !held.contains(227), !held.contains(231), !switcher {
                let opt = held.contains(230) ? 230 : 226
                key(opt, false, 0)
                key(227, true, 0x100000); key(44, true, 0x100000); key(44, false, 0x100000); key(227, false, 0)
                key(opt, true, 0x80000)                                    // the Mac's ⌥ matches the keyboard again
                swallowUps.insert(hid)
                return
            }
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
