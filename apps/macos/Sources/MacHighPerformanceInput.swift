import AppKit
import SwiftUI

/// Stamped on the serial decoder task. A newer frame can replace the
/// interruption in a one-element queue, but cannot undo its control barrier.
struct HPVideoSequence<Frame: Sendable> {
    struct Update: Sendable {
        let epoch: UInt64
        let frame: Frame?
        let interruptedAt: UInt64?
    }

    private var epoch: UInt64 = 0
    private var live = false
    private var interruptedAt: UInt64?

    mutating func publish(_ frame: Frame) -> Update {
        live = true
        return Update(epoch: epoch, frame: frame, interruptedAt: interruptedAt)
    }

    mutating func interrupt(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Update? {
        guard live else { return nil }
        live = false
        epoch &+= 1
        interruptedAt = now
        return Update(epoch: epoch, frame: nil, interruptedAt: now)
    }
}

/// Keep an existing, idle control selection only through a short video
/// outage. Start the clock at decoder loss, not at main-thread delivery.
struct HPControlPause {
    static let limit: UInt64 = 250_000_000
    let started: UInt64

    init?(start: UInt64?, consecutive: Bool, idle: Bool, focused: Bool, now: UInt64) {
        guard let start, consecutive, idle, focused, now &- start < Self.limit else { return nil }
        started = start
    }

    func remaining(at now: UInt64) -> UInt64 {
        let elapsed = now &- started
        return elapsed < Self.limit ? Self.limit - elapsed : 0
    }
}

/// The Metal canvas aspect-fits in points, independently of the backing scale.
struct HPInputGeometry {
    let width: Int
    let height: Int

    init(_ preset: String) {
        (width, height) = switch preset {
        case "4k": (3840, 2160)
        case "1080p": (1920, 1080)
        default: (1280, 720)
        }
    }

    func position(_ point: CGPoint, in bounds: CGRect, clamp: Bool) -> (UInt16, UInt16)? {
        let scale = min(bounds.width / CGFloat(width), bounds.height / CGFloat(height))
        guard scale.isFinite, scale > 0, point.x.isFinite, point.y.isFinite else { return nil }
        let x = (point.x - bounds.midX) / scale + CGFloat(width) / 2
        let y = (point.y - bounds.midY) / scale + CGFloat(height) / 2
        guard clamp || (x >= 0 && y >= 0 && x < CGFloat(width) && y < CGFloat(height)) else { return nil }
        return (UInt16(min(max(x, 0), CGFloat(width - 1))), UInt16(min(max(y, 0), CGFloat(height - 1))))
    }
}

enum HPInputRecord {
    // Core accepts standard RFB masks and converts to Apple order once.
    static func buttonMask(_ number: Int, control: Bool) -> UInt8? {
        switch number {
        case 0: control ? 4 : 1
        case 1: 4
        case 2: 2
        default: nil
        }
    }

    static let release = Data([3, 0, 0, 0, 0, 0, 0, 0])

    static func key(_ code: UInt16, down: Bool) -> Data {
        Data([2, down ? 1 : 0, UInt8(code >> 8), UInt8(truncatingIfNeeded: code), 0, 0, 0, 0])
    }

    static func pointer(_ position: (UInt16, UInt16), mask: UInt8, dx: Int = 0, dy: Int = 0) -> Data {
        let (x, y) = position
        return Data([1, mask, UInt8(x >> 8), UInt8(truncatingIfNeeded: x),
                     UInt8(y >> 8), UInt8(truncatingIfNeeded: y),
                     UInt8(truncatingIfNeeded: min(max(dx, -32), 32)),
                     UInt8(truncatingIfNeeded: min(max(dy, -32), 32))])
    }
}

/// Only the frontmost session's own view receives events. No event monitor.
struct HPInputSurface: NSViewRepresentable {
    let geometry: HPInputGeometry
    let send: (Data) -> Void

    var onCreate: (Surface) -> Void = { _ in }

