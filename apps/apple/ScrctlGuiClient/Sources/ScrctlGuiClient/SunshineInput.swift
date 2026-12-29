import Foundation
import ScrctlGuiCore
import ScrctlGuiUI

/// The synchronous input half of GsSession. Tests exercise the same conversion
/// and ordering as a live stream without opening a host or creating an identity.
protocol SunshineInputSink: AnyObject {
    func mouseAbsolute(x: UInt16, y: UInt16, width: UInt16, height: UInt16)
    func mouseRelative(dx: Int16, dy: Int16)
    func mouseButton(button: UInt8, pressed: Bool)
    func scroll(vertical: Int16, horizontal: Int16)
    func key(vk: UInt16, pressed: Bool, modifiers: UInt8)
    func text(text: String)
    func releaseInput()
}

extension GsSession: SunshineInputSink {}

@MainActor
struct SunshineInput {
    var width = 0
    var height = 0
    private var buttons: UInt8 = 0
    private var heldKeys: Set<UInt16> = []
    private var modifiers: RemoteModifiers = []

    mutating func release(session: any SunshineInputSink) {
        buttons = 0
        heldKeys.removeAll(keepingCapacity: true)
        modifiers = []
        session.releaseInput()
    }

    private func position(_ x: Double, _ y: Double, session: any SunshineInputSink) -> Bool {
        // The control record stores each inclusive maximum in a signed Int16.
        guard (2...32768).contains(width), (2...32768).contains(height),
              (0...1).contains(x), (0...1).contains(y) else { return false }
        let w = UInt16(width)
        let h = UInt16(height)
        // The canvas may clamp a drag ending beyond its right or bottom edge to 1.
        session.mouseAbsolute(x: min(UInt16(x * Double(w)), w - 1),
                              y: min(UInt16(y * Double(h)), h - 1), width: w, height: h)
        return true
    }

    mutating func pointer(_ event: PointerEvent, session: any SunshineInputSink) {
        let button = UInt8(event.button.rawValue)
        if event.isRelative {
            guard event.x.isFinite, event.y.isFinite, (2...32768).contains(width), (2...32768).contains(height) else {
                if event.action == .up { setButton(button, down: false, session: session) }
                return
            }
            let x = max(-1, min(event.x, 1)) * Double(width)
            let y = max(-1, min(event.y, 1)) * Double(height)
            session.mouseRelative(dx: Int16(clamping: Int(x.rounded())), dy: Int16(clamping: Int(y.rounded())))
        } else if !position(event.x, event.y, session: session), event.action != .up {
            return
        }
        if event.action != .move { setButton(button, down: event.action == .down, session: session) }
    }

    mutating func sideButton(_ button: UInt8, down: Bool, session: any SunshineInputSink) {
        guard button == 4 || button == 5 else { return }
        setButton(button, down: down, session: session)
    }

    private mutating func setButton(_ button: UInt8, down: Bool, session: any SunshineInputSink) {
        let bit = UInt8(1) << (button - 1)
        guard (buttons & bit != 0) != down else { return }
        if down { buttons |= bit } else { buttons &= ~bit }
        session.mouseButton(button: button, pressed: down)
    }

    mutating func relative(mask: UInt8, dx: Int32, dy: Int32, wheel: Int32, session: any SunshineInputSink) {
        // The captured mouse sends a snapshot of the three standard buttons.
        // Side buttons arrive separately and must survive motion and wheel events.
        for button: UInt8 in 1...3 {
            setButton(button, down: mask & (1 << (button - 1)) != 0, session: session)
        }
        if dx != 0 || dy != 0 {
            session.mouseRelative(dx: Int16(clamping: dx), dy: Int16(clamping: dy))
        }
        if wheel != 0 { Self.wheel(x: 0, y: wheel, session: session) }
    }

    func scroll(at point: CGPoint, stepsX: Int32, stepsY: Int32, session: any SunshineInputSink, absolute: Bool = true) {
        guard stepsX != 0 || stepsY != 0, !absolute || position(point.x, point.y, session: session) else { return }
        Self.wheel(x: stepsX, y: stepsY, session: session)
    }

    private static func wheel(x: Int32, y: Int32, session: any SunshineInputSink) {
        // UI steps are positive down/right. GameStream takes 120 units up/right.
        session.scroll(vertical: Int16(clamping: -Int64(y) * 120), horizontal: Int16(clamping: Int64(x) * 120))
    }

    private static let flags: [(modifier: RemoteModifiers, vk: UInt16, wire: UInt8)] = [
        (.shift, 0xA0, 1), (.control, 0xA2, 2), (.option, 0xA4, 4), (.command, 0x5B, 8)
    ]

