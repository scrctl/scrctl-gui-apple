import Foundation

/// Apple rebases selected displays to (0, 0). Never add the original desktop origin.
enum ViewportSubscription {
    static func region(visible: CGRect, display: CGRect, previous: CGRect) -> CGRect {
        // A layout change can leave one sample in the old coordinate system.
        guard display.contains(visible), visible != display else { return display }
        func padded(_ divisor: CGFloat) -> CGRect {
            let expanded = visible.insetBy(
                dx: -ceil(visible.width / divisor),
                dy: -ceil(visible.height / divisor)
            )
            let left = floor(expanded.minX / 16) * 16
            let top = floor(expanded.minY / 16) * 16
            return CGRect(
                x: left, y: top,
                width: ceil(expanded.maxX / 16) * 16 - left,
                height: ceil(expanded.maxY / 16) * 16 - top
            ).intersection(display)
        }
        let next = padded(4)
        // Do not invalidate the entire subscription for each small pan.
        if display.contains(previous), previous.contains(padded(12)),
           previous.width * 4 <= next.width * 5, previous.height * 4 <= next.height * 5 {
            return previous
        }
        return next
    }
}
