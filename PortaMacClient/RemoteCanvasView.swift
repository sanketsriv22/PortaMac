//  The view that shows the Mac's screen and turns touches and keystrokes into
//  mouse / keyboard input.
//
//  Touch mode (direct, like touching the Mac's screen):
//    • tap = click, double-tap = double-click
//    • touch-and-drag = click-drag (drawing, selecting, moving windows)
//    • two-finger tap = right-click, two-finger drag = scroll
//
//  Trackpad mode (relative, like a MacBook trackpad):
//    • one finger moves the pointer, tap = click
//    • tap then touch-and-move = drag
//    • two-finger tap = right-click, two-finger drag = scroll
//    • three-finger swipe up = Mission Control, down = App Exposé,
//      left / right = switch Spaces

import AVFoundation
import UIKit

enum InputMode: String, CaseIterable { case touch, trackpad }

final class RemoteCanvasView: UIView, UIKeyInput {
    var session: RemoteSession? {
        didSet {
            oldValue?.video.displayLayer.removeFromSuperlayer()
            if let layer = session?.video.displayLayer { self.layer.insertSublayer(layer, at: 0) }
            setNeedsLayout()
        }
    }
    var mode: InputMode = .touch
    var videoSize: CGSize = .zero
    var macDisplaySize: CGSize = CGSize(width: 1512, height: 982)
    var trackpadSpeed: CGFloat = 1.6
    var naturalScroll = true
    /// Called when the soft keyboard is shown/hidden.
    var onKeyboardVisibility: ((Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        session?.video.displayLayer.frame = bounds
        CATransaction.commit()
    }

    private func send(_ d: Data) { session?.send(d) }

    // MARK: - Geometry

    private var videoRect: CGRect {
        guard videoSize.width > 0, videoSize.height > 0 else { return bounds }
        return AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
    }

    private func normalized(_ p: CGPoint) -> (Float, Float) {
        let r = videoRect
        let x = min(max((p.x - r.minX) / r.width, 0), 1)
        let y = min(max((p.y - r.minY) / r.height, 0), 1)
        return (Float(x), Float(y))
    }

    /// Mac points per view point (so scrolling in touch mode tracks the finger).
    private var macPerViewPoint: CGFloat {
        let r = videoRect
        return r.width > 0 ? macDisplaySize.width / r.width : 1
    }

    // MARK: - Touch state

    private var touchesDown = Set<UITouch>()
    private var gestureStartTime: TimeInterval = 0
    private var gestureStartPoint: CGPoint = .zero
    private var maxTouches = 0
    private var movement: CGFloat = 0
    private var lastCentroid: CGPoint = .zero
    private var primaryDown = false            // left button currently held
    private var multiFinger = false            // gesture ever had 2+ fingers
    private var pendingDown: DispatchWorkItem?
    private var currentClickCount = 1
    private var lastClickTime: TimeInterval = 0
    private var lastClickPoint: CGPoint = .zero
    private var lastTapEndTime: TimeInterval = 0
    private var tapDragArmed = false           // trackpad: tap-then-drag
    private var swipeAccum: CGPoint = .zero
    private var swipeFired = false
    private var scrollRemainder: CGPoint = .zero

    private func centroid() -> CGPoint {
        guard !touchesDown.isEmpty else { return lastCentroid }
        var x: CGFloat = 0, y: CGFloat = 0
        for t in touchesDown { let p = t.location(in: self); x += p.x; y += p.y }
        let n = CGFloat(touchesDown.count)
        return CGPoint(x: x / n, y: y / n)
    }

    private func nextClickCount(at p: CGPoint, now: TimeInterval) -> Int {
        let close = hypot(p.x - lastClickPoint.x, p.y - lastClickPoint.y) < (mode == .trackpad ? 80 : 30)
        let count = (now - lastClickTime < 0.4 && close) ? min(currentClickCount + 1, 3) : 1
        lastClickTime = now
        lastClickPoint = p
        return count
    }

    // MARK: - Touch handling

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let newGesture = touchesDown.isEmpty
        touchesDown.formUnion(touches)
        let now = CACurrentMediaTime()
        let c = centroid()

        if newGesture {
            gestureStartTime = now
            gestureStartPoint = c
            maxTouches = 0
            movement = 0
            multiFinger = false
            swipeAccum = .zero
            swipeFired = false
            scrollRemainder = .zero
            tapDragArmed = mode == .trackpad && (now - lastTapEndTime) < 0.3
        }
        maxTouches = max(maxTouches, touchesDown.count)
        lastCentroid = c

        if touchesDown.count >= 2 {
            multiFinger = true
            pendingDown?.cancel(); pendingDown = nil
            if primaryDown && mode == .touch { releasePrimary() }
            return
        }

        if mode == .touch && newGesture {
            let (x, y) = normalized(c)
            send(Msg.mouseMoveAbs(x, y))
            // Press the button shortly after touch-down unless a second finger arrives (→ scroll / right-click).
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.touchesDown.count == 1, !self.multiFinger, !self.primaryDown else { return }
                self.pressPrimary(at: self.gestureStartPoint)
            }
            pendingDown = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let c = centroid()
        let d = CGPoint(x: c.x - lastCentroid.x, y: c.y - lastCentroid.y)
        lastCentroid = c
        movement += hypot(d.x, d.y)
        let count = touchesDown.count

        switch (mode, count) {
        case (.touch, 1) where !multiFinger:
            if !primaryDown && movement > 6 {
                pendingDown?.cancel(); pendingDown = nil
                pressPrimary(at: gestureStartPoint)
            }
            let (x, y) = normalized(c)
            send(Msg.mouseMoveAbs(x, y))

        case (.trackpad, 1) where !multiFinger:
            if tapDragArmed && !primaryDown && movement > 3 {
                currentClickCount = 1
                send(Msg.mouseButton(.left, down: true))
                primaryDown = true
            }
            let speed = hypot(d.x, d.y)
            let accel = trackpadSpeed * (1 + min(speed / 12, 2.5))
            send(Msg.mouseMoveRel(Float(d.x * accel), Float(d.y * accel)))

        case (_, 2):
            let k: CGFloat = mode == .touch ? macPerViewPoint : 2.0
            let dir: CGFloat = naturalScroll ? 1 : -1
            var sx = d.x * k * dir + scrollRemainder.x
            var sy = d.y * k * dir + scrollRemainder.y
            let ix = sx.rounded(.towardZero), iy = sy.rounded(.towardZero)
            scrollRemainder = CGPoint(x: sx - ix, y: sy - iy)
            sx = ix; sy = iy
            if sx != 0 || sy != 0 { send(Msg.scroll(Float(sx), Float(sy))) }

        case (.trackpad, 3...):
            guard !swipeFired else { break }
            swipeAccum.x += d.x; swipeAccum.y += d.y
            if hypot(swipeAccum.x, swipeAccum.y) > 50 {
                swipeFired = true
                if abs(swipeAccum.y) > abs(swipeAccum.x) {
                    session?.command(swipeAccum.y < 0 ? .missionControl : .appExpose)
                } else {
                    session?.command(swipeAccum.x < 0 ? .spaceRight : .spaceLeft)
                }
            }

        default:
            break
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesDown.subtract(touches)
        if touchesDown.isEmpty { endGesture(cancelled: false) } else { lastCentroid = centroid() }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesDown.subtract(touches)
        if touchesDown.isEmpty { endGesture(cancelled: true) } else { lastCentroid = centroid() }
    }

    private func endGesture(cancelled: Bool) {
        pendingDown?.cancel(); pendingDown = nil
        let now = CACurrentMediaTime()
        let isTap = !cancelled && (now - gestureStartTime) < 0.3 && movement < 12

        if primaryDown {
            releasePrimary()
            if mode == .touch { return }
            lastTapEndTime = 0
            return
        }
        guard isTap else { return }

        switch maxTouches {
        case 1:
            if mode == .touch {
                let (x, y) = normalized(gestureStartPoint)
                send(Msg.mouseMoveAbs(x, y))
            }
            currentClickCount = nextClickCount(at: gestureStartPoint, now: now)
            send(Msg.mouseButton(.left, down: true, clickCount: currentClickCount))
            send(Msg.mouseButton(.left, down: false, clickCount: currentClickCount))
            lastTapEndTime = now
        case 2:
            if mode == .touch {
                let (x, y) = normalized(gestureStartPoint)
                send(Msg.mouseMoveAbs(x, y))
            }
            send(Msg.mouseButton(.right, down: true))
            send(Msg.mouseButton(.right, down: false))
        default:
            break
        }
    }

    private func pressPrimary(at p: CGPoint) {
        let (x, y) = normalized(p)
        send(Msg.mouseMoveAbs(x, y))
        currentClickCount = nextClickCount(at: p, now: CACurrentMediaTime())
        send(Msg.mouseButton(.left, down: true, clickCount: currentClickCount))
        primaryDown = true
    }

    private func releasePrimary() {
        send(Msg.mouseButton(.left, down: false, clickCount: currentClickCount))
        primaryDown = false
    }

    // MARK: - Keyboard (software)

    override var canBecomeFirstResponder: Bool { true }

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var keyboardType: UIKeyboardType = .default
    var returnKeyType: UIReturnKeyType = .default
    var inlinePredictionType: UITextInlinePredictionType = .no

    var hasText: Bool { true }   // keeps backspace enabled

    func insertText(_ text: String) {
        if !activeModifiers.isEmpty, text.count == 1, let ch = text.first, let mapped = MacKey.forCharacter(ch) {
            tapKey(mapped.code, extra: mapped.shift ? .shift : [])
        } else {
            send(Msg.text(text))
            releaseOneShotModifiers()
        }
    }

    func deleteBackward() {
        tapKey(MacKey.delete)
    }

    func showKeyboard(_ show: Bool) {
        if show { becomeFirstResponder() } else { resignFirstResponder() }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onKeyboardVisibility?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onKeyboardVisibility?(false); releaseAllModifiers() }
        return ok
    }

