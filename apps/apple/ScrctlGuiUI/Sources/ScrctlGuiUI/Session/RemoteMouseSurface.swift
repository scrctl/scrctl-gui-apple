#if os(macOS)
import AppKit
import SwiftUI

enum MouseReleaseKey: String, CaseIterable {
    case rightOption, rightCommand, rightControl, escape

    static let preference = "spice.mouseReleaseKey"
    static let fallback = Self.rightOption
    static var current: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: preference) ?? "") ?? fallback
    }

    var title: String {
        switch self {
        case .rightOption: NSLocalizedString("Right Option", comment: "Mouse capture release key")
        case .rightCommand: NSLocalizedString("Right Command", comment: "Mouse capture release key")
        case .rightControl: NSLocalizedString("Right Control", comment: "Mouse capture release key")
        case .escape: "Esc"
        }
    }

    var hint: String {
        String(format: NSLocalizedString("Press %@ to release the mouse", comment: "Mouse capture"), title)
    }

    var code: UInt16 {
        switch self {
        case .rightOption: 61
        case .rightCommand: 54
        case .rightControl: 62
        case .escape: 53
        }
    }

    var flag: NSEvent.ModifierFlags {
        switch self {
        case .rightOption: .option
        case .rightCommand: .command
        case .rightControl: .control
        case .escape: []
        }
    }
}

// Only a standalone press/release counts. Preserve modifier chords and
// distinguish the physical right key even when both sides share one flag.
struct MouseReleaseGesture {
    let key: MouseReleaseKey
    private var armed = false

    init(_ key: MouseReleaseKey) { self.key = key }

    mutating func matches(_ type: NSEvent.EventType, code: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        let modifiers = flags.intersection([.shift, .control, .option, .command, .function])
        if key == .escape { return type == .keyDown && code == key.code && modifiers.isEmpty }
        guard type == .flagsChanged, code == key.code else {
            armed = false
            return false
        }
        let release = armed && modifiers.isEmpty
        armed = modifiers == key.flag
        return release
    }
}

struct RemoteMouseSurface: NSViewRepresentable {
    let model: SessionViewModel
    let size: CGSize
    let focusKeyboard: () -> Void

    func makeNSView(context: Context) -> RemoteMouseView {
        model.profile.usesSunshine ? SunshineMouseView() : RemoteMouseView()
    }

    func updateNSView(_ view: RemoteMouseView, context: Context) {
        view.model = model
        let interactive = model.state.isConnected && !model.isObserving && !model.inputSuspended
        if let sunshine = view as? SunshineMouseView {
            sunshine.configure(enabled: interactive, localIME: model.sunshineLocalIME)
        } else {
            view.focusKeyboard = focusKeyboard
        }
        view.cursorRect = !model.usesRelativeMouse && interactive && (model.profile.usesSunshine || model.remoteCursorImage != nil)
            ? model.displayedImageRect(in: size) : nil
    }

    static func dismantleNSView(_ view: RemoteMouseView, coordinator: ()) {
        view.model?.mouseInput.cancel()
    }
}

@MainActor
class RemoteMouseView: NSView {
    weak var model: SessionViewModel?
    var focusKeyboard: (() -> Void)?
    var cursorRect: CGRect? {
        didSet {
            if cursorRect != oldValue { window?.invalidateCursorRects(for: self) }
        }
    }

