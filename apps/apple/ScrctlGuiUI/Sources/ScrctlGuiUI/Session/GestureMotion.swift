import Foundation

/// The transport already scales wheel ticks for the remote display. Measure velocity in local points.
public struct GestureMotion {
    static let speedKey = "hp.scroll.speed"
    static let accelerationKey = "hp.scroll.accelerate"
    static let pointerSpeedKey = "pointer.speed"
    static let pointerAccelerationKey = "pointer.accelerate"
    private let pointer: Bool
    private var previous: TimeInterval?
    private var base: CGFloat = 1.3
    private var accelerate = true

    public init(pointer: Bool = false) { self.pointer = pointer }

    public mutating func gain(for delta: CGSize, at time: TimeInterval, began: Bool,
                              defaults: UserDefaults = .standard) -> CGFloat {
        let elapsed = time - (previous ?? time)
        if began || previous == nil || elapsed > 0.1 {
            switch defaults.string(forKey: pointer ? Self.pointerSpeedKey : Self.speedKey) {
            case "slow": base = pointer ? 0.65 : 0.75
            case "fast": base = pointer ? 1.6 : 2
            default: base = pointer ? 1 : 1.3
            }
            let key = pointer ? Self.pointerAccelerationKey : Self.accelerationKey
            accelerate = (defaults.object(forKey: key) as? Bool) ?? !pointer
        }
        previous = time
        guard accelerate, !began, elapsed > 0, elapsed <= 0.1 else { return base }
        let velocity = max(abs(delta.width), abs(delta.height)) / CGFloat(elapsed)
        return base * (1 + min(1, max(0, (velocity - 350) / 1250)))
    }
}
