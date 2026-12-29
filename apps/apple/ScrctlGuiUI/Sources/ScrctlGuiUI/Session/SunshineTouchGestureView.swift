#if os(iOS)
import UIKit

/// The canvas receives hardware input only in its own active window.
/// Finger gestures, zoom, text entry and the accessory row stay on the shared paths.
final class SunshineTouchGestureView: TouchGestureView, SunshineGamepadSurface {
    private var keyboard = SunshineHIDKeyboard()
    private var buttons = SunshinePointerButtons()
    private var sceneActive = false
    private var model: SessionViewModel? { handlers?.sunshineModel }

    override init() {
        super.init()
        registerForTraitChanges([UITraitActiveAppearance.self]) { (view: SunshineTouchGestureView, _) in
            view.model?.gamepads.focus(view)
        }
        // Do not recognize a mouse click as a tap or a long press, or a
        // physical drag as a touchpad gesture. Pencil still behaves as touch.
        for recognizer in gestureRecognizers ?? [] {
            recognizer.allowedTouchTypes = [UITouch.TouchType.direct, .pencil].map { NSNumber(value: $0.rawValue) }
        }
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        addGestureRecognizer(hover)

        let wheel = UIPanGestureRecognizer(target: self, action: #selector(scrolled))
        wheel.allowedTouchTypes = []
        wheel.allowedScrollTypesMask = .all
        addGestureRecognizer(wheel)
    }

    private var acceptingInput: Bool {
        guard sceneActive, let model else { return false }
        return model.acceptsInput && model.frameSize != nil && !model.showingDisconnectRequest
    }

    override var canBecomeFirstResponder: Bool {
        acceptingInput && model?.isKeyboardActive == false && window?.isKeyWindow == true
    }

    var gamepadModel: SessionViewModel? { model }

    var hasGamepadFocus: Bool {
        sceneActive && window?.isKeyWindow == true && window?.windowScene?.activationState == .foregroundActive &&
            traitCollection.activeAppearance != .inactive
    }

    func updateFocus(active: Bool) {
        if sceneActive != active {
            sceneActive = active
            model?.gamepads.focus(self)
        }
        if !acceptingInput || model?.isKeyboardActive == true {
            releaseHeldInput()
            if isFirstResponder { _ = resignFirstResponder() }
        } else if !isFirstResponder {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.canBecomeFirstResponder, !self.isFirstResponder else { return }
                self.becomeFirstResponder()
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: UIWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: UIWindow.didResignKeyNotification, object: nil)
        model?.gamepads.blur(self)
        guard let window else {
            releaseHeldInput()
            return
        }
        center.addObserver(self, selector: #selector(windowFocused(_:)), name: UIWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(windowBlurred), name: UIWindow.didResignKeyNotification, object: window)
        model?.gamepads.focus(self)
        updateFocus(active: sceneActive)
    }

    @objc private func windowFocused(_ notification: Notification) {
        guard notification.object as? UIWindow === window else {
            model?.gamepads.blur(self)
            return
        }
        model?.gamepads.focus(self)
        updateFocus(active: sceneActive)
    }

    @objc private func windowBlurred() {
        model?.gamepads.blur(self)
        releaseHeldInput()
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { releaseHeldInput() }
        return resigned
    }

    @objc private func releaseHeldInput() {
        guard !keyboard.isEmpty || !buttons.isEmpty else { return }
        keyboard = SunshineHIDKeyboard()
        buttons = SunshinePointerButtons()
        model?.releaseDesktopInput()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = forward(presses, down: true)
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = forward(presses, down: false)
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = forward(presses, down: false)
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }

    private func forward(_ presses: Set<UIPress>, down: Bool) -> Set<UIPress> {
        guard canBecomeFirstResponder, let model else { return presses }
        var rest = presses
        // Apply a modifier before the key it affects, and lift it last.
        for handlingModifiers in [down, !down] {
            for press in presses {
                guard let usage = press.key?.keyCode.rawValue,
                      (SunshineHIDKeyboard.modifier(usage) != nil) == handlingModifiers,
                      let event = keyboard.change(usage, down: down) else { continue }
                rest.remove(press)
                switch event {
                case .key(let vk, let pressed): model.sendPhysicalKey(vk, down: pressed)
                case .modifiers(let flags): model.setPhysicalModifiers(flags)
                case .consumed: break
                }
            }
        }
        return rest
    }

    private func target(at point: CGPoint) -> CGPoint? {
        guard acceptingInput, window?.isKeyWindow == true,
              let rect = model?.displayedImageRect(in: bounds.size),
              !buttons.isEmpty || (bounds.contains(point) && rect.contains(point)) else { return nil }
        return SessionViewModel.normalized(point, in: rect)
    }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        guard gesture.state == .began || gesture.state == .changed, buttons.isEmpty,
              let target = target(at: gesture.location(in: self)) else { return }
        model?.sendMousePointer(.move, button: .left, to: target)
    }

    @objc private func scrolled(_ gesture: UIPanGestureRecognizer) {
        guard let model else { return }
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        if gesture.state == .began || gesture.state == .changed {
            guard let target = target(at: gesture.location(in: self)) else { return }
            model.sendMousePointer(.move, button: .left, to: target)
            model.scrollGesture(CGSize(width: -delta.x, height: -delta.y), began: gesture.state == .began)
        } else {
            model.endScrollGesture()
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Two Stage Manager scenes may be active. A tap selects this canvas.
        model?.gamepads.focus(self)
        if let touch = touches.first(where: { $0.type == .indirectPointer }) {
            pointer(touch, mask: event?.buttonMask.rawValue ?? 0)
        } else {
            super.touchesBegan(touches, with: event)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first(where: { $0.type == .indirectPointer }) {
            if !buttons.isEmpty { pointer(touch, mask: event?.buttonMask.rawValue ?? 0) }
        } else {
            super.touchesMoved(touches, with: event)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first(where: { $0.type == .indirectPointer }) {
            if !buttons.isEmpty { pointer(touch, mask: 0) }
        } else {
            super.touchesEnded(touches, with: event)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first(where: { $0.type == .indirectPointer }) {
            if !buttons.isEmpty { pointer(touch, mask: 0) }
        } else {
            super.touchesCancelled(touches, with: event)
        }
    }

    private func pointer(_ touch: UITouch, mask: Int) {
        guard let model, let position = target(at: touch.location(in: self)) else {
            if !buttons.isEmpty { releaseHeldInput() }
            return
        }
        model.sendMousePointer(.move, button: .left, to: position)
        buttons.update(mask: mask) { number, down in
            if let button = PointerButton(rawValue: Int(number)) {
                model.sendMousePointer(down ? .down : .up, button: button, to: position)
            } else {
                model.sendSideButton(number, down: down)
            }
        }
    }
}
#endif