    /// Sends a key press; any held modifiers are applied on the Mac.
    func tapKey(_ code: UInt16, extra: KeyModifiers = []) {
        send(Msg.key(code, down: true, modifiers: extra))
        send(Msg.key(code, down: false, modifiers: extra))
        releaseOneShotModifiers()
    }

    // MARK: Modifier bar

    /// Modifiers currently held on the Mac by the on-screen bar.
    private(set) var activeModifiers: KeyModifiers = []
    private var lockedModifiers: KeyModifiers = []
    private var modifierLastTap: [UInt32: TimeInterval] = [:]
    private var modifierButtons: [(KeyModifiers, UIButton)] = []

    func toggleModifier(_ m: KeyModifiers) {
        let now = CACurrentMediaTime()
        let last = modifierLastTap[m.rawValue] ?? 0
        modifierLastTap[m.rawValue] = now
        guard let code = MacKey.keyCode(for: m) else { return }

        if activeModifiers.contains(m) {
            if now - last < 0.35 && !lockedModifiers.contains(m) {
                lockedModifiers.insert(m)          // double-tap = lock
            } else {
                lockedModifiers.remove(m)
                activeModifiers.remove(m)
                send(Msg.key(code, down: false))
            }
        } else {
            activeModifiers.insert(m)
            send(Msg.key(code, down: true))
        }
        refreshModifierButtons()
    }

