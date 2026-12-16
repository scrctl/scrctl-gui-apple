import Foundation

/// Validate the complete draft before any key goes onto the connection.
struct KeyboardTypingPlan {
    enum Issue: Error { case empty, tooLong, controlCharacter }
    static let maximumScalars = 4096
    private static let shiftedSymbols = Set("~!@#$%^&*()_+{}|:\"<>?".unicodeScalars)

    let keys: [RemoteKeyEvent]
    let hasReturn: Bool
    let hasTab: Bool

    init(_ text: String) throws(Issue) {
        guard !text.isEmpty else { throw .empty }
        var result: [RemoteKeyEvent] = []
        var previousCR = false
        var hasReturn = false
        var hasTab = false
        for (index, scalar) in text.unicodeScalars.enumerated() {
            guard index < Self.maximumScalars else { throw .tooLong }
            switch scalar.value {
            case 9:
                hasTab = true
                result.append(RemoteKeyEvent(key: .tab))
            case 10, 13:
                hasReturn = true
                if scalar.value != 10 || !previousCR {
                    result.append(RemoteKeyEvent(key: .returnKey))
                }
            default:
                // Keep the preview in logical order. Reject invisible bidi
                // controls and separators, as on Android.
                guard scalar.properties.generalCategory != .control,
                      !(0x2028...0x202e).contains(scalar.value),
                      !(0x2066...0x2069).contains(scalar.value) else { throw .controlCharacter }
                // Retain the intended RFB keysym for text-aware servers. Also
                // drive the physical Shift key for US-layout console guests.
                let shifted = (65...90).contains(scalar.value) || Self.shiftedSymbols.contains(scalar)
                result.append(RemoteKeyEvent(key: .text(String(scalar)), modifiers: shifted ? .shift : []))
            }
            previousCR = scalar.value == 13
        }
        self.keys = result
        self.hasReturn = hasReturn
        self.hasTab = hasTab
    }
}

/// A single queue item. Only the final transport consumer expands the text,
/// so cancellation never leaves thousands of already queued key events.
public struct RemoteTypingBatch: Sendable {
    let plan: KeyboardTypingPlan
    let isCurrent: @MainActor @Sendable () -> Bool
    public let finish: @MainActor @Sendable (Bool) -> Void

    public func perform(send: @Sendable (RemoteKeyEvent) async throws -> Void) async {
        do {
            for (index, key) in plan.keys.enumerated() {
                // Pace console input and check cancellation between complete
                // strokes, never between a key press and its release.
                if index > 0 { try await Task.sleep(for: .milliseconds(8)) }
                guard !Task.isCancelled, await isCurrent() else {
                    await finish(false)
                    return
                }
                try await send(key)
            }
            await finish(true)
        } catch {
            await finish(false)
        }
    }
}
