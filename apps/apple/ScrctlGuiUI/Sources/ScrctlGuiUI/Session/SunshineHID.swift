/// UIKit supplies USB keyboard usage IDs. Translate key *positions* for the
/// GameStream keyboard, leaving composed text to SessionKeyboardProxy.
struct SunshineHIDKeyboard {
    enum Event: Equatable {
        case key(UInt16, down: Bool)
        case modifiers(RemoteModifiers)
        case consumed
    }

    private var keys: [Int: UInt16] = [:]
    private var modifiers: [Int: RemoteModifiers] = [:]
    var isEmpty: Bool { keys.isEmpty && modifiers.isEmpty }

    /// Multiple physical keys can stand for one remote key (e.g. both Enter
    /// keys or both Shift keys). Don't release it until the last key lifts.
    mutating func change(_ usage: Int, down: Bool) -> Event? {
        if let modifier = Self.modifier(usage) {
            modifiers[usage] = down ? modifier : nil
            return .modifiers(modifiers.values.reduce([]) { $0.union($1) })
        }
        guard let vk = Self.virtualKey(usage) else { return nil }
        let wasPressed = keys.values.contains(vk)
        keys[usage] = down ? vk : nil
        guard wasPressed != keys.values.contains(vk) else { return .consumed }
        return .key(vk, down: down)
    }

    static func modifier(_ usage: Int) -> RemoteModifiers? {
        switch usage {
        case 0xE0, 0xE4: .control
        case 0xE1, 0xE5: .shift
        case 0xE2, 0xE6: .option
        case 0xE3, 0xE7: .command
        default: nil
        }
    }

    // USB HID page 0x07 -> Win32 virtual-key codes.
    private static func virtualKey(_ usage: Int) -> UInt16? {
        switch usage {
        case 0x04...0x1D: UInt16(usage - 0x04 + 0x41) // A–Z
        case 0x1E...0x26: UInt16(usage - 0x1E + 0x31) // 1–9
        case 0x27: 0x30
        case 0x3A...0x45: UInt16(usage - 0x3A + 0x70) // F1–F12
        case 0x59...0x61: UInt16(usage - 0x59 + 0x61) // Numpad 1–9
        case 0x68...0x73: UInt16(usage - 0x68 + 0x7C) // F13–F24
        default: otherKeys[usage]
        }
    }

    private static let otherKeys: [Int: UInt16] = [
        0x28: 0x0D, 0x29: 0x1B, 0x2A: 0x08, 0x2B: 0x09, 0x2C: 0x20, // Enter, Esc, Backspace, Tab, Space
        0x2D: 0xBD, 0x2E: 0xBB, 0x2F: 0xDB, 0x30: 0xDD, 0x31: 0xDC, // - = [ ] backslash
        0x32: 0xDC, 0x33: 0xBA, 0x34: 0xDE, 0x35: 0xC0, 0x36: 0xBC,
        0x37: 0xBE, 0x38: 0xBF, 0x39: 0x14, // Period, slash, Caps Lock
        0x46: 0x2C, 0x47: 0x91, 0x48: 0x13, // Print Screen, Scroll Lock, Pause
        0x49: 0x2D, 0x4A: 0x24, 0x4B: 0x21, 0x4C: 0x2E, 0x4D: 0x23, 0x4E: 0x22,
        0x4F: 0x27, 0x50: 0x25, 0x51: 0x28, 0x52: 0x26, // Right, left, down, up
        0x53: 0x90, 0x54: 0x6F, 0x55: 0x6A, 0x56: 0x6D, 0x57: 0x6B, 0x58: 0x0D,
        0x62: 0x60, 0x63: 0x6E, 0x64: 0xE2, 0x65: 0x5D, // Numpad 0, decimal, ISO backslash, menu
    ]
}

/// UIKit numbers mouse buttons left/right/middle, GameStream uses left/middle/right.
struct SunshinePointerButtons {
    private var mask = 0
    var isEmpty: Bool { mask == 0 }

    mutating func update(mask next: Int, send: (UInt8, Bool) -> Void) {
        let next = next & 0x1F
        let changed = mask ^ next
        mask = next
        for (index, button) in [UInt8(1), 3, 2, 4, 5].enumerated() where changed & (1 << index) != 0 {
            send(button, next & (1 << index) != 0)
        }
    }
}
