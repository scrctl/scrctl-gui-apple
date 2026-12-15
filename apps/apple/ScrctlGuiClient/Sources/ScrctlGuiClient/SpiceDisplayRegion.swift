import CoreGraphics
import ScrctlGuiCore
import ScrctlGuiCanvas

/// SPICE sends a single primary surface. Keep all wire coordinates absolute,
/// but give the UI a zero-origin framebuffer for the selected monitor.
struct SpiceDisplayRegion {
    let bounds: ScrctlGuiCore.Rect

    init?(_ screen: DisplayScreen, surfaceWidth: UInt16, surfaceHeight: UInt16) {
        guard screen.width > 0, screen.height > 0,
              Int(screen.x) + Int(screen.width) <= Int(surfaceWidth),
              Int(screen.y) + Int(screen.height) <= Int(surfaceHeight) else { return nil }
        bounds = ScrctlGuiCore.Rect(x: screen.x, y: screen.y, width: screen.width, height: screen.height)
    }

    func point(_ normalized: CGPoint) -> (UInt16, UInt16) {
        let x = min(max(0, normalized.x), 1)
        let y = min(max(0, normalized.y), 1)
        return (bounds.x + min(UInt16(x * CGFloat(bounds.width)), bounds.width - 1),
                bounds.y + min(UInt16(y * CGFloat(bounds.height)), bounds.height - 1))
    }

    func cursor(x: UInt16, y: UInt16) -> CGPoint? {
        guard x >= bounds.x, y >= bounds.y, x - bounds.x < bounds.width, y - bounds.y < bounds.height else { return nil }
        return CGPoint(x: CGFloat(x - bounds.x) / CGFloat(bounds.width),
                       y: CGFloat(y - bounds.y) / CGFloat(bounds.height))
    }

    func clip(_ damage: ScrctlGuiCore.Rect) -> (source: ScrctlGuiCore.Rect, target: RemoteRegion)? {
        let left = max(damage.x, bounds.x), top = max(damage.y, bounds.y)
        let right = min(Int(damage.x) + Int(damage.width), Int(bounds.x) + Int(bounds.width))
        let bottom = min(Int(damage.y) + Int(damage.height), Int(bounds.y) + Int(bounds.height))
        let w = right - Int(left), h = bottom - Int(top)
        guard w > 0, h > 0 else { return nil }
        return (ScrctlGuiCore.Rect(x: left, y: top, width: UInt16(w), height: UInt16(h)),
                RemoteRegion(x: Int(left - bounds.x), y: Int(top - bounds.y), width: w, height: h))
    }
}
