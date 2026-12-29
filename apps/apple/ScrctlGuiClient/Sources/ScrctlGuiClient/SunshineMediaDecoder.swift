import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox

private enum VideoError: Error {
    case invalid, dimensions, missingReference, decode
}

/// A complete Annex B picture. VideoToolbox takes parameter sets separately
/// and a four-byte big-endian length in place of each slice start code.
struct SunshineMediaPicture {
    private(set) var parameters: [UInt8: Data] = [:]
    private(set) var slices = Data()
    private(set) var randomAccess = false

    init(_ data: Data, hevc: Bool) throws {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var start: Int?
            var zeros = 0
            var units = 0
            for index in bytes.indices {
                if bytes[index] == 0 {
                    zeros += 1
                    continue
                }
                if bytes[index] == 1 && zeros >= 2 {
                    units += 1
                    guard units <= 1024 else { throw VideoError.invalid }
                    if let start {
                        try append(bytes[start..<(index - zeros)], hevc: hevc)
                    }
                    start = index + 1
                } else if start == nil {
                    throw VideoError.invalid
                }
                zeros = 0
            }
            guard let start else { throw VideoError.invalid }
            try append(bytes[start..<(bytes.count - zeros)], hevc: hevc)
        }
        guard !slices.isEmpty else { throw VideoError.invalid }
    }

    private mutating func append(_ nal: Slice<UnsafeRawBufferPointer>, hevc: Bool) throws {
        guard nal.count > (hevc ? 2 : 1), let first = nal.first, first & 0x80 == 0,
              !hevc || nal[nal.startIndex + 1] & 7 != 0 else { throw VideoError.invalid }
        let kind = hevc ? (first >> 1) & 63 : first & 31
        if hevc ? (32...34).contains(kind) : (7...8).contains(kind) {
            guard nal.count <= 65_535 else { throw VideoError.invalid }
            parameters[kind] = Data(nal)
            return
        }
        // Only VCL goes to the SDR decoder. AUD, SEI and padding aren't slices.
        guard hevc ? kind <= 31 : (1...5).contains(kind) else { return }
        let intra = hevc ? (16...21).contains(kind) : kind == 5
        guard slices.isEmpty || randomAccess == intra else { throw VideoError.invalid }
        randomAccess = intra
        var length = UInt32(nal.count).bigEndian
        withUnsafeBytes(of: &length) { slices.append(contentsOf: $0) }
        slices.append(contentsOf: nal)
    }
}

/// Confined to the video worker. A bad or missing reference invalidates the
/// decoder, but cached parameter sets can still bootstrap a headerless IDR.
final class SunshineMediaDecoder {
    enum Result {
        case frame(CVPixelBuffer)
        case requestIDR, waiting, failed
    }

    private let hevc: Bool
    private var parameters: [UInt8: Data] = [:]
    private var stream: VideoStream?
    private var retry: ContinuousClock.Instant?
    private var failedKeyframes = 0

    init(hevc: Bool) { self.hevc = hevc }

    func decode(_ data: Data, ptsUs: UInt64, keyframe: Bool, discontinuity: Bool = false,
                now: ContinuousClock.Instant = .now) -> Result {
        if discontinuity { stream = nil }
        var sync = keyframe
        do {
            let picture = try SunshineMediaPicture(data, hevc: hevc)
            sync = picture.randomAccess
            for (kind, parameter) in picture.parameters where parameters[kind] != parameter {
                parameters[kind] = parameter
                stream = nil
            }
            if stream == nil {
                guard sync else { throw VideoError.missingReference }
                let kinds: [UInt8] = hevc ? [32, 33, 34] : [7, 8]
                let sets = kinds.compactMap { parameters[$0] }
                guard sets.count == kinds.count else { throw VideoError.invalid }
                let format = try hevc ? CMVideoFormatDescription(hevcParameterSets: sets)
                                      : CMVideoFormatDescription(h264ParameterSets: sets)
                stream = try VideoStream(format)
            }
            guard let stream else { throw VideoError.decode }
            let image = try stream.decode(picture.slices, ptsUs: ptsUs)
            failedKeyframes = 0
            retry = nil
            return .frame(image)
        } catch VideoError.dimensions {
            return .failed
        } catch {
            stream = nil
            if sync { failedKeyframes += 1 }
            guard failedKeyframes < 3 else { return .failed }
            if let retry, now < retry { return .waiting }
            retry = now + .milliseconds(250)
            return .requestIDR
        }
    }
}

private final class VideoStream {
    let format: CMVideoFormatDescription
    let session: VTDecompressionSession

    init(_ format: CMVideoFormatDescription) throws {
        let size = CMVideoFormatDescriptionGetDimensions(format)
        guard (1...4096).contains(max(size.width, size.height)),
              (1...2160).contains(min(size.width, size.height)) else { throw VideoError.dimensions }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else { throw VideoError.decode }
        self.format = format
        self.session = session
    }

    deinit { VTDecompressionSessionInvalidate(session) }

    func decode(_ bytes: Data, ptsUs: UInt64) throws -> CVPixelBuffer {
        guard let time = Int64(exactly: ptsUs) else { throw VideoError.invalid }
        let block = try CMBlockBuffer(length: bytes.count, flags: .assureMemoryNow)
        try bytes.withUnsafeBytes { try block.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: time, timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(dataBuffer: block, formatDescription: format, numSamples: 1,
                                        sampleTimings: [timing], sampleSizes: [bytes.count])
        // No async or temporal flags. The handler has completed on return,
        // even when VideoToolbox invoked it from a different thread.
        let output = OSAllocatedUnfairLock(uncheckedState: Optional<CVPixelBuffer>.none)
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
                                                        flags: [], infoFlagsOut: nil) { status, flags, image, _, _ in
            guard status == noErr, flags.isDisjoint(with: [.frameDropped, .frameInterrupted]) else { return }
            output.withLockUnchecked { $0 = image }
        }
        guard status == noErr, let image = output.withLockUnchecked({ $0 }) else { throw VideoError.decode }
        return image
    }
}