    func makeNSView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        onCreate(view)
        return view
    }
    func updateNSView(_ view: Surface, context: Context) {
        view.geometry = geometry
        view.send = send
    }
    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.releaseAll()
        view.send = nil
    }

    final class Surface: NSView, @MainActor NSTextInputClient {
        var localIME = false {
            willSet { if newValue != localIME { releaseAll() } }
        }
        var commit: ((String) -> Void)?
        private var marked = ""
        private var selection = NSRange(location: NSNotFound, length: 0)

        private func plainText(_ value: Any) -> String {
            (value as? NSAttributedString)?.string ?? (value as? String ?? "")
        }

        func hasMarkedText() -> Bool { !marked.isEmpty }
        func markedRange() -> NSRange {
            NSRange(location: marked.isEmpty ? NSNotFound : 0, length: marked.utf16.count)
        }
        func selectedRange() -> NSRange { selection }
        func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
            guard localIME else { return }
            marked = plainText(value)
            selection = selectedRange
        }
        func unmarkText() {
            marked = ""
            selection = NSRange(location: NSNotFound, length: 0)
        }
        func insertText(_ value: Any, replacementRange: NSRange) {
            unmarkText()
            let text = plainText(value)
            guard localIME, window?.isKeyWindow == true, !text.isEmpty else { return }
            commit?(text)
        }
        func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
        func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
            guard let sub = Range(range, in: marked) else { return nil }
            actualRange?.pointee = range
            return NSAttributedString(string: String(marked[sub]))
        }
        func characterIndex(for point: NSPoint) -> Int { NSNotFound }
        func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
            guard let window else { return .zero }
            let anchor = NSRect(x: bounds.midX, y: bounds.midY, width: 1, height: 20)
            return window.convertToScreen(convert(anchor, to: nil))
        }

        var geometry = HPInputGeometry("720p")
        var send: ((Data) -> Void)?
        // Filter before mutating the button mask, key set or scroll remainder.
        var acceptsEvent: (NSEvent) -> Bool = { _ in true }
        private var held: [Int: UInt8] = [:]
        private var mask: UInt8 { held.values.reduce(0, |) }
        private var keys = Set<UInt16>()
        var idle: Bool { held.isEmpty && keys.isEmpty }
        var scrollGain: ((CGSize, TimeInterval, Bool) -> CGFloat)?
        private var wheel = CGPoint.zero
        private var tracking: NSTrackingArea?

        override var acceptsFirstResponder: Bool { true }
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            guard let window else { releaseAll(); return }
            NotificationCenter.default.addObserver(self, selector: #selector(releaseAll),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            window.makeFirstResponder(self)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
                                      owner: self, userInfo: nil)
            tracking = area
            addTrackingArea(area)
        }

        override func resignFirstResponder() -> Bool {
            releaseAll()
            return true
        }

        @objc func releaseAll() {
            if hasMarkedText() {
                unmarkText()
                inputContext?.discardMarkedText()
            }
            if !held.isEmpty || !keys.isEmpty { send?(HPInputRecord.release) }
            held.removeAll()
            keys.removeAll()
            wheel = .zero
        }

        private func position(_ event: NSEvent, clamp: Bool = false) -> (UInt16, UInt16)? {
            guard acceptsEvent(event), window?.isKeyWindow == true else { return nil }
            return geometry.position(convert(event.locationInWindow, from: nil), in: bounds, clamp: clamp)
        }

        private func button(_ event: NSEvent) -> Int {
            switch event.type {
            case .leftMouseDown, .leftMouseUp, .leftMouseDragged: 0
            case .rightMouseDown, .rightMouseUp, .rightMouseDragged: 1
            default: event.buttonNumber == 2 ? 2 : -1
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let point = position(event) else { return }
            window?.makeFirstResponder(self)
            let number = button(event)
            guard let bit = HPInputRecord.buttonMask(number, control: event.modifierFlags.contains(.control)) else { return }
            held[number] = bit
            send?(HPInputRecord.pointer(point, mask: mask))
        }

        override func mouseUp(with event: NSEvent) {
            guard held[button(event)] != nil else { return }
            guard acceptsEvent(event) else { return }
            guard let point = position(event, clamp: true) else { releaseAll(); return }
            held.removeValue(forKey: button(event))
            send?(HPInputRecord.pointer(point, mask: mask))
        }

        override func mouseMoved(with event: NSEvent) {
            guard let point = position(event, clamp: mask != 0) else { return }
            send?(HPInputRecord.pointer(point, mask: mask))
        }
        override func mouseDragged(with event: NSEvent) {
            if held[button(event)] != nil { mouseMoved(with: event) }
        }
        override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
        override func rightMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
        override func rightMouseUp(with event: NSEvent) { mouseUp(with: event) }
        override func otherMouseDown(with event: NSEvent) { mouseDown(with: event) }
        override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
        override func otherMouseUp(with event: NSEvent) { mouseUp(with: event) }

        override func scrollWheel(with event: NSEvent) {
            guard let point = position(event) else { return }
            if event.phase.contains(.began) { wheel = .zero }
            let delta = CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY)
            let gain = event.hasPreciseScrollingDeltas
                ? (scrollGain?(delta, event.timestamp, event.phase.contains(.began)) ?? 1) / 24 : 1
            wheel.x -= delta.width * gain
            wheel.y -= delta.height * gain
            let dx = Int(wheel.x), dy = Int(wheel.y)
            wheel.x -= CGFloat(dx)
            wheel.y -= CGFloat(dy)
            if dx != 0 || dy != 0 { send?(HPInputRecord.pointer(point, mask: mask, dx: dx, dy: dy)) }
        }

        override func keyDown(with event: NSEvent) {
            guard acceptsEvent(event), window?.isKeyWindow == true else { return }
            if localIME && event.type == .keyDown &&
                event.modifierFlags.intersection([.command, .control]).isEmpty &&
                (hasMarkedText() || ![36, 48, 51, 53, 76, 117, 123, 124, 125, 126].contains(event.keyCode)) &&
                (hasMarkedText() || !event.modifierFlags.contains(.function)) {
                interpretKeyEvents([event])
                return
            }
            if event.type == .keyDown && event.isARepeat && !keys.contains(event.keyCode) { return }
            keys.insert(event.keyCode)
            send?(HPInputRecord.key(event.keyCode, down: true))
        }
        override func keyUp(with event: NSEvent) {
            guard acceptsEvent(event) else { return }
            if keys.remove(event.keyCode) != nil { send?(HPInputRecord.key(event.keyCode, down: false)) }
        }
        override func flagsChanged(with event: NSEvent) {
            if localIME && [56, 60, 58, 61].contains(event.keyCode) &&
                event.modifierFlags.intersection([.command, .control]).isEmpty &&
                !keys.contains(event.keyCode) { return }
            let flag: NSEvent.ModifierFlags
            switch event.keyCode {
            case 54, 55: flag = .command
            case 56, 60: flag = .shift
            case 58, 61: flag = .option
            case 59, 62: flag = .control
            default: return
            }
            if event.modifierFlags.contains(flag) && !keys.contains(event.keyCode) {
                keyDown(with: event)
            } else {
                keyUp(with: event)
            }
        }
    }
}
