import Foundation

struct SessionRecoveryTiming {
    var enabled: Bool
    var quiet: TimeInterval = 8
    var deadline: TimeInterval = 30
    var now: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var sleep: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    static var platform: Self {
        #if os(iOS)
        Self(enabled: true)
        #else
        Self(enabled: false)
        #endif
    }
}

/// A naturally active stream can go quiet without immediately distinguishing
/// an idle desktop from a dead connection. Probe only once per burst.
struct SessionRecoveryPolicy {
    private var lastSequence: UInt64?
    private var lastFrame: TimeInterval?
    private(set) var naturalStreamArmed = false

    func isNewFrame(sequence: UInt64?) -> Bool {
        sequence == nil || sequence != lastSequence
    }

    mutating func record(sequence: UInt64?, at time: TimeInterval, canArm: Bool) {
        guard isNewFrame(sequence: sequence) else { return }
        if canArm, let lastFrame, time - lastFrame <= 3 { naturalStreamArmed = true }
        if !canArm { naturalStreamArmed = false }
        lastSequence = sequence
        lastFrame = time
    }

    mutating func disarm() {
        naturalStreamArmed = false
    }

    func watchDelay(at time: TimeInterval, quiet: TimeInterval) -> TimeInterval? {
        guard naturalStreamArmed, let lastFrame else { return nil }
        return lastFrame + quiet - time
    }

    func inputNeedsProbe(at time: TimeInterval, quiet: TimeInterval) -> Bool {
        lastFrame.map { time - $0 >= quiet } ?? false
    }
}
