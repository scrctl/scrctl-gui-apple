import Foundation
import struct ScrctlGuiCore.GsGamepad

/// AppKit/UIKit deliver input synchronously. A single consumer preserves that
/// order across async transport calls, including the release before Observe.
struct SessionInputQueue {
    enum Input: Sendable {
        case pointer(PointerEvent)
        case spiceMode(Bool)
        case spiceRelative(UInt8, Int32, Int32, Int32)
        case scroll(CGPoint, Int32, Int32)
        case modifier(RemoteModifiers, Bool)
        case key(RemoteKeyEvent)
        case physicalKey(UInt16, Bool)
        case sideButton(UInt8, Bool)
        case gamepad(GsGamepad, SunshineGamepadLease)
        case releaseDesktopInput
        case typing(RemoteTypingBatch)
        case observe(Bool)
    }

    let events: AsyncStream<Input>.Continuation
    private let closeGate: CloseGate
    /// A foreground replacement must not race teardown of the prior stream.
    let disconnected: AsyncStream<Void>

    init(session: any RemoteSessionProtocol) {
        let (stream, continuation) = AsyncStream.makeStream(of: Input.self)
        events = continuation
        let (disconnected, completion) = AsyncStream.makeStream(of: Void.self)
        self.disconnected = disconnected
        let closeGate = CloseGate(session: session, completion: completion)
        self.closeGate = closeGate
        Task {
            for await event in stream {
                switch event {
                case .spiceMode(let absolute): await session.requestSpiceMouseMode(absolute: absolute)
                case .spiceRelative(let mask, let dx, let dy, let wheel):
                    await session.sendSpiceRelative(mask: mask, dx: dx, dy: dy, wheel: wheel)
                case .pointer(let pointer): await session.sendPointer(pointer)
                case .scroll(let point, let x, let y): await session.sendScroll(at: point, stepsX: x, stepsY: y)
                case .modifier(let modifier, let down): await session.sendModifier(modifier, down: down)
                case .key(let key): await session.sendKey(key)
                case .physicalKey(let vk, let down):
                    await (session as? any SunshineDesktopInput)?.sendPhysicalKey(vk, down: down)
                case .sideButton(let button, let down):
                    await (session as? any SunshineDesktopInput)?.sendSideButton(button, down: down)
                case .gamepad(let state, let lease): await lease.deliver(state, to: session)
                case .releaseDesktopInput:
                    await (session as? any SunshineDesktopInput)?.releaseDesktopInput()
                case .typing(let batch): await session.sendTyping(batch)
                case .observe(let enabled): await session.setObserveMode(enabled)
                }
            }
            await closeGate.disconnect()
        }
    }

    func close() {
        events.finish()
        // A release normally drains before disconnect. A wedged input write
        // must not keep the old native session alive during a retry.
        Task { [closeGate] in
            try? await Task.sleep(for: .seconds(1))
            await closeGate.disconnect()
        }
    }

    private actor CloseGate {
        private var session: (any RemoteSessionProtocol)?

        private let completion: AsyncStream<Void>.Continuation

        init(session: any RemoteSessionProtocol, completion: AsyncStream<Void>.Continuation) {
            self.session = session
            self.completion = completion
        }

        func disconnect() async {
            guard let session else { return }
            self.session = nil
            await session.disconnect()
            completion.finish()
        }
    }
}
