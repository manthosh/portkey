import UIKit

/// On-screen keyboard for when the Acer keyboard isn't around. While this view is first responder iOS shows its
/// keyboard; typed characters are turned into Mac key presses (US layout), with an accessory row for Esc, Tab,
/// sticky ⌘ ⌥ ⌃ and arrows. Hardware key presses that land here are forwarded to the normal handler.
final class SoftKeyboardView: UIView, UIKeyInput {
    /// (HID usage, extra modifier flags) for each key press to send
    var onKey: ((Int, UInt32) -> Void)?
    var onHardwarePress: ((Int, Bool) -> Void)?
    var onDone: (() -> Void)?

    private var sticky: UInt32 = 0
    private var stickyButtons: [UInt32: [UIButton]] = [:]

    override var canBecomeFirstResponder: Bool { true }
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var keyboardType: UIKeyboardType = .asciiCapable

    // iOS's "." shortcut (double space after a word) only happens in real text fields; do it here
    private var lastChar: Character?
    private var lastSpaceAt: CFTimeInterval = 0
    private var charBeforeSpace: Character?
    func insertText(_ text: String) {
        if text == " " {
            let now = CACurrentMediaTime()
            if lastChar == " ", now - lastSpaceAt < 0.5, let b = charBeforeSpace, b.isLetter || b.isNumber {
                press(42, extra: 0); press(55, extra: 0); press(44, extra: 0)      // ⌫ . space
                lastChar = " "; charBeforeSpace = "."; lastSpaceAt = 0
                return
            }
            charBeforeSpace = lastChar; lastSpaceAt = now
        }
        if let c = text.last { lastChar = c }
        for ch in text {
            guard let (hid, shift) = Self.charToHID[ch] else { continue }
            press(hid, extra: shift ? 0x20000 : 0)
        }
    }
    func deleteBackward() { lastChar = nil; press(42, extra: 0) }

    private func press(_ hid: Int, extra: UInt32) {
        onKey?(hid, extra | sticky)
        if sticky != 0 { sticky = 0; refreshSticky() }
    }

    // hardware keyboard presses while the soft keyboard is up still go to the Mac
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses { if let k = p.key { onHardwarePress?(k.keyCode.rawValue, true) } }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses { if let k = p.key { onHardwarePress?(k.keyCode.rawValue, false) } }
    }

    // MARK: key row (esc, tab, sticky ⌘ ⌥ ⌃, arrows, Done)
    /// false = no row above the iOS keyboard (the half-fold layout shows its own copy in the bottom screen)
    var useAccessory = true { didSet { if useAccessory != oldValue, isFirstResponder { reloadInputViews() } } }
    override var inputAccessoryView: UIView? { useAccessory ? accessory : nil }
    private lazy var accessory: UIView = {
        let bar = UIInputView(frame: CGRect(x: 0, y: 0, width: 0, height: 48), inputViewStyle: .keyboard)
        let row = makeKeyRow(); bar.addSubview(row)
        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: bar.centerXAnchor),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: bar.layoutMarginsGuide.leadingAnchor),
            row.widthAnchor.constraint(lessThanOrEqualToConstant: Self.rowMaxWidth),
            { let c = row.widthAnchor.constraint(equalTo: bar.layoutMarginsGuide.widthAnchor); c.priority = .defaultHigh; return c }(),
            row.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            row.heightAnchor.constraint(equalToConstant: 40),
        ])
        return bar
    }()
    /// a row of the extra keys; can be made more than once (all copies share the sticky modifiers).
    /// Equal-width compact keys so the whole row fits even on the folded screen (≈450 pt); hide-keyboard on the right.
    static let rowMaxWidth: CGFloat = 520
    func makeKeyRow() -> UIView {
        let stack = UIStackView(); stack.axis = .horizontal; stack.spacing = 4; stack.distribution = .fillEqually
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        func button(_ title: String?, image: String? = nil, _ action: @escaping () -> Void) -> UIButton {
            var c = UIButton.Configuration.gray(); c.cornerStyle = .medium
            c.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2)
            c.titleLineBreakMode = .byClipping
            if let title {
                var a = AttributedString(title); a.font = .systemFont(ofSize: title.count > 1 ? 15 : 17, weight: .regular); c.attributedTitle = a
            }
            if let image { c.image = UIImage(systemName: image, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15)) }
            let b = UIButton(configuration: c, primaryAction: UIAction { _ in action() })
            b.titleLabel?.numberOfLines = 1; b.titleLabel?.adjustsFontSizeToFitWidth = true; b.titleLabel?.minimumScaleFactor = 0.7
            stack.addArrangedSubview(b); return b
        }
        _ = button("esc") { [weak self] in self?.press(41, extra: 0) }
        _ = button("tab") { [weak self] in self?.press(43, extra: 0) }
        for (title, flag) in [("⌘", UInt32(0x100000)), ("⌥", 0x80000), ("⌃", 0x40000)] {
            stickyButtons[flag, default: []].append(button(title) { [weak self] in
                guard let self else { return }
                self.sticky ^= flag; self.refreshSticky()
            })
        }
        _ = button("←") { [weak self] in self?.press(80, extra: 0) }
        _ = button("↑") { [weak self] in self?.press(82, extra: 0) }
        _ = button("↓") { [weak self] in self?.press(81, extra: 0) }
        _ = button("→") { [weak self] in self?.press(79, extra: 0) }
        let hide = button(nil, image: "keyboard.chevron.compact.down") { [weak self] in self?.onDone?() }
        hide.accessibilityLabel = "Hide keyboard"
        return stack
    }
    private func refreshSticky() {
        for (flag, bs) in stickyButtons {
            for b in bs {
                var c = b.configuration ?? .gray()
                c.baseBackgroundColor = sticky & flag != 0 ? .tintColor : nil
                c.baseForegroundColor = sticky & flag != 0 ? .white : nil
                b.configuration = c
            }
        }
    }

    /// US layout: character → (HID usage, needs shift)
    static let charToHID: [Character: (Int, Bool)] = {
        var m: [Character: (Int, Bool)] = [:]
        for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() { m[c] = (4 + i, false); m[Character(c.uppercased())] = (4 + i, true) }
        for (i, c) in "1234567890".enumerated() { m[c] = (30 + i, false) }
        for (i, c) in "!@#$%^&*()".enumerated() { m[c] = (30 + i, true) }
        let pairs: [(Character, Character, Int)] = [("-", "_", 45), ("=", "+", 46), ("[", "{", 47), ("]", "}", 48), ("\\", "|", 49),
                                                   (";", ":", 51), ("'", "\"", 52), ("`", "~", 53), (",", "<", 54), (".", ">", 55), ("/", "?", 56)]
        for (a, b, h) in pairs { m[a] = (h, false); m[b] = (h, true) }
        m[" "] = (44, false); m["\n"] = (40, false); m["\t"] = (43, false)
        // iOS smart punctuation fallbacks
        m["‘"] = (52, false); m["’"] = (52, false); m["“"] = (52, true); m["”"] = (52, true)
        return m
    }()
}
