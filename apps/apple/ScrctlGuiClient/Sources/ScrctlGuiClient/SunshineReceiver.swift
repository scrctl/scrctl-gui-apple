import CoreVideo
import Foundation
import ScrctlGuiCore

/// The decoder relinquishes the immutable surface when it delivers a picture.
struct SunshinePicture: @unchecked Sendable {
    let pixel: CVPixelBuffer
    // Ready reports the requested mode. The encoded stream decides the
    // actual image geometry and therefore the absolute input coordinate space.
    var width: Int { CVPixelBufferGetWidth(pixel) }
    var height: Int { CVPixelBufferGetHeight(pixel) }
    let generation: UInt64
}

/// InputPaused(false) means Core queued a recovery IDR, not that the user
/// can see it yet. The decoder and receiver can complete in either order.
struct SunshinePictureGate {
    private var generation: UInt64 = 0
    private var displayed: UInt64?
    private var paused = true

    var canControl: Bool { !paused && displayed == generation }

    // A decoded frame can be waiting for an occluded Mac window. It satisfies
    // the stream deadline, but only a real presentation can enable input.
    func hasCurrentPicture(awaitingPresentation pending: UInt64?) -> Bool {
        canControl || (!paused && pending == generation)
    }

    func needsPresentation(_ generation: UInt64) -> Bool { displayed != generation }

    mutating func pause(_ value: Bool, generation: UInt64) {
        guard generation >= self.generation else { return }
        self.generation = generation
        paused = value
    }

    func accepts(generation: UInt64) -> Bool {
        generation >= self.generation && generation >= (displayed ?? 0)
    }

    mutating func present(generation: UInt64) {
        if accepts(generation: generation) { displayed = generation }
    }
}

/// Only this queue calls nextEvent. Input, cancellation and VideoToolbox
/// callbacks never wait for the event poll to finish.
struct SunshineReceiver: Sendable {
    enum Update: Sendable {
        case paused(Bool, UInt64)
        case closed(String)
    }

    let session: GsSession
    let frames: AsyncStream<SunshinePicture>.Continuation
    let audio: Bool

    func start(_ update: @escaping @MainActor @Sendable (Update) -> Void) {
        DispatchQueue(label: "org.scrctl.sunshine.receive", qos: .userInitiated).async {
            var decoder: SunshineMedia?
            var generation: UInt64 = 0
            defer {
                decoder?.stop()
                frames.finish()
            }
            while true {
                switch session.nextEvent(waitMs: 250) {
                case .ready(_, _, let hevc):
                    decoder?.stop()
                    decoder = SunshineMedia(hevc: hevc, requestIDR: {
                        session.requestIdr()
                    }, onFrame: { pixel, generation in
                        frames.yield(SunshinePicture(pixel: pixel, generation: generation))
                    }, onFailure: {
                        DispatchQueue.main.async {
                            update(.closed(String(localized: "Could not decode Sunshine video. Check the host’s encoder settings.")))
                        }
                    })
                case .video(let data, let ptsUs, let keyframe):
                    decoder?.video(data: data, ptsUs: ptsUs, keyframe: keyframe, generation: generation)
                case .audio(let pcm):
                    if audio { decoder?.audio(pcm: pcm) }
                case .inputPaused(let paused):
                    if paused { generation &+= 1 }
                    let event = Update.paused(paused, generation)
                    DispatchQueue.main.async { update(event) }
                case .closed(let reason):
                    DispatchQueue.main.async { update(.closed(SunshineFailure.stream(reason))) }
                    return
                case .idle:
                    continue
                }
            }
        }
    }
}

enum SunshineFailure {
    static func describe(_ error: any Error) -> String {
        guard let failure = error as? GsError, case .Failed(let code, let reason) = failure else {
            return error.localizedDescription
        }
        switch code {
        case "host_identity", "tls":
            return String(localized: "The Sunshine host or certificate could not be verified. Check the host before pairing again.")
        case "unauthorized", "invalid_credentials":
            return String(localized: "The saved pairing is no longer valid. Verify the host and pair again.")
        case "invalid_pin", "pairing_rejected", "invalid_host_proof":
            return String(localized: "Sunshine could not verify the pairing. Check the host and enter a new PIN.")
        case "connection", "timeout":
            return String(localized: "Could not reach Sunshine. Check the host address, HTTP port and network.")
        case "invalid_address":
            return String(localized: "Enter a valid Sunshine host and port.")
        case "invalid_launch":
            return String(localized: "Check the selected app and stream settings.")
        case "encryption_required":
            return String(localized: "The host must support encrypted RTSP.")
        default:
            return reason
        }
    }

    static func stream(_ reason: String) -> String {
        switch reason {
        case "Sunshine's running application changed. Refresh the application list.",
             "the selected Sunshine application is not available":
            String(localized: "The available apps changed. Reconnect to choose an app.")
        case "Sunshine and this client have no common SDR video codec":
            String(localized: "The host and this device have no compatible SDR video codec.")
        case "no decodable video from Sunshine":
            String(localized: "Sunshine did not send a usable picture. Check the host’s video settings.")
        case "the Sunshine certificate or host identity does not match the pairing", "Sunshine TLS authentication failed":
            String(localized: "The Sunshine host or certificate could not be verified. Check the host before pairing again.")
        case "the Sunshine host does not recognize this client":
            String(localized: "The saved pairing is no longer valid. Verify the host and pair again.")
        case "encrypted RTSP is required for this connection":
            String(localized: "The host must support encrypted RTSP.")
        default: reason
        }
    }
}
