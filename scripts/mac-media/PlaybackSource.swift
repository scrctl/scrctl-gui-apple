import AppKit

@MainActor
private final class Pattern: NSView {
    private let sparse = CommandLine.arguments.contains("--sparse")
    private(set) var serial: UInt16 = 0
    override func draw(_ dirtyRect: NSRect) {
        serial &+= 1
        let bits = PlaybackMarker.code(serial: serial, time: PlaybackMarker.milliseconds)
        NSColor(calibratedWhite: 0.15, alpha: 1).setFill()
        bounds.fill()
        NSColor.systemTeal.setFill()
        let offset = Int(serial) * 9 % Int(bounds.width)
        NSRect(x: offset, y: sparse ? Int(bounds.midY) - 75 : 0, width: 150,
               height: sparse ? 150 : Int(bounds.height)).fill()
        NSColor.white.setFill()
        for i in 0..<4 {
            NSRect(x: 10, y: Int(bounds.height) - 104 - i * Int(bounds.height) / 4, width: 32, height: 8).fill()
        }
        for i in 0..<PlaybackMarker.cells {
            (bits & (1 << i) == 0 ? NSColor.black : .white).setFill()
            let x = PlaybackMarker.left(Int(bounds.width)) + i * PlaybackMarker.size
            NSRect(x: x, y: Int(bounds.midY) - 32, width: PlaybackMarker.size, height: 64).fill()
        }
    }
}

@main
private struct Source {
    @MainActor static func main() {
        let (width,height) = PlaybackMarker.dimensions(CommandLine.arguments.dropFirst().first)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let start = PlaybackMarker.milliseconds
        var panel: NSPanel?
        var view: Pattern?
        var first: UInt64?
        _ = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = PlaybackMarker.milliseconds
                let screen = NSScreen.screens.first {
                    $0.frame.size == CGSize(width: width, height: height) && $0.backingScaleFactor == 1
                }
                if panel == nil, let screen {
                    let win = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: false)
                    win.hidesOnDeactivate = false
                    win.ignoresMouseEvents = true
                    win.level = .floating
                    win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                    let pattern = Pattern(frame: NSRect(origin: .zero, size: screen.frame.size))
                    win.contentView = pattern
                    win.setFrame(screen.frame, display: true)
                    win.orderFrontRegardless()
                    panel = win
                    view = pattern
                    first = now
                }
                if now - start >= 42_000 || first.map({ screen == nil || now - $0 >= 30_000 }) == true {
                    panel?.orderOut(nil)
                    print("source draws=\(view?.serial ?? 0) elapsed_ms=\(now - (first ?? start))")
                    exit((view?.serial ?? 0) > 0 ? 0 : 1)
                }
                view?.needsDisplay = true
            }
        }
        app.run()
    }
}
