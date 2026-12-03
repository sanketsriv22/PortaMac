//  Turns PortaMac input messages into real macOS mouse/keyboard events.
//  Requires the Accessibility permission (System Settings › Privacy & Security).

import AppKit
import CoreGraphics

final class InputInjector {
    /// Bounds of the display being streamed (global CG coordinates, points).
    var displayBounds: CGRect = CGDisplayBounds(CGMainDisplayID())

    private let source: CGEventSource? = {
        let s = CGEventSource(stateID: .hidSystemState)
        s?.localEventsSuppressionInterval = 0
        return s
    }()
    private var buttonsDown = Set<MouseButton>()
    /// Modifiers currently held by the client (from modifier key events).
    private var heldFlags = CGEventFlags()

    private var cursor: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    /// Union of all active displays, so relative motion can cross screens.
    private var desktopBounds: CGRect {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return displayBounds }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.map { CGDisplayBounds($0) }.reduce(CGRect.null) { $0.union($1) }
    }

    // MARK: Mouse

    func moveRelative(dx: CGFloat, dy: CGFloat) {
        let p = cursor
        let b = desktopBounds
        let target = CGPoint(x: min(max(p.x + dx, b.minX), b.maxX - 1),
                             y: min(max(p.y + dy, b.minY), b.maxY - 1))
        postMove(to: target, dx: dx, dy: dy)
    }

    func moveAbsolute(nx: CGFloat, ny: CGFloat) {
        let b = displayBounds
        let target = CGPoint(x: b.minX + min(max(nx, 0), 1) * (b.width - 1),
                             y: b.minY + min(max(ny, 0), 1) * (b.height - 1))
        let p = cursor
        postMove(to: target, dx: target.x - p.x, dy: target.y - p.y)
    }

    private func postMove(to point: CGPoint, dx: CGFloat, dy: CGFloat) {
        let type: CGEventType
        let button: CGMouseButton
        if buttonsDown.contains(.left) { type = .leftMouseDragged; button = .left }
        else if buttonsDown.contains(.right) { type = .rightMouseDragged; button = .right }
        else if buttonsDown.contains(.middle) { type = .otherMouseDragged; button = .center }
        else { type = .mouseMoved; button = .left }

        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
        e.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
        e.flags = heldFlags
        e.post(tap: .cghidEventTap)
    }

    func button(_ b: MouseButton, down: Bool, clickCount: Int) {
        let type: CGEventType
        let cgButton: CGMouseButton
        switch b {
        case .left:   type = down ? .leftMouseDown : .leftMouseUp;   cgButton = .left
        case .right:  type = down ? .rightMouseDown : .rightMouseUp; cgButton = .right
        case .middle: type = down ? .otherMouseDown : .otherMouseUp; cgButton = .center
        }
        if down { buttonsDown.insert(b) } else { buttonsDown.remove(b) }

        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: cursor, mouseButton: cgButton) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        e.flags = heldFlags
        e.post(tap: .cghidEventTap)
    }

    /// Releases anything still held (called on disconnect so nothing gets stuck).
    func releaseAll() {
        for b in buttonsDown { button(b, down: false, clickCount: 1) }
        for (code, flag) in Self.modifierKeys where heldFlags.contains(flag) {
            key(code: code, down: false, flags: [])
        }
        heldFlags = []
    }

    // MARK: Scroll

    func scroll(dx: CGFloat, dy: CGFloat) {
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                              wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0) else { return }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.flags = heldFlags
        e.post(tap: .cghidEventTap)
    }

    // MARK: Keyboard

    /// Modifier virtual key codes -> the flag they control.
    static let modifierKeys: [UInt16: CGEventFlags] = [
        55: .maskCommand, 54: .maskCommand,
        56: .maskShift, 60: .maskShift,
        58: .maskAlternate, 61: .maskAlternate,
        59: .maskControl, 62: .maskControl,
        63: .maskSecondaryFn,
    ]

    func key(code: UInt16, down: Bool, flags: UInt32) {
        if let modFlag = Self.modifierKeys[code] {
            if down { heldFlags.insert(modFlag) } else { heldFlags.remove(modFlag) }
        }
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down) else { return }
        var f = heldFlags.union(CGEventFlags(rawValue: UInt64(flags)))
        // Arrow / navigation keys normally carry these flags on a real keyboard.
        if (123...126).contains(code) { f.insert(.maskNumericPad); f.insert(.maskSecondaryFn) }
        if [115, 116, 117, 119, 121].contains(code) { f.insert(.maskSecondaryFn) }
        e.flags = f
        e.post(tap: .cghidEventTap)
    }

    func tap(code: UInt16, flags: CGEventFlags = []) {
        key(code: code, down: true, flags: UInt32(truncatingIfNeeded: flags.rawValue))
        key(code: code, down: false, flags: UInt32(truncatingIfNeeded: flags.rawValue))
    }

    /// Types arbitrary Unicode text, independent of the Mac's keyboard layout.
    func type(_ text: String) {
        for ch in text {
            switch ch {
            case "\n", "\r", "\r\n": tap(code: 36)   // Return
            case "\t": tap(code: 48)                 // Tab
            default:
                let utf16 = Array(String(ch).utf16)
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                    e.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                    e.flags = []
                    e.post(tap: .cghidEventTap)
                }
            }
        }
    }
}