    private func releaseOneShotModifiers() {
        let oneShot = activeModifiers.subtracting(lockedModifiers)
        guard !oneShot.isEmpty else { return }
        for m in [KeyModifiers.command, .shift, .option, .control] where oneShot.contains(m) {
            if let code = MacKey.keyCode(for: m) { send(Msg.key(code, down: false)) }
        }
        activeModifiers.subtract(oneShot)
        refreshModifierButtons()
    }

    private func releaseAllModifiers() {
        lockedModifiers = []
        for m in [KeyModifiers.command, .shift, .option, .control] where activeModifiers.contains(m) {
            if let code = MacKey.keyCode(for: m) { send(Msg.key(code, down: false)) }
        }
        activeModifiers = []
        refreshModifierButtons()
    }

    private func refreshModifierButtons() {
        for (m, b) in modifierButtons {
            var cfg = b.configuration
            let on = activeModifiers.contains(m)
            let locked = lockedModifiers.contains(m)
            cfg?.baseBackgroundColor = locked ? .systemOrange : (on ? .systemBlue : .tertiarySystemFill)
            b.configuration = cfg
        }
    }

    private lazy var accessoryBar: UIView = makeAccessoryBar()
    override var inputAccessoryView: UIView? { accessoryBar }

    private func makeAccessoryBar() -> UIView {
        let bar = UIInputView(frame: CGRect(x: 0, y: 0, width: 0, height: 48), inputViewStyle: .keyboard)
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(scroll)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: bar.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: 36),
        ])

        func button(_ title: String, _ action: @escaping () -> Void) -> UIButton {
            var cfg = UIButton.Configuration.filled()
            cfg.title = title
            cfg.baseBackgroundColor = .tertiarySystemFill
            cfg.baseForegroundColor = .label
            cfg.cornerStyle = .medium
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
            let b = UIButton(configuration: cfg, primaryAction: UIAction { _ in action() })
            b.titleLabel?.font = .systemFont(ofSize: 16, weight: .medium)
            return b
        }

        let keys: [(String, () -> Void)] = [
            ("esc", { [weak self] in self?.tapKey(MacKey.escape) }),
            ("tab", { [weak self] in self?.tapKey(MacKey.tab) }),
        ]
        for (t, a) in keys { stack.addArrangedSubview(button(t, a)) }

        for (title, m) in [("⌃", KeyModifiers.control), ("⌥", .option), ("⌘", .command), ("⇧", .shift)] {
            let b = button(title) { [weak self] in self?.toggleModifier(m) }
            modifierButtons.append((m, b))
            stack.addArrangedSubview(b)
        }

        let nav: [(String, UInt16)] = [("←", MacKey.left), ("↑", MacKey.up), ("↓", MacKey.down), ("→", MacKey.right),
                                       ("home", MacKey.home), ("end", MacKey.end), ("pg↑", MacKey.pageUp),
                                       ("pg↓", MacKey.pageDown), ("⌦", MacKey.forwardDelete)]
        for (t, code) in nav { stack.addArrangedSubview(button(t) { [weak self] in self?.tapKey(code) }) }

        let fkeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, code) in fkeys.enumerated() {
            stack.addArrangedSubview(button("F\(i + 1)") { [weak self] in self?.tapKey(code) })
        }

        stack.addArrangedSubview(button("⌨︎↓") { [weak self] in self?.showKeyboard(false) })
        return bar
    }

    // MARK: - Hardware keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for p in presses {
            if let key = p.key, let code = MacKey.hid[key.keyCode.rawValue] {
                send(Msg.key(code, down: true))
            } else {
                unhandled.insert(p)
            }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for p in presses {
            if let key = p.key, let code = MacKey.hid[key.keyCode.rawValue] {
                send(Msg.key(code, down: false))
            } else {
                unhandled.insert(p)
            }
        }
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }
}
