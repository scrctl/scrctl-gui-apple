import Foundation

/// The transport already scales wheel ticks for the remote display. Measure velocity in local points.
public struct HPScroll {
    static let speedKey = "hp.scroll.speed"
    static let accelerationKey = "hp.scroll.accelerate"
    private var previous: TimeInterval?
    private var base: CGFloat = 1.3
    private var accelerate = true

    public init() {}

    public mutating func gain(for delta: CGSize, at time: TimeInterval, began: Bool,
                              defaults: UserDefaults = .standard) -> CGFloat {
        let elapsed = time - (previous ?? time)
        if began || previous == nil || elapsed > 0.1 {
            switch defaults.string(forKey: Self.speedKey) {
            case "slow": base = 0.75
            case "fast": base = 2
            default: base = 1.3
            }
            accelerate = defaults.object(forKey: Self.accelerationKey) as? Bool ?? true
        }
        previous = time
        guard accelerate, !began, elapsed > 0, elapsed <= 0.1 else { return base }
        let velocity = max(abs(delta.width), abs(delta.height)) / CGFloat(elapsed)
        return base * (1 + min(1, max(0, (velocity - 350) / 1250)))
    }
}