    private var flagsMonitor: Any?
    private var tracking: NSTrackingArea?
    private static let invisibleCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        super.resetCursorRects()
        if let cursorRect { addCursorRect(cursorRect.intersection(visibleRect), cursor: Self.invisibleCursor) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            self.flagsMonitor = nil
        }
        if let window {
            model?.setPhysicalModifiers([])
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
            model?.mouseInput.cancel()
        }
        super.viewWillMove(toWindow: newWindow)
        if newWindow != nil, !(self is SunshineMouseView) {
            flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                MainActor.assumeIsolated {
                    if let self, self.window?.isKeyWindow == true, self.window?.attachedSheet == nil {
                        self.updateModifiers(event.modifierFlags)
                    }
                }
                return event
            }
        }
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey),
                name: NSWindow.didResignKeyNotification, object: newWindow)
            NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey),
                name: NSApplication.didResignActiveNotification, object: nil)
        }
    }

    @objc func windowResignedKey() {
        model?.mouseInput.cancel()
        model?.clearStickyModifiers()
    }

    func updateModifiers(_ flags: NSEvent.ModifierFlags) {
        var keys: RemoteModifiers = []
        if flags.contains(.control) { keys.insert(.control) }
        if flags.contains(.option) { keys.insert(.option) }
        if flags.contains(.command) { keys.insert(.command) }
        if flags.contains(.shift) { keys.insert(.shift) }
        model?.setPhysicalModifiers(keys)
    }

    private func position(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    override func mouseDown(with event: NSEvent) {
        focusKeyboard?()
        if let model, model.usesRelativeMouse && !model.mouseCaptured {
            guard event.buttonNumber == 0, window?.isKeyWindow == true, NSApp.isActive,
                  let rect = model.displayedImageRect(in: bounds.size), rect.contains(position(event)) else { return }
            model.mouseInput.capture()
            return
        }
        updateModifiers(event.modifierFlags)
        model?.mouseInput.down(event.buttonNumber, control: false,
                               at: position(event), size: bounds.size)
    }

    override func mouseDragged(with event: NSEvent) {
        if let model, model.usesRelativeMouse {
            model.mouseInput.delta(event.deltaX, event.deltaY)
            return
        }
        model?.mouseInput.move(at: position(event), size: bounds.size, dragging: event.buttonNumber)
    }

    override func mouseUp(with event: NSEvent) {
        model?.mouseInput.up(event.buttonNumber, at: position(event), size: bounds.size)
    }

    override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func rightMouseUp(with event: NSEvent) { mouseUp(with: event) }
    override func otherMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func otherMouseUp(with event: NSEvent) { mouseUp(with: event) }

    override func mouseMoved(with event: NSEvent) {
        if let model, model.usesRelativeMouse {
            model.mouseInput.delta(event.deltaX, event.deltaY)
            return
        }
        model?.mouseInput.move(at: position(event), size: bounds.size)
    }

    override func mouseEntered(with event: NSEvent) {
        if model?.usesRelativeMouse != true { mouseMoved(with: event) }
    }

    override func scrollWheel(with event: NSEvent) {
        updateModifiers(event.modifierFlags)
        // AppKit reports content movement; the transport takes wheel steps (positive = down/right).
        model?.mouseInput.scroll(at: position(event), size: bounds.size, precise: event.hasPreciseScrollingDeltas,
                                 delta: CGSize(width: -event.scrollingDeltaX, height: -event.scrollingDeltaY),
                                 began: event.phase.contains(.began))
    }
}

/// Tracks physical button ownership so control-click stays a right press until
/// mouse-up, even if Control is released or a second mouse button is held.
@MainActor
final class RemoteMouseInput {
    private unowned let model: SessionViewModel
    private var held: [Int: PointerButton] = [:]
    private var sideButtons: Set<Int> = []
    private var lastPosition = CGPoint.zero
    private var wheelRemainder = CGSize.zero
    private var wheelMotion = GestureMotion()
    private var pointerMotion = GestureMotion(pointer: true)

    private var remainder = CGPoint.zero
    private var releaseMonitor: Any?
    private var releaseGesture: MouseReleaseGesture?
    // Keep AppKit cursor ownership balanced even on a focus or mode change.
    var setSystemCapture: (Bool) -> Bool = { capture in
        let ok = CGAssociateMouseAndMouseCursorPosition(capture ? 0 : 1) == .success
        if capture {
            if ok { NSCursor.hide() }
        } else {
            NSCursor.unhide()
        }
        return ok
    }

    init(model: SessionViewModel) { self.model = model }

