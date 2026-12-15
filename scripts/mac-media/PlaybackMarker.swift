import Foundation

/// 48 high-contrast cells across the centre of the synthetic test source.
/// The 16-bit millisecond clock wraps after 65 s, longer than the trial.
enum PlaybackMarker {
    static let cells = 48
    static let size = 16
    static func left(_ width: Int) -> Int { (width - cells * size) / 2 }
    static func dimensions(_ mode: String?) -> (Int,Int) {
        switch mode {
        case "4k": (3840,2160)
        case "1080p": (1920,1080)
        default: (1280,720)
        }
    }
    static var milliseconds: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    static func code(serial: UInt16, time: UInt64) -> UInt64 {
        let body = (0xB5 << 32) | (UInt64(serial) << 16) | (time & 0xffff)
        let check = body ^ (body >> 8) ^ (body >> 16) ^ (body >> 24) ^ (body >> 32)
        return (body << 8) | (check & 255)
    }

    static func read(_ bits: UInt64, now: UInt64) -> (serial: UInt16, age: Int)? {
        let serial = UInt16(truncatingIfNeeded: bits >> 24)
        let stamp = (bits >> 8) & 0xffff
        guard bits == code(serial: serial, time: stamp) else { return nil }
        return (serial, Int((now &- stamp) & 0xffff))
    }
}
