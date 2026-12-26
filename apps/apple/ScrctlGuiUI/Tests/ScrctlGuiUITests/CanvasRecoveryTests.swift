#if os(macOS)
import AppKit
@testable import ScrctlGuiCanvas
import XCTest

final class CanvasRecoveryTests: XCTestCase {
    @MainActor
    func testStaticDesktopPresentation() async throws {
        guard ProcessInfo.processInfo.environment["SCRCTL_TEST_WINDOW"] == "1" else {
            throw XCTSkip("Set SCRCTL_TEST_WINDOW=1 in a macOS GUI session")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        func pump() {
            while let event = app.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
            app.updateWindows()
        }
        let renderer = RemoteCanvasRenderer()
        let view = RemoteCanvasMetalView(renderer: renderer)
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 128, height: 96),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.center()
        window.level = .floating
        window.title = "HP Test"
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        renderer.updateFullFrame(width: 128, height: 96, pixels: Data(repeating: 180, count: 128 * 96 * 4))
        for _ in 0..<15 { pump(); try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(window.occlusionState.contains(.visible))
        // The original damage has already been consumed. No further network frame arrives.
        var count = 0
        renderer.afterNextPresentation { count += 100 }
        renderer.afterNextPresentation { count += 1 }
        for _ in 0..<60 where count == 0 { pump(); try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(count, 1, "visible=\(window.occlusionState.contains(.visible))")
        // Simulate losing the first invalidation. The retry needs no input event.
        renderer.afterNextPresentation { count += 1 }
        view.needsDisplay = false
        for _ in 0..<60 where count == 1 { pump(); try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(count, 2)
        window.orderOut(nil)
        renderer.afterNextPresentation { count += 1 }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(count, 2)
        window.orderFrontRegardless()
        for _ in 0..<60 where count == 2 { pump(); try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(count, 3)
        renderer.afterNextPresentation { count += 100 }
        renderer.reset()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(count, 3)

        // No texture after reset. Only a failure, never a false presentation,
        // can end this wait while the window stays visible.
        var timedOut = false
        renderer.afterNextPresentation({ count += 100 }, onTimeout: { timedOut = true })
        for _ in 0..<350 where !timedOut { pump(); try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(timedOut)
        XCTAssertEqual(count, 3)
    }
}
#endif
