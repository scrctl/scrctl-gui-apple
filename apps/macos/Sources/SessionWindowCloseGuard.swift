import AppKit
import ScrctlGuiUI
import SwiftUI

/// Adds the transfer check to the native close button and Command-W.
struct SessionWindowCloseGuard: NSViewRepresentable {
    let model: SessionViewModel
    let profileID: UUID?

    static func hasActiveTransfers(in window: NSWindow) -> Bool {
        (window.delegate as? CloseDelegate)?.model?.hasActiveTransfers == true
    }

    func makeNSView(context: Context) -> CloseGuardView {
        CloseGuardView(model: model, profileID: profileID)
    }

    func updateNSView(_ view: CloseGuardView, context: Context) {
        view.model = model
        view.installGuard()
    }

    static func dismantleNSView(_ view: CloseGuardView, coordinator: ()) {
        view.restoreDelegate()
    }

    final class CloseGuardView: NSView {
        var model: SessionViewModel
        private let closeDelegate = CloseDelegate()
        private weak var guardedWindow: NSWindow?

        private let memory: SessionWindowMemory

        init(model: SessionViewModel, profileID: UUID?) {
            memory = SessionWindowMemory(profileID: profileID)
            self.model = model
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is unavailable")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            installGuard()
        }

        func installGuard() {
            if guardedWindow !== window { restoreDelegate() }
            guard let window, window.delegate !== closeDelegate else { return }
            if guardedWindow !== window { memory.attach(window) }
            guardedWindow = window
            closeDelegate.original = window.delegate
            closeDelegate.model = model
            window.delegate = closeDelegate
        }

        func restoreDelegate() {
            memory.detach()
            if let guardedWindow, guardedWindow.delegate === closeDelegate {
                guardedWindow.delegate = closeDelegate.original
            }
            guardedWindow = nil
        }
    }

    private final class CloseDelegate: NSObject, NSWindowDelegate {
        weak var original: (any NSWindowDelegate)?
        weak var model: SessionViewModel?

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if model?.requestDisconnectConfirmation() == true {
                return false
            }
            return original?.windowShouldClose?(sender) ?? true
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || original?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            if original?.responds(to: selector) == true { return original }
            return super.forwardingTarget(for: selector)
        }
    }
}

/// AppKit changes the frame during Space transitions. Keep the last windowed
/// frame size separate, so reopening full screen still has a useful exit size.
@MainActor
final class SessionWindowMemory: NSObject {
    private let key: String
    private let defaults: UserDefaults
    private weak var window: NSWindow?
    private var transitioning = false

    init(profileID: UUID?, defaults: UserDefaults = .standard) {
        key = "session.window." + (profileID?.uuidString ?? "temporary")
        self.defaults = defaults
    }

    func attach(_ window: NSWindow) {
        guard self.window !== window else { return }
        detach()
        self.window = window
        let center = NotificationCenter.default
        for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
            center.addObserver(self, selector: #selector(beginTransition), name: name, object: window)
        }
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            center.addObserver(self, selector: #selector(endTransition), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(saveSize), name: NSWindow.didResizeNotification, object: window)
        center.addObserver(self, selector: #selector(detach), name: NSWindow.willCloseNotification, object: window)
        transitioning = true
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window else { return }
            self.restore(window)
        }
    }

    @objc func detach() {
        NotificationCenter.default.removeObserver(self)
        window = nil
    }

    private func restore(_ window: NSWindow) {
        transitioning = false
        guard !window.styleMask.contains(.fullScreen) else { return }
        let width = defaults.double(forKey: key + ".width")
        let height = defaults.double(forKey: key + ".height")
        if width > 0, height > 0, let screen = window.screen ?? NSScreen.main {
            var frame = window.frame
            let top = frame.maxY
            frame.size.width = min(width, screen.visibleFrame.width)
            frame.size.height = min(height, screen.visibleFrame.height)
            frame.origin.y = top - frame.height
            window.setFrame(window.constrainFrameRect(frame, to: screen), display: true)
        }
        saveSize()
        if defaults.bool(forKey: key + ".fullscreen") {
            window.toggleFullScreen(nil)
        }
    }

    @objc private func beginTransition() { transitioning = true }

    @objc private func endTransition() {
        transitioning = false
        guard let window else { return }
        defaults.set(window.styleMask.contains(.fullScreen), forKey: key + ".fullscreen")
        saveSize()
    }

    @objc private func saveSize() {
        guard !transitioning, let window, !window.styleMask.contains(.fullScreen), !window.isMiniaturized else { return }
        defaults.set(window.frame.width, forKey: key + ".width")
        defaults.set(window.frame.height, forKey: key + ".height")
    }
}
