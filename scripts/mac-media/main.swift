// Reads only the probe's authenticated RTP pipe. Never save pixels.
import CoreVideo
import Darwin
import Foundation
import Metal

func readBytes(_ count: Int) -> Data? {
    var data = Data(count: count)
    let actual = data.withUnsafeMutableBytes { fread($0.baseAddress, 1, count, stdin) }
    return actual == count ? data : nil
}
func report(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

let playback = CommandLine.arguments.contains("--playback")
alarm(playback ? 50 : 25)
guard let metadata = readBytes(5) else { exit(2) }
let source = metadata.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
// The single-tile and tiled modes may differ. Keep independent state and
// accept only a complete decoded random access picture, never a partial tile.
let formats: [HEVCRTPDecoder.Packetization] = metadata[4] & 128 != 0 ? [.fourStrips4K] : [.rfc7798, .appleScreenSharing]
let decoders = formats.map { HEVCRTPDecoder(payloadType: metadata[4] & 127, ssrc: source, packetization: $0) }
let size = CommandLine.arguments.dropFirst(2).first
let (width,height) = PlaybackMarker.dimensions(size)
var stats = PlaybackStats()
stats.activeHeight = height
stats.sameClock = size == nil || size == "local"
var selected: Int?
var renderer: RemoteCanvasRenderer?
var packets = 0
var unmatched = Set<String>()
while let length = readBytes(2) {
    let size = (Int(length[0]) << 8) | Int(length[1])
    guard size >= 12, let packet = readBytes(size) else { exit(2) }
    packets += 1
    if playback { stats.receive(packet) }
    for (i, decoder) in decoders.enumerated() where selected == nil || selected == i {
        defer {
            if playback, selected == i, let request = decoder.pictureLossRequest() {
                FileHandle.standardOutput.write(request)
            }
        }
        do {
            let start = DispatchTime.now().uptimeNanoseconds
            guard let pixel = try decoder.decode(authenticatedRTP: packet) else { continue }
            let ready = DispatchTime.now().uptimeNanoseconds
            let w = CVPixelBufferGetWidth(pixel)
            let coded = CVPixelBufferGetHeight(pixel)
            let h = (coded == 1088 && height == 1080 && w == 1920) ? 1080 : coded
            guard (w == width && h == height) || (CommandLine.arguments.contains("--fixture") && w == 128 && h == 72) else {
                let info = "decoded \(w)x\(h) expected \(width)x\(height)"
                if unmatched.insert(info).inserted { report(info) }
                if selected != nil || unmatched.count > 4 || packets > 600 { exit(4) }
                continue
            }
            let first = selected == nil
            if first {
                let hw = decoder.hardwareAccelerated.map { String($0) } ?? "unknown"
                report("first pixel buffer \(w)x\(h) hardware=\(hw) format=\(formats[i]) packets=\(packets)")
                guard MTLCreateSystemDefaultDevice() != nil else { exit(5) }
                renderer = RemoteCanvasRenderer()
                selected = i
            }
            let uploadStart = DispatchTime.now().uptimeNanoseconds
            guard let renderer, renderer.updateFullFrame(pixelBuffer: pixel, visibleHeight: h) else { exit(6) }
            if playback {
                stats.decoded(pixel, started: start, ready: ready, uploadStart: uploadStart,
                              uploaded: DispatchTime.now().uptimeNanoseconds)
            }
            if first {
                guard let image = renderer.snapshot(), image.width == w, image.height == h else { exit(6) }
                report("Metal texture readback \(w)x\(h)")
                if !playback { exit(0) }
            }
            break
        } catch {
            if stats.errors == 0 { report("decode failed for \(formats[i])") }
            stats.errors += 1
        }
    }
}
guard playback, stats.finish(), let image = renderer?.snapshot(), image.width == width,
      image.height == height else { exit(1) }
report("playback final Metal readback \(width)x\(height)")