    private var wireModifiers: UInt8 {
        Self.flags.reduce(0) { modifiers.contains($1.modifier) ? $0 | $1.wire : $0 }
    }

    mutating func modifier(_ modifier: RemoteModifiers, down: Bool, session: any SunshineInputSink) {
        for flag in Self.flags where modifier.contains(flag.modifier) && modifiers.contains(flag.modifier) != down {
            if down { modifiers.insert(flag.modifier) } else { modifiers.remove(flag.modifier) }
            session.key(vk: flag.vk, pressed: down, modifiers: wireModifiers)
        }
    }

    mutating func physicalKey(_ virtualKey: UInt16, down: Bool, session: any SunshineInputSink) {
        guard (1...255).contains(virtualKey) else { return }
        // Drop typematic repeats and unmatched ups after a pause or focus loss.
        guard down ? heldKeys.insert(virtualKey).inserted : heldKeys.remove(virtualKey) != nil else { return }
        session.key(vk: virtualKey, pressed: down, modifiers: wireModifiers)
    }

    private mutating func tap(_ vk: UInt16, with requested: RemoteModifiers, session: any SunshineInputSink) {
        guard !heldKeys.contains(vk) else { return }
        let extra = requested.subtracting(modifiers)
        modifier(extra, down: true, session: session)
        session.key(vk: vk, pressed: true, modifiers: wireModifiers)
        session.key(vk: vk, pressed: false, modifiers: wireModifiers)
        for flag in Self.flags.reversed() where extra.contains(flag.modifier) {
            modifier(flag.modifier, down: false, session: session)
        }
    }

    mutating func key(_ event: RemoteKeyEvent, session: any SunshineInputSink) {
        let vk: UInt16
        switch event.key {
        case .text(let text):
            // Text commits, including a composed IME string, are independent of
            // the host's keyboard layout. A chord must use a Windows key instead.
            guard !text.isEmpty, !text.utf8.contains(0) else { return }
            let chord = event.modifiers.union(modifiers)
            if chord.isEmpty && !["\r", "\n", "\r\n", "\t"].contains(text) {
                Self.commit(text, session: session)
                return
            }
            for character in text {
                guard let key = Self.shortcut(character) else { continue }
                tap(key.vk, with: key.shift ? event.modifiers.union(.shift) : event.modifiers, session: session)
            }
            return
        case .escape: vk = 0x1B
        case .tab: vk = 0x09
        case .returnKey: vk = 0x0D
        case .backspace: vk = 0x08
        case .deleteForward: vk = 0x2E
        case .insert: vk = 0x2D
        case .arrowLeft: vk = 0x25
        case .arrowUp: vk = 0x26
        case .arrowRight: vk = 0x27
        case .arrowDown: vk = 0x28
        case .home: vk = 0x24
        case .end: vk = 0x23
        case .pageUp: vk = 0x21
        case .pageDown: vk = 0x22
        case .function(let n):
            guard (1...24).contains(n) else { return }
            vk = UInt16(0x6F + n)
        }
        tap(vk, with: event.modifiers, session: session)
    }

    private static func commit(_ text: String, session: any SunshineInputSink) {
        // Core bounds one queued commit to 4096 bytes before it packetizes UTF-8.
        let limit = 4096
        guard text.utf8.count > limit else {
            session.text(text: text)
            return
        }
        var part = ""
        for scalar in text.unicodeScalars {
            if part.utf8.count + scalar.utf8.count > limit {
                session.text(text: part)
                part.removeAll(keepingCapacity: true)
            }
            part.unicodeScalars.append(scalar)
        }
        if !part.isEmpty { session.text(text: part) }
    }

    private static func shortcut(_ character: Character) -> (vk: UInt16, shift: Bool)? {
        switch character {
        case "\r", "\n", "\r\n": return (0x0D, false)
        case "\t": return (0x09, false)
        case " ": return (0x20, false)
        default: break
        }
        if let value = character.asciiValue {
            switch value {
            case 97...122: return (UInt16(value - 32), false)
            case 65...90: return (UInt16(value), true)
            case 48...57: return (UInt16(value), false)
            default: break
            }
        }
        let plain = Array("0123456789;=,-./`[\\]'")
        let shift = Array(")!@#$%^&*(:+<_>?~{|}\"")
        let vk: [UInt16] = [0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39,
                             0xBA, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF, 0xC0, 0xDB, 0xDC, 0xDD, 0xDE]
        if let index = plain.firstIndex(of: character) { return (vk[index], false) }
        if let index = shift.firstIndex(of: character) { return (vk[index], true) }
        return nil
    }
}
