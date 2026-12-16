import Foundation

struct XdbGeometry: Equatable {
    let width: Int
    let height: Int
    let angle: Int
    let canTouch: Bool
    var swapped: Bool { angle == 90 || angle == 270 }

    init(width: Int, height: Int, panelWidth: Int?, panelHeight: Int?, orientation: String?) {
        let w = panelWidth ?? 0, h = panelHeight ?? 0
        let valid = w > 0 && h > 0 && w <= width && h <= height
        self.width = valid ? w : width
        self.height = valid ? h : height
        let rotation = orientation.flatMap { ["rot0": 0, "rot90": 90, "rot180": 180, "rot270": 270][$0] }
        angle = rotation ?? 0
        canTouch = valid && rotation != nil
    }

    func panel(_ point: CGPoint, in size: CGSize) -> CGPoint? {
        guard canTouch, size.width > 0, size.height > 0 else { return nil }
        let u = min(max(point.x / size.width, 0), 1)
        let v = min(max(point.y / size.height, 0), 1)
        switch angle {
        case 90: return CGPoint(x: v, y: 1-u)
        case 180: return CGPoint(x: 1-u, y: 1-v)
        case 270: return CGPoint(x: 1-v, y: u)
        default: return CGPoint(x: u, y: v)
        }
    }
}
