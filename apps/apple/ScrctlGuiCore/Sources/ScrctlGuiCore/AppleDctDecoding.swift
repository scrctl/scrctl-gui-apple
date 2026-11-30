import Foundation
import ScrctlMetalDct

/// GPU capability concerns Adaptive DCT decoding, independently of presentation.
public enum AppleDctDecoding {
    private static let shaderSource: String? = {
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
