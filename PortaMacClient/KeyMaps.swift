//  Keyboard mapping tables: iOS hardware keys (HID usage) and characters -> macOS virtual key codes.

import UIKit

enum MacKey {
    static let returnKey: UInt16 = 36
    static let tab: UInt16 = 48
    static let space: UInt16 = 49
    static let delete: UInt16 = 51
    static let escape: UInt16 = 53
    static let command: UInt16 = 55
    static let shift: UInt16 = 56
    static let option: UInt16 = 58
    static let control: UInt16 = 59
    static let forwardDelete: UInt16 = 117
    static let left: UInt16 = 123
    static let right: UInt16 = 124
    static let down: UInt16 = 125
    static let up: UInt16 = 126
    static let home: UInt16 = 115
    static let end: UInt16 = 119
    static let pageUp: UInt16 = 116
    static let pageDown: UInt16 = 121

    static func keyCode(for modifier: KeyModifiers) -> UInt16? {
        switch modifier {
        case .command: return command
        case .shift: return shift
        case .option: return option
        case .control: return control
        default: return nil
        }
    }

    /// HID usage (UIKeyboardHIDUsage.rawValue) -> mac virtual key code.
    static let hid: [Int: UInt16] = {
        var m: [Int: UInt16] = [:]
        let letters: [UInt16] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6] // a…z
        for (i, code) in letters.enumerated() { m[0x04 + i] = code }
        let digits: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29] // 1…9, 0
        for (i, code) in digits.enumerated() { m[0x1E + i] = code }
        let rest: [Int: UInt16] = [
            0x28: 36, 0x29: 53, 0x2A: 51, 0x2B: 48, 0x2C: 49, 0x2D: 27, 0x2E: 24, 0x2F: 33,
            0x30: 30, 0x31: 42, 0x33: 41, 0x34: 39, 0x35: 50, 0x36: 43, 0x37: 47, 0x38: 44,
            0x39: 57,
            0x3A: 122, 0x3B: 120, 0x3C: 99, 0x3D: 118, 0x3E: 96, 0x3F: 97,
            0x40: 98, 0x41: 100, 0x42: 101, 0x43: 109, 0x44: 103, 0x45: 111,
            0x49: 114, 0x4A: 115, 0x4B: 116, 0x4C: 117, 0x4D: 119, 0x4E: 121,
            0x4F: 124, 0x50: 123, 0x51: 125, 0x52: 126,
            0x64: 10, // non-US backslash / section
            0xE0: 59, 0xE1: 56, 0xE2: 58, 0xE3: 55, 0xE4: 62, 0xE5: 60, 0xE6: 61, 0xE7: 54,
        ]
        m.merge(rest) { a, _ in a }
        return m
    }()

    /// Character -> (mac key code, needs shift) on a US layout. Used when a
    /// modifier is active so shortcuts like ⌘C reach the Mac as real key presses.
    static func forCharacter(_ ch: Character) -> (code: UInt16, shift: Bool)? {
        if let code = plain[ch] { return (code, false) }
        if let code = shifted[ch] { return (code, true) }
        let lower = Character(ch.lowercased())
        if ch.isUppercase, let code = plain[lower] { return (code, true) }
        return nil
    }

    private static let plain: [Character: UInt16] = {
        var m: [Character: UInt16] = [:]
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        let codes: [UInt16] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
        for (c, k) in zip(letters, codes) { m[c] = k }
        for (c, k) in zip(Array("1234567890"), [18, 19, 20, 21, 23, 22, 26, 28, 25, 29] as [UInt16]) { m[c] = k }
        let punct: [Character: UInt16] = ["-": 27, "=": 24, "[": 33, "]": 30, "\\": 42, ";": 41, "'": 39,
                                          "`": 50, ",": 43, ".": 47, "/": 44, " ": 49, "\n": 36, "\t": 48]
        m.merge(punct) { a, _ in a }
        return m
    }()

    private static let shifted: [Character: UInt16] = [
        "_": 27, "+": 24, "{": 33, "}": 30, "|": 42, ":": 41, "\"": 39, "~": 50, "<": 43, ">": 47, "?": 44,
        "!": 18, "@": 19, "#": 20, "$": 21, "%": 23, "^": 22, "&": 26, "*": 28, "(": 25, ")": 29,
    ]
}
