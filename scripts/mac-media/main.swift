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

alarm(25)
guard let metadata = readBytes(5) else { exit(2) }
let source = metadata.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
// The single-tile and tiled modes may differ. Keep independent state and
// accept only a complete decoded random access picture, never a partial tile.
let formats: [HEVCRTPDecoder.Packetization] = [.rfc7798, .appleScreenSharing]
let decoders = formats.map { HEVCRTPDecoder(payloadType: metadata[4], ssrc: source, packetization: $0) }
var packets = 0
while let length = readBytes(2) {
    let size = (Int(length[0]) << 8) | Int(length[1])
    guard size >= 12, let packet = readBytes(size) else { exit(2) }
    packets += 1
    for (i, decoder) in decoders.enumerated() {
        do {
            guard let pixel = try decoder.decode(authenticatedRTP: packet) else { continue }
            let w = CVPixelBufferGetWidth(pixel)
            let h = CVPixelBufferGetHeight(pixel)
            let hw = decoder.hardwareAccelerated.map { String($0) } ?? "unknown"
            report("first pixel buffer \(w)x\(h) hardware=\(hw) format=\(formats[i]) packets=\(packets)")
            guard (w == 1280 && h == 720) || (CommandLine.arguments.contains("--fixture") && w == 128 && h == 72) else { exit(4) }
            guard MTLCreateSystemDefaultDevice() != nil else { exit(5) }
            let renderer = RemoteCanvasRenderer()
            renderer.updateFullFrame(pixelBuffer: pixel)
            guard let image = renderer.snapshot(), image.width == w, image.height == h else { exit(6) }
            report("Metal texture readback \(w)x\(h)")
            exit(0)
        } catch {
            report("decode failed for \(formats[i])")
        }
    }
}
exit(1)
