import CoreVideo
import Foundation

/// Test-only aggregate counters. No pixels, marker values or packets are logged.
struct PlaybackStats {
    var sameClock = true
    var activeHeight = 720
    private var markers = 0
    private var gaps = 0
    private var expected = [UInt32: UInt16]()
    private var checkedRows = false
    private var frames = 0
    private var changes = 0
    private var previous: UInt16?
    private var firstTime: UInt64?
    private var lastTime: UInt64?
    private var previousChange: UInt64?
    private var ages = [Int]()
    private var intervals = [Int]()
    private var uploads = [Int]()
    private var decoderTimes = [Int]()
    private var changedIntervals = [Int]()
    var errors = 0

    mutating func receive(_ packet: Data) {
        let seq = UInt16(packet[2]) << 8 | UInt16(packet[3])
        let lane = packet[8..<12].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        if let next = expected[lane], next != seq { gaps += 1 }
        expected[lane] = seq &+ 1
        if packet[1] & 0x80 != 0 { markers += 1 }
    }

    mutating func decoded(_ pixel: CVPixelBuffer, started: UInt64, ready: UInt64, uploadStart: UInt64,
                          uploaded: UInt64) {
        frames += 1
        if let lastTime { intervals.append(Int((uploaded - lastTime) / 1000)) }
        firstTime = firstTime ?? uploaded
        lastTime = uploaded
        decoderTimes.append(Int((ready - started) / 1000))
        uploads.append(Int((uploaded - uploadStart) / 1000))
        guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(pixel) >= 1280, CVPixelBufferGetHeight(pixel) >= 720,
              CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixel) else { return }
        let row = base.advanced(by: (CVPixelBufferGetHeight(pixel) / 2) * CVPixelBufferGetBytesPerRow(pixel))
        var bits: UInt64 = 0
        for i in 0..<PlaybackMarker.cells {
            let x = PlaybackMarker.left(CVPixelBufferGetWidth(pixel)) + i * PlaybackMarker.size + PlaybackMarker.size / 2
            let green = row.load(fromByteOffset: x * 4 + 1, as: UInt8.self)
            if green > 180 { bits |= 1 << i } else if green > 75 { return }
        }
        guard let sample = PlaybackMarker.read(bits, now: uploaded / 1_000_000),
              sample.serial != previous else { return }
        if !checkedRows {
            let stride = CVPixelBufferGetBytesPerRow(pixel)
            let top = (CVPixelBufferGetHeight(pixel) - activeHeight) / 2
            let rows = (0..<activeHeight).filter {
                base.load(fromByteOffset: ($0 + top) * stride + 81, as: UInt8.self) > 220
            }
            if rows.count == 32 && rows == (0..<4).flatMap({ i in (96..<104).map { $0 + i * activeHeight / 4 } }) {
                report("playback fiducials=\([0,8,16,24].map { rows[$0] })")
                checkedRows = true
            }
        }
        previous = sample.serial
        if let previousChange { changedIntervals.append(Int((uploaded - previousChange) / 1000)) }
        previousChange = uploaded
        changes += 1
        if sameClock { ages.append(sample.age) }
    }

    func finish() -> Bool {
        let span = ((lastTime ?? 0) - (firstTime ?? 0)) / 1_000_000
        report("playback markers=\(markers) gaps=\(gaps) frames=\(frames) errors=\(errors) span_ms=\(span) changes=\(changes)")
        for (name, values) in [("interval_us", intervals), ("decode_us", decoderTimes), ("upload_us", uploads),
                               ("change_us", changedIntervals), ("draw_to_upload_ms", ages)] where !values.isEmpty {
            let sorted = values.sorted()
            let p50 = sorted[(sorted.count - 1) / 2]
            let p95 = sorted[(sorted.count * 95 - 1) / 100]
            report("playback \(name) p50=\(p50) p95=\(p95) max=\(sorted.last!)")
        }
        let long = changedIntervals.filter { $0 >= 50_000 }.count
        let stalls = changedIntervals.filter { $0 >= 100_000 }.count
        report("playback changed_intervals_ge50ms=\(long) ge100ms=\(stalls)")
        return frames >= 2 && span >= 28_000 && (sameClock || (checkedRows && changes > 1))
    }
}
