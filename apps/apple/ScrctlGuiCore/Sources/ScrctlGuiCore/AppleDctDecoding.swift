import Foundation
import Metal
import ScrctlMetalDct

/// GPU capability concerns Adaptive DCT decoding, independently of presentation.
public enum AppleDctDecoding {
    fileprivate static let shaderSource: String? = {
        guard let url = Bundle.module.url(forResource: "AdaptiveDct", withExtension: "metal") else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }()

    public static let hardwareAvailable = shaderSource?.withCString {
        scrctl_metal_dct_available($0) != 0
    } ?? false

    public static func registerHardware() -> UInt64 {
        guard let shaderSource else { return 0 }
        return shaderSource.withCString { scrctl_metal_dct_register($0) }
    }

    public static func discardHardware(_ token: UInt64) {
        scrctl_metal_dct_discard(token)
    }
}

/// One native Metal backend and its exact-sequence frame lookup for a single session.
/// The native backend synchronizes publication and lease ownership internally.
public final class AppleDctFrameSource: @unchecked Sendable {
    private let handle: UnsafeMutableRawPointer

    public init?() {
        guard let handle = AppleDctDecoding.shaderSource?.withCString({
            scrctl_metal_dct_create($0)
        }) else { return nil }
        self.handle = handle
    }

    deinit {
        scrctl_metal_dct_release(handle)
    }

    /// Returns a one-shot Core registration. Core consumes it when attaching;
    /// callers must discard a registration they never attach.
    public func takeRegistrationToken() -> UInt64 {
        scrctl_metal_dct_take_token(handle)
    }

    public func lease(sequence: UInt64) -> AppleDctFrameLease? {
        scrctl_metal_dct_acquire(handle, sequence).map {
            AppleDctFrameLease(handle: $0, sequence: sequence)
        }
    }
}

/// A read-only frame. Hold the lease until every command that samples its
/// texture has completed. Retaining the texture alone does not protect its pixels.
public final class AppleDctFrameLease: @unchecked Sendable {
    public let texture: any MTLTexture
    public let sequence: UInt64
    private let handle: OpaquePointer

    fileprivate init(handle: OpaquePointer, sequence: UInt64) {
        self.handle = handle
        self.sequence = sequence
        self.texture = scrctl_metal_dct_lease_texture(handle)
    }

    deinit {
        scrctl_metal_dct_lease_release(handle)
    }
}