    // The cursor stays over this view. Only device deltas cross the wire.
    // The click entering capture and its matching up never reach the guest.
    func capture() {
        guard model.usesRelativeMouse, !model.mouseCaptured else { return }
        guard setSystemCapture(true) else {
            NSSound.beep()
            return
        }
        let key = MouseReleaseKey.current
        model.mouseReleaseKey = key
        releaseGesture = MouseReleaseGesture(key)
        releaseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] event in
            let type = event.type
            let code: UInt16 = type == .keyDown || type == .flagsChanged ? event.keyCode : 0
            let flags = event.modifierFlags
            let release = MainActor.assumeIsolated {
                guard let self, self.releaseGesture?.matches(type, code: code, flags: flags) == true else { return false }
                self.cancel()
                return true
            }
            return release && type == .keyDown ? nil : event
        }
        if releaseMonitor == nil { cancel() }
    }

    private var mask: UInt8 {
        held.values.reduce(UInt8(0)) { $0 | (1 << ($1.rawValue - 1)) }
    }

    func delta(_ dx: CGFloat, _ dy: CGFloat) {
        guard model.usesRelativeMouse, model.mouseCaptured else { return }
        let gain = pointerMotion.gain(for: CGSize(width: dx, height: dy),
                                      at: ProcessInfo.processInfo.systemUptime, began: false)
        remainder.x += dx * gain
        remainder.y += dy * gain
        let x = Int32(clamping: Int(remainder.x))
        let y = Int32(clamping: Int(remainder.y))
        guard x != 0 || y != 0 else { return }
        remainder.x -= CGFloat(x)
        remainder.y -= CGFloat(y)
        model.sendCapturedMotion(mask: mask, dx: x, dy: y)
    }

    private func target(_ point: CGPoint, size: CGSize, clamp: Bool = false) -> CGPoint? {
        guard model.acceptsInput,
              let rect = model.displayedImageRect(in: size),
              clamp || (CGRect(origin: .zero, size: size).contains(point) && rect.contains(point))
        else { return nil }
        return SessionViewModel.normalized(point, in: rect)
    }

    func down(_ number: Int, control: Bool, at point: CGPoint, size: CGSize) {
        if model.usesRelativeMouse && !model.mouseCaptured { return }
        guard held[number] == nil, let target = target(point, size: size, clamp: model.mouseCaptured) else { return }
        let button: PointerButton
        switch number {
        case 0: button = control ? .right : .left
        case 1: button = .right
        case 2: button = .middle
        case 3, 4:
            guard model.profile.usesSunshine, sideButtons.insert(number).inserted else { return }
            if !model.mouseCaptured { send(.move, to: target) }
            model.sendSideButton(UInt8(number + 1), down: true)
            return
        default: return
        }
        let alreadyPressed = held.values.contains(button)
        held[number] = button
        send(alreadyPressed ? .move : .down, button: button, to: target)
    }

    func move(at point: CGPoint, size: CGSize, dragging number: Int? = nil) {
        if let number, held[number] == nil, !sideButtons.contains(number) { return }
        guard let target = target(point, size: size, clamp: number != nil) else { return }
        send(.move, to: target)
    }

    func up(_ number: Int, at point: CGPoint, size: CGSize) {
        if sideButtons.remove(number) != nil {
            model.sendSideButton(UInt8(number + 1), down: false)
            return
        }
        guard let button = held.removeValue(forKey: number) else { return }
        send(held.values.contains(button) ? .move : .up, button: button,
             to: target(point, size: size, clamp: true) ?? lastPosition)
    }

    func cancel() {
        defer {
            sideButtons.removeAll()
            model.releaseDesktopInput()
        }
        if let releaseMonitor {
            NSEvent.removeMonitor(releaseMonitor)
            self.releaseMonitor = nil
        }
        if model.mouseCaptured {
            if !held.isEmpty { model.sendCapturedMotion(mask: 0) }
            held.removeAll()
            pointerMotion = GestureMotion(pointer: true)
            remainder = .zero
            wheelRemainder = .zero
            _ = setSystemCapture(false)
            releaseGesture = nil
            model.mouseReleaseKey = nil
            return
        }
        for button in Set(held.values).sorted(by: { $0.rawValue < $1.rawValue }) {
            send(.up, button: button, to: lastPosition)
        }
        held.removeAll()
        wheelRemainder = .zero
    }

    private func send(_ action: PointerAction, button: PointerButton = .left, to position: CGPoint) {
        if model.mouseCaptured {
            model.sendCapturedMotion(mask: mask)
            return
        }
        lastPosition = position
        model.sendMousePointer(action, button: button, to: position)
    }

    func scroll(at point: CGPoint, size: CGSize, precise: Bool, delta: CGSize, began: Bool) {
        guard let target = target(point, size: size, clamp: model.mouseCaptured) else { return }
        if model.usesRelativeMouse && !model.mouseCaptured { return }
        if began { wheelRemainder = .zero }
        // Precise trackpad deltas are points. A conventional wheel supplies line units.
        let scale = precise
            ? wheelMotion.gain(for: delta, at: ProcessInfo.processInfo.systemUptime, began: began) / 24 : 1
        wheelRemainder.width += delta.width * scale
        wheelRemainder.height += delta.height * scale
        let x = Int32(wheelRemainder.width)
        let y = Int32(wheelRemainder.height)
        guard x != 0 || y != 0 else { return }
        wheelRemainder.width -= CGFloat(x)
        wheelRemainder.height -= CGFloat(y)
        if model.mouseCaptured && !model.profile.usesSunshine {
            if y != 0 { model.sendCapturedMotion(mask: mask, wheel: min(max(y, -128), 128)) }
            return
        }
        lastPosition = target
        model.sendMouseScroll(at: target, x: x, y: y)
    }
}
#endif
