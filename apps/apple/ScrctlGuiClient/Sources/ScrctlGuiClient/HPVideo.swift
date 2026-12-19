import CoreVideo
import Foundation
import ScrctlGuiCanvas
import ScrctlGuiCore

/// Runs on the caller's serial decode queue. A nil picture invalidates input
/// until a complete desktop returns. Return false to stop consuming packets.
public func consumeHPVideo(_ session: HpSession, size mode: String, feedback: @escaping @Sendable (Data) -> Void,
                          onReady: @escaping @Sendable () -> Void,
                          clipboard: @escaping @Sendable (UInt32, String?) -> Void,
                          deliver: (CVPixelBuffer?) -> Bool) {
    guard case let .ready(ssrc, payload, tiled)? = session.nextEvent(waitMs: 0) else { return }
    onReady()
    guard tiled == (mode == "4k") else { return }
    let decoder = HEVCRTPDecoder(payloadType: payload, ssrc: ssrc,
                                 packetization: tiled ? .fourStrips4K : .rfc7798)
    let (width, height) = mode == "4k" ? (3840, 2160) : mode == "1080p" ? (1920, 1080) : (1280, 720)
    var incomplete = 0
    func publish(_ pixel: CVPixelBuffer) -> Bool {
        incomplete = 0
        return deliver(pixel)
    }
    // Only compressed RTP crosses UniFFI. A dedicated decode queue may
    // block indefinitely while the desktop is static. Disconnect wakes it.
    while true {
        let flush = decoder.hasPendingDesktop
        let wait: UInt32 = flush ? 24 : (decoder.awaitingDesktop || decoder.waitingForMarker ? 250 : 0)
        guard let event = session.nextEvent(waitMs: wait) else { return }
        let bytes: Data
        switch event {
        case .ready:
            return
        case .idle:
            if decoder.waitingForMarker {
                decoder.expireIncompletePicture()
                if !deliver(nil) { return }
            }
            if flush, let pixel = decoder.flushDesktop(), !decoder.awaitingDesktop {
                guard publish(pixel) else { return }
            }
            if let request = decoder.pictureLossRequest() { feedback(request) }
            continue
        case let .clipboard(generation, text):
            clipboard(generation, text)
            continue
        case let .video(packet):
            guard packet.count >= 12 else { return }
            bytes = packet
        }
        let decoded = try? decoder.decode(authenticatedRTP: bytes)
        if let order = decoder.decodedAnchorOrder {
            // Best effort: do not disconnect a busy session for a missed ACK.
            _ = session.submit(record: Data([7, 0, 0, 0, 0, 0, UInt8(order >> 8), UInt8(truncatingIfNeeded: order)]))
        }
        if let request = decoder.pictureLossRequest() { feedback(request) }
        // The decoder may also return the previous desktop on a strip
        // boundary. Never treat that stale image as a recovery.
        if decoder.awaitingDesktop && !deliver(nil) { return }
        guard let pixel = decoded, !decoder.awaitingDesktop else {
            // A static screen may send nothing indefinitely. Only start
            // counting when complete picture boundaries keep arriving.
            if bytes[1] & 128 != 0 {
                incomplete += 1
                if incomplete >= (tiled ? 1200 : 300) { return }
            }
            continue
        }
        let coded = CVPixelBufferGetHeight(pixel)
        guard CVPixelBufferGetWidth(pixel) == width,
              coded == height || (height == 1080 && coded == 1088) else { return }
        guard publish(pixel) else { return }
    }
}
