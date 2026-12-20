// Compile alongside MacHighPerformanceInput.swift. Only dispatch synthetic
// events directly to an offscreen view. No event posts or remote sessions.
import AppKit

@main
private enum InputCheck {
    @MainActor
    private final class TestWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    @MainActor
    static func main() async {
        // Simulate a blocked MainActor. Recovery and another frame both
        // overtake the interruption before the consumer runs.
        var sequence = HPVideoSequence<Int>()
        precondition(sequence.interrupt() == nil)
        let first = sequence.publish(1)
        let (frames, sink) = AsyncStream<HPVideoSequence<Int>.Update>.makeStream(bufferingPolicy: .bufferingNewest(1))
        sink.yield(sequence.interrupt(now: 123)!)
        precondition(sequence.interrupt() == nil)
        sink.yield(sequence.publish(2))
        sink.yield(sequence.publish(3))
        sink.finish()
        var consumer = frames.makeAsyncIterator()
        let latest = await consumer.next()
        precondition(latest?.frame == 3 && latest?.epoch == first.epoch + 1)
        precondition(sequence.publish(4).epoch == latest?.epoch)
        let nextLoss = sequence.interrupt()!
        precondition(nextLoss.frame == nil && nextLoss.epoch == first.epoch + 2)
        precondition(latest?.interruptedAt == 123)
        print("PASS: interruption survives newest-frame coalescing")

        let start: UInt64 = 1_000_000_000
        func attempt(_ elapsed: UInt64, idle: Bool = true, focused: Bool = true,
                     consecutive: Bool = true) -> HPControlPause? {
            HPControlPause(start: start, consecutive: consecutive, idle: idle,
                           focused: focused, now: start + elapsed)
        }
        let pause = attempt(60_000_000)!
        precondition(pause.remaining(at: start + HPControlPause.limit - 1) == 1)
        precondition(pause.remaining(at: start + HPControlPause.limit) == 0)
        precondition(attempt(HPControlPause.limit) == nil)
        precondition(attempt(1, idle: false) == nil)
        precondition(attempt(1, focused: false) == nil)
        precondition(attempt(1, consecutive: false) == nil)
        print("PASS: pause expires from first loss and excludes held input, blur and skipped outages")

        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 960, height: 600)
        for preset in ["720p", "1080p", "4k"] {
            let geometry = HPInputGeometry(preset)
            precondition(geometry.position(CGPoint(x: 500, y: 29), in: bounds, clamp: false) == nil)
            precondition(geometry.position(CGPoint(x: 0, y: 30), in: bounds, clamp: false)! == (0, 0))
            let end = geometry.position(CGPoint(x: 959.99, y: 569.99), in: bounds, clamp: false)!
            precondition(end == (UInt16(geometry.width - 1), UInt16(geometry.height - 1)))
            let wide = CGRect(x: 0, y: 0, width: 1200, height: 540)
            precondition(geometry.position(CGPoint(x: 119, y: 300), in: wide, clamp: false) == nil)
            precondition(geometry.position(CGPoint(x: 120, y: 0), in: wide, clamp: false)! == (0,0))
        }
        let window = TestWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let surface = HPInputSurface.Surface(frame: bounds)
        window.contentView = surface
        surface.geometry = HPInputGeometry("4k")
        var records: [Data] = []
        surface.send = { records.append($0) }
        var commits: [String] = []
        surface.commit = { commits.append($0) }
        let none = NSRange(location: NSNotFound, length: 0)
        surface.insertText("remote", replacementRange: none)
        surface.localIME = true
        surface.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: none)
        precondition(surface.hasMarkedText() && commits.isEmpty && records.isEmpty)
        surface.insertText(NSAttributedString(string: "你好🍎"), replacementRange: none)
        precondition(!surface.hasMarkedText() && commits == ["你好🍎"] && records.isEmpty)
        surface.setMarkedText("pending", selectedRange: none, replacementRange: none)
        surface.localIME = false
        precondition(!surface.hasMarkedText() && commits.count == 1 && records.isEmpty)
        func mouse(_ type: NSEvent.EventType, _ x: Int, _ y: Int) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                               timestamp: 0, windowNumber: window.windowNumber, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        surface.mouseDown(with: mouse(.leftMouseDown, 100, 5))
        precondition(records.isEmpty)
        surface.mouseDown(with: mouse(.leftMouseDown, 480, 300))
        precondition(!surface.idle)
        surface.mouseDragged(with: mouse(.leftMouseDragged, 1000, 0))
        surface.mouseUp(with: mouse(.leftMouseUp, 1000, 0))
        precondition(surface.idle)
        precondition(records == [Data([1,1,7,128,4,56,0,0]), Data([1,1,14,255,8,111,0,0]), Data([1,0,14,255,8,111,0,0])])
        surface.rightMouseDown(with: mouse(.rightMouseDown, 480, 300))
        precondition(records.last == Data([1,4,7,128,4,56,0,0]))
        surface.rightMouseUp(with: mouse(.rightMouseUp, 480, 300))
        precondition(records.last == Data([1,0,7,128,4,56,0,0]))
        precondition(HPInputRecord.buttonMask(2) == 2)
        precondition(HPInputRecord.buttonMask(3) == nil)
        func flags(_ flags: NSEvent.ModifierFlags, _ code: UInt16) {
            surface.flagsChanged(with: NSEvent.keyEvent(with: .flagsChanged, location: .zero,
                modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
            precondition(records.last == HPInputRecord.key(code, down: !flags.isEmpty))
        }
        surface.localIME = true
        flags(.shift, 56)
        flags([], 56)
        flags(.option, 58)
        flags([], 58)
        surface.localIME = false
        flags(.control, 59)
        surface.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 480, y: 300),
            modifierFlags: [.control], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)!)
        precondition(records.last == Data([1,1,7,128,4,56,0,0]))
        let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                   windowNumber: window.windowNumber, context: nil, characters: "a",
                                   charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!
        surface.keyDown(with: down)
        precondition(records.last == Data([2,1,0,0,0,0,0,0]))
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        precondition(records.last == HPInputRecord.release)
        let count = records.count
        surface.keyUp(with: down)
        surface.mouseUp(with: mouse(.leftMouseUp, 480, 300))
        surface.releaseAll()
        precondition(records.count == count)
        surface.acceptsEvent = { $0.timestamp >= 1 }
        surface.mouseDown(with: mouse(.leftMouseDown, 480, 300))
        surface.keyDown(with: down)
        precondition(surface.idle && records.count == count)
        let repeated = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 2,
                                       windowNumber: window.windowNumber, context: nil, characters: "a",
                                       charactersIgnoringModifiers: "a", isARepeat: true, keyCode: 0)!
        surface.keyDown(with: repeated)
        precondition(surface.idle && records.count == count)
        let fresh = NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 480, y: 300),
            modifierFlags: [], timestamp: 2, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)!
        surface.mouseDown(with: fresh)
        surface.mouseUp(with: mouse(.leftMouseUp, 480, 300))
        precondition(!surface.idle && records.count == count + 1)
        surface.releaseAll()
        precondition(surface.idle && records.last == HPInputRecord.release)
        print("PASS: stale down/up and orphan repeat cannot mutate input after recovery")
        precondition(HPInputRecord.pointer((100, 200), mask: 2, dx: -50, dy: 1) == Data([1,2,0,100,0,200,224,1]))
        print("PASS: 3 sizes, letterbox, drag, right click, middle mask, key, focus loss, scroll bounds")
    }
}
