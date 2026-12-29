import Foundation
import Network

/// Sunshine uses the GameStream HTTP port for discovery, independently of
/// the administration site and the HTTPS port advertised by the host.
public struct SunshineEndpoint: Hashable, Sendable {
    public static let defaultPort = 47989
    public let host: String
    public let port: Int

    public var address: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    init?(host: String, port: Int) {
        guard (1...65535).contains(port), !host.isEmpty, host.utf8.count <= 254,
              host.utf8.allSatisfy({ $0 < 128 }), !host.contains("%") else { return nil }
        if let ip = IPv6Address(host) {
            self.host = ip.debugDescription
        } else if let ip = IPv4Address(host), ip.debugDescription == host {
            self.host = host
        } else {
            let name = host.hasSuffix(".") ? host.dropLast() : host[...]
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            guard name.utf8.count <= 253, parts.last?.allSatisfy(\.isNumber) == false,
                  parts.allSatisfy({ part in
                      (1...63).contains(part.utf8.count) && part.first != "-" && part.last != "-"
                          && part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
                  }) else { return nil }
            self.host = host.lowercased()
        }
        self.port = port
    }

    init?(_ input: String) {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.utf8.count <= 260 else { return nil }
        let host: String
        let suffix: Substring
        if raw.hasPrefix("[") {
            guard let close = raw.firstIndex(of: "]") else { return nil }
            host = String(raw[..<close].dropFirst())
            guard host.contains(":") else { return nil }
            suffix = raw[close...].dropFirst()
        } else if let colon = raw.firstIndex(of: ":"), !raw[colon...].dropFirst().contains(":") {
            host = String(raw[..<colon])
            suffix = raw[colon...]
        } else {
            host = raw
            suffix = ""
        }
        var port = Self.defaultPort
        if !suffix.isEmpty {
            let digits = suffix.dropFirst()
            guard suffix.first == ":", digits.utf8.count <= 5,
                  digits.allSatisfy(\.isNumber), let value = Int(digits) else { return nil }
            port = value
        }
        self.init(host: host, port: port)
    }
}

public struct SunshineSettings: Codable, Hashable, Sendable {
    public var lowBandwidth = false
    public var bitrateMbps = 20
    public var preferHEVC = false
    public var audio = true

    public init() {}

    public var width: UInt32 { lowBandwidth ? 1280 : 1920 }
    public var height: UInt32 { lowBandwidth ? 720 : 1080 }
    public var fps: UInt32 { lowBandwidth ? 30 : 60 }
    public var bitrateKbps: UInt32 { UInt32(min(max(bitrateMbps, 1), 150) * 1000) }
}

extension ConnectionProfile {
    public var sunshineEndpoint: SunshineEndpoint? {
        guard usesSunshine else { return nil }
        return SunshineEndpoint(host: trimmedHost, port: port)
    }

    public var sunshineStream: SunshineSettings {
        get { sunshineSettings ?? SunshineSettings() }
        set { sunshineSettings = newValue }
    }
}

extension ConnectionStore {
    /// A quick connection needs a stable library ID to retain its local pairing.
    func openSunshine(_ endpoint: SunshineEndpoint) -> ConnectionProfile? {
        if let saved = connections.first(where: { $0.sunshineEndpoint == endpoint }) {
            // A stale or unsupported route must never become a direct connection.
            return saved.isValid ? saved : nil
        }
        let profile = ConnectionProfile(
            name: endpoint.host, host: endpoint.host, port: endpoint.port,
            protocolKind: .sunshine, platform: .windows
        ).normalized()
        add(profile)
        return profile
    }
}
