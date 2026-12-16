import Foundation
import rfb_ffiFFI

// Rust allocated the entire serialized Option<Vec<u8>>. Release the allocation
// using its original pointer and capacity, even though Data exposes only pixels.
private final class FrameAllocation: @unchecked Sendable {
    let buffer: RustBuffer

    init(_ buffer: RustBuffer) { self.buffer = buffer }

    deinit {
        var status = RustCallStatus()
        ffi_rfb_ffi_rustbuffer_free(buffer, &status)
        precondition(status.code == 0)
    }
}

extension RemoteSession {
    public func framePixels(rect: Rect, scale: UInt16) -> Data? {
        var status = RustCallStatus()
        let buffer = uniffi_rfb_ffi_fn_method_remotesession_frame_pixels_scaled(
            uniffiCloneHandle(), FfiConverterTypeRect_lower(rect), scale, &status)
        guard status.code == 0 else {
            _ = FrameAllocation(status.errorBuf)
            return nil
        }
        return adoptFramePixels(buffer)
    }
}

internal func adoptFramePixels(_ buffer: RustBuffer) -> Data? {
    let owner = FrameAllocation(buffer)
    return withExtendedLifetime(owner) {
        guard buffer.len >= 5, let start = buffer.data, start[0] == 1 else { return nil }
        let length = Int(UInt32(bigEndian: UnsafeRawPointer(start + 1)
            .loadUnaligned(as: UInt32.self)))
        guard length == buffer.len - 5 else { return nil }
        return Data(bytesNoCopy: start + 5, count: length,
                    deallocator: .custom { _, _ in withExtendedLifetime(owner) {} })
    }
}
