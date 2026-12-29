#if os(macOS)
import AppKit
import Carbon.HIToolbox

/// Only the frontmost canvas receives hardware keys. AppKit first handles local
/// menu shortcuts. Keeping the key-up path allows games to track held keys.
final class SunshineMouseView: RemoteMouseView, SunshineGamepadSurface, @MainActor NSTextInputClient {
    private var enabled = false
    private var localIME = false
    private var marked = ""
    private var selected = NSRange(location: NSNotFound, length: 0)

    override var acceptsFirstResponder: Bool { true }

    private var canPoint: Bool {
        enabled && model?.acceptsInput == true && window?.isKeyWindow == true &&
            window?.attachedSheet == nil && NSApp.isActive
    }

    private var canType: Bool { canPoint && window?.firstResponder === self }

    func configure(enabled: Bool, localIME: Bool) {
        guard enabled != self.enabled || localIME != self.localIME else { return }
        let wasEnabled = self.enabled
        let switched = self.localIME != localIME
        self.enabled = enabled
        self.localIME = localIME
        if !enabled || switched { discardComposition() }
        if enabled && !wasEnabled {
            gamepadFocused()
            focusOnConnect()
        }
    }

    var gamepadModel: SessionViewModel? { model }

    var hasGamepadFocus: Bool {
        window?.isKeyWindow == true && window?.attachedSheet == nil && NSApp.isActive
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        model?.gamepads.blur(self)
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didEndSheetNotification,
                     NSWindow.willBeginSheetNotification, NSApplication.didBecomeActiveNotification] {
            center.removeObserver(self, name: name, object: nil)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didEndSheetNotification] {
            center.addObserver(self, selector: #selector(gamepadFocused), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(gamepadBlurred), name: NSWindow.willBeginSheetNotification, object: window)
        center.addObserver(self, selector: #selector(gamepadFocused), name: NSApplication.didBecomeActiveNotification, object: nil)
        gamepadFocused()
        if enabled { focusOnConnect() }
    }

    @objc private func gamepadFocused() { model?.gamepads.focus(self) }
    @objc private func gamepadBlurred() { model?.gamepads.blur(self) }

    private func focusOnConnect() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.enabled, let window = self.window, window.attachedSheet == nil,
                  !(window.firstResponder is NSTextView) else { return }
            window.makeFirstResponder(self)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard canPoint,
              let rect = model?.displayedImageRect(in: bounds.size),
              rect.contains(convert(event.locationInWindow, from: nil)) else { return }
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        guard canPoint else { return }
        super.mouseMoved(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        // macOS can send scroll events to the window under the pointer even
        // while another session is frontmost.
        guard canPoint else { return }
        super.scrollWheel(with: event)
    }

    override func resignFirstResponder() -> Bool {
        windowResignedKey()
        return true
    }

    override func windowResignedKey() {
        if !hasGamepadFocus { gamepadBlurred() }
        discardComposition()
        super.windowResignedKey()
    }

    override func flagsChanged(with event: NSEvent) {
        guard canType else { return }
        if event.keyCode == kVK_CapsLock {
            model?.sendPhysicalKey(0x14, down: true)
            model?.sendPhysicalKey(0x14, down: false)
            return
        }
        // Command alone may be opening an app menu. Forward it with a
        // remote chord, so Command-W cannot open the host's Start menu.
        updateModifiers(event.modifierFlags.subtracting(.command))
    }

    override func keyDown(with event: NSEvent) {
        guard canType else { return }
        let key = Self.virtualKey(event.keyCode)
        if localIME && event.modifierFlags.intersection([.control, .command]).isEmpty &&
            (hasMarkedText() || Self.isTextKey(key)) {
            model?.setPhysicalModifiers([])
            interpretKeyEvents([event])
            return
        }
        guard !event.isARepeat, let key else { return }
        updateModifiers(event.modifierFlags)
        model?.sendPhysicalKey(key, down: true)
        // AppKit can suppress the matching key-up for Command shortcuts.
        // Send a complete tap for these chords and keep other physical keys held.
        if event.modifierFlags.contains(.command) { model?.sendPhysicalKey(key, down: false) }
    }

    override func keyUp(with event: NSEvent) {
        guard canType, let key = Self.virtualKey(event.keyCode) else { return }
        model?.sendPhysicalKey(key, down: false)
    }

    private static func isTextKey(_ vk: UInt16?) -> Bool {
        guard let vk else { return true }
        return vk == 0x20 || (0x30...0x5A).contains(vk) || (0x60...0x6F).contains(vk)
            || (0xBA...0xE2).contains(vk)
    }

    /// Key codes name physical positions, independent of the active layout.
    static func virtualKey(_ code: UInt16) -> UInt16? { keyMap[Int(code)] }

    private static let keyMap: [Int: UInt16] = {
        var map: [Int: UInt16] = [
            kVK_Return: 0x0D, kVK_Delete: 0x08, kVK_ForwardDelete: 0x2E, kVK_Tab: 0x09,
            kVK_Escape: 0x1B, kVK_Space: 0x20, kVK_Help: 0x2D, kVK_Home: 0x24,
            kVK_End: 0x23, kVK_PageUp: 0x21, kVK_PageDown: 0x22, kVK_LeftArrow: 0x25,
            kVK_UpArrow: 0x26, kVK_RightArrow: 0x27, kVK_DownArrow: 0x28,
            kVK_ANSI_Semicolon: 0xBA, kVK_ANSI_Equal: 0xBB, kVK_ANSI_Comma: 0xBC,
            kVK_ANSI_Minus: 0xBD, kVK_ANSI_Period: 0xBE, kVK_ANSI_Slash: 0xBF,
            kVK_ANSI_Grave: 0xC0, kVK_ANSI_LeftBracket: 0xDB, kVK_ANSI_Backslash: 0xDC,
            kVK_ANSI_RightBracket: 0xDD, kVK_ANSI_Quote: 0xDE, kVK_ISO_Section: 0xE2,
            kVK_ANSI_KeypadEnter: 0x0D, kVK_ANSI_KeypadClear: 0x90, kVK_ANSI_KeypadMultiply: 0x6A,
            kVK_ANSI_KeypadPlus: 0x6B, kVK_ANSI_KeypadMinus: 0x6D, kVK_ANSI_KeypadDecimal: 0x6E,
            kVK_ANSI_KeypadDivide: 0x6F, kVK_ANSI_KeypadEquals: 0xBB
        ]
        func add(_ keys: [Int], from start: UInt16) {
            for (offset, key) in keys.enumerated() { map[key] = start + UInt16(offset) }
        }
        add([kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
             kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
             kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
             kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
             kVK_ANSI_Y, kVK_ANSI_Z], from: 0x41)
        add([kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
             kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9], from: 0x30)
        add([kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4,
             kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9], from: 0x60)
        add([kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
             kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20],
            from: 0x70)
        return map
    }()

    // MARK: NSTextInputClient

    private func string(_ value: Any) -> String {
        (value as? NSAttributedString)?.string ?? (value as? String ?? "")
    }

    private func discardComposition() {
        guard hasMarkedText() else { return }
        unmarkText()
        inputContext?.discardMarkedText()
    }

    func hasMarkedText() -> Bool { !marked.isEmpty }
    func markedRange() -> NSRange {
        NSRange(location: marked.isEmpty ? NSNotFound : 0, length: marked.utf16.count)
    }
    func selectedRange() -> NSRange { selected }
    func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard localIME, canType else { return }
        marked = string(value)
        selected = selectedRange
    }
    func unmarkText() {
        marked = ""
        selected = NSRange(location: NSNotFound, length: 0)
    }
    func insertText(_ value: Any, replacementRange: NSRange) {
        unmarkText()
        guard localIME, canType else { return }
        model?.type(string(value))
    }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let rangeInText = Range(range, in: marked) else { return nil }
        actualRange?.pointee = range
        return NSAttributedString(string: String(marked[rangeInText]))
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        let frame = model?.displayedImageRect(in: bounds.size) ?? bounds
        let point = model?.remoteCursor ?? CGPoint(x: 0.5, y: 0.5)
        let caret = NSRect(x: frame.minX + frame.width * point.x, y: frame.minY + frame.height * point.y,
                           width: 1, height: 20)
        return window.convertToScreen(convert(caret, to: nil))
    }
}
#endif
