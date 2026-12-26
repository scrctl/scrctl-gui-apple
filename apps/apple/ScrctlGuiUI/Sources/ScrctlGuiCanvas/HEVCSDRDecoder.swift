#if os(macOS) || os(iOS)
import CoreMedia
import CoreVideo
import os
import VideoToolbox

/// A single SDR HEVC stream. Use one serial caller for the life of the decoder.
public final class HEVCSDRDecoder {
    public enum Failure: Error {
        case unsupportedFormat
        case videoToolbox(OSStatus)
    }

    private let format: CMVideoFormatDescription
    private let session: VTDecompressionSession

    public init(format: CMVideoFormatDescription) throws {
        guard CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC else {
            throw Failure.unsupportedFormat
        }

        let outputAttributes = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ] as CFDictionary
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: outputAttributes,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else { throw Failure.videoToolbox(status) }
        self.format = format
        self.session = session
    }

    /// Query the actual session. A missing property conveys no hardware verdict.
    public var hardwareAccelerated: Bool? {
        #if os(macOS)
        var value: CFTypeRef?
        let status = VTSessionCopyProperty(
            session,
            key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
            allocator: nil,
            valueOut: &value
        )
        guard status == noErr else { return nil }
        return value as? Bool
        #else
        return nil
        #endif
    }

    deinit {
        VTDecompressionSessionInvalidate(session)
    }

    // A successful callback with frameInterrupted may contain a black placeholder.
    // Return nil so the RTP layer waits for a new reference picture.
    static func usableImage(_ image: CVPixelBuffer?, flags: VTDecodeInfoFlags) -> CVPixelBuffer? {
        flags.isDisjoint(with: [.frameDropped, .frameInterrupted]) ? image : nil
    }

    /// Decodes one complete length-prefixed HEVC access unit in decode order.
    /// A dropped frame returns nil. A format change requires a new decoder.
    public func decode(_ sample: CMSampleBuffer) throws -> CVPixelBuffer? {
        guard let sampleFormat = CMSampleBufferGetFormatDescription(sample),
              CMFormatDescriptionEqual(format, otherFormatDescription: sampleFormat) else {
            throw Failure.unsupportedFormat
        }

        // Without asynchronous or temporal processing flags VideoToolbox calls
        // the output handler before DecodeFrame returns.
        let output = OSAllocatedUnfairLock(
            uncheckedState: (status: OSStatus(noErr), image: Optional<CVPixelBuffer>.none)
        )
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [],
            infoFlagsOut: nil
        ) { status, flags, image, _, _ in
            output.withLockUnchecked { $0 = (status, Self.usableImage(image, flags: flags)) }
        }
        guard status == noErr else { throw Failure.videoToolbox(status) }
        return try output.withLockUnchecked {
            guard $0.status == noErr else { throw Failure.videoToolbox($0.status) }
            return $0.image
        }
    }
}
#endif
