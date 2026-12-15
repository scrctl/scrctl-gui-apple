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
let formats: [HEVCRTPDecoder.Packetization] = [.rfc7798, .appleScreenSharing]
let decoders = formats.map { HEVCRTPDecoder(payloadType: metadata[4], ssrc: source, packetization: $0) }
var stats = PlaybackStats()
var selected: Int?
var renderer: RemoteCanvasRenderer?
var packets = 0
while let length = readBytes(2) {
    let size = (Int(length[0]) << 8) | Int(length[1])
    guard size >= 12, let packet = readBytes(size) else { exit(2) }
    packets += 1
    if playback { stats.receive(packet) }
    for (i, decoder) in decoders.enumerated() where selected == nil || selected == i {
        do {
            let start = DispatchTime.now().uptimeNanoseconds
            guard let pixel = try decoder.decode(authenticatedRTP: packet) else { continue }
            let ready = DispatchTime.now().uptimeNanoseconds
            let w = CVPixelBufferGetWidth(pixel)
            let h = CVPixelBufferGetHeight(pixel)
            guard (w == 1280 && h == 720) || (CommandLine.arguments.contains("--fixture") && w == 128 && h == 72) else { exit(4) }
            let first = selected == nil
            if first {
                let hw = decoder.hardwareAccelerated.map { String($0) } ?? "unknown"
                report("first pixel buffer \(w)x\(h) hardware=\(hw) format=\(formats[i]) packets=\(packets)")
                guard MTLCreateSystemDefaultDevice() != nil else { exit(5) }
                renderer = RemoteCanvasRenderer()
                selected = i
            }
            let uploadStart = DispatchTime.now().uptimeNanoseconds
            guard let renderer, renderer.updateFullFrame(pixelBuffer: pixel) else { exit(6) }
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
guard playback, stats.finish(), let image = renderer?.snapshot(), image.width == 1280,
      image.height == 720 else { exit(1) }
report("playback final Metal readback 1280x720")
