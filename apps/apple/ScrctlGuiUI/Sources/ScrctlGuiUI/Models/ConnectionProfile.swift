import Foundation
import Security
import ScrctlGuiCanvas

extension ConnectionProfile {
    /// Deterministic preview palette derived from the identifier so a connection
    /// keeps the same tile colour across launches.
    public static func suggestedPalette(for id: UUID) -> TilePalette {
        let checksum = id.uuidString.unicodeScalars.reduce(0) { partial, scalar in
            partial &+ Int(scalar.value)
        }
        let all = TilePalette.allCases
        return all[checksum % all.count]
    }
}

/// Groups of connections shown in the library sidebar.
public enum LibrarySection: String, Codable, CaseIterable, Identifiable, Sendable {
    case nearby
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .nearby: NSLocalizedString("Nearby", comment: "Library section")
        case .custom: NSLocalizedString("Custom", comment: "Library section")
        }
    }

    /// Title used for the content pane. The custom library is the app's main
    /// "all connections" list.
    public var screenTitle: String {
        self == .custom ? NSLocalizedString("All Connections", comment: "Library pane title") : title
    }

    public var systemImage: String {
        switch self {
        case .nearby: "dot.radiowaves.left.and.right"
        case .custom: "square.grid.2x2"
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        self = Self(rawValue: value) ?? .custom
    }

    /// New hand-made connections always land in the custom section.
    public static var defaultDestination: LibrarySection { .custom }
}

/// A user-created folder inside the custom library.
public struct LibraryGroup: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }
}

/// Sidebar selection: one of the fixed sections or a custom group.
public enum LibraryDestination: Hashable, Sendable {
    case section(LibrarySection)
    case group(UUID)
}

/// How the SSH jump host authenticates.
public enum SSHAuthMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    case password
    case privateKey

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .password: NSLocalizedString("Password", comment: "SSH authentication method")
        case .privateKey: NSLocalizedString("Private Key", comment: "SSH authentication method")
        }
    }
}

/// Optional SSH jump host used to reach a LAN-only VNC server.
public struct SSHProfile: Codable, Hashable, Sendable {
    public var enabled: Bool
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: SSHAuthMethod
    public var keyPath: String
    /// Key imported through the app and kept in the Keychain (used on iOS,
    /// where there is no `~/.ssh` to browse).
    public var importedKeyID: UUID?
    public var hostKeyFingerprint: String

    public init(
        enabled: Bool = false,
        host: String = "",
        port: Int = 22,
        username: String = "",
        authMethod: SSHAuthMethod = .password,
        keyPath: String = "",
        importedKeyID: UUID? = nil,
        hostKeyFingerprint: String = ""
    ) {
        self.enabled = enabled
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.keyPath = keyPath
        self.importedKeyID = importedKeyID
        self.hostKeyFingerprint = hostKeyFingerprint
    }
}

public enum FrameUpdateMode: Equatable, Sendable {
    case live, onDemand
}

public enum FrameUpdatePolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic, live, onDemand

    public var id: String { rawValue }
    public var initialMode: FrameUpdateMode { self == .live ? .live : .onDemand }

    public var title: String {
        switch self {
        case .automatic: NSLocalizedString("Automatic", comment: "Frame update policy")
        case .live: NSLocalizedString("Live Streaming", comment: "Frame update policy")
        case .onDemand: NSLocalizedString("On-Demand Frames", comment: "Frame update policy")
        }
    }
}

/// Initial JPEG quality for RFB encodings that support it.
public enum ConnectionQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    case low
    case balanced
    case high

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .low: NSLocalizedString("Low", comment: "Connection quality")
        case .balanced: NSLocalizedString("Balanced", comment: "Connection quality")
        case .high: NSLocalizedString("High", comment: "Connection quality")
        }
    }

    public var jpegLevel: UInt8 {
        switch self {
        case .low: 3
        case .balanced: 6
        case .high: 9
        }
    }
}

/// An engine runs a session. A connection source supplies its target.
public enum SessionEngine: String, CaseIterable, Sendable {
    case vnc, macHighPerformance, sunshine, spice, xdb

    func accepts(_ capabilities: Set<TunnelCapability>) -> Bool {
        switch self {
        case .vnc, .spice: capabilities.contains(.tcpStream)
        case .macHighPerformance: capabilities.isSuperset(of: [.tcpStream, .udpDatagrams])
        case .sunshine: false // The GameStream transport owns its direct TCP and UDP sockets.
        case .xdb: false // A paired device is opened through the local XDB runtime.
        }
    }
}

/// Persist the source, including the distinction between PVE and direct SPICE.
public enum DesktopProtocol: String, Codable, Sendable {
    case vnc, macHighPerformance, sunshine, spice, proxmox

    public var engine: SessionEngine {
        switch self {
        case .vnc: .vnc
        case .macHighPerformance: .macHighPerformance
        case .sunshine: .sunshine
        case .spice, .proxmox: .spice
        }
    }

    func accepts(_ capabilities: Set<TunnelCapability>) -> Bool {
        engine.accepts(capabilities)
    }

    var availableTunnelKinds: [TunnelKind] {
        TunnelKind.allCases.filter { accepts($0.capabilities) }
    }
}

public struct MacDisplaySize: RawRepresentable, Codable, Hashable, Sendable, CaseIterable {
    public let rawValue: String
    public let width: Int
    public let height: Int
    public let scale: Int
    public var fits: Bool { width == 0 }
    public var mode: String { String(rawValue.prefix { $0 != "@" }) }
    public static let hd = Self(rawValue: "720p")!
    public static let fullHD = Self(rawValue: "1080p")!
    public static let ultraHD = Self(rawValue: "4k")!
    public static let fit = Self(rawValue: "fit")!
    public static let allCases = [fit, hd, fullHD, ultraHD]

    public init?(rawValue: String) {
        let two = rawValue.hasSuffix("@2")
        let key = two ? String(rawValue.dropLast(2)) : rawValue
        let factor = two ? 2 : 1
        let w, h: Int
        switch key {
        case "fit": (w, h) = (0, 0)
        case "720p": (w, h) = (1280, 720)
        case "1080p": (w, h) = (1920, 1080)
        case "4k": (w, h) = (3840, 2160)
        default:
            let parts = key.split(separator: "x", omittingEmptySubsequences: false)
            guard parts.count == 2, let x = Int(parts[0]), let y = Int(parts[1]),
                  x >= 320, y >= 320, key == "\(x)x\(y)" else { return nil }
            (w, h) = (x, y)
        }
        guard max(w, h) <= 3840 / factor, min(w, h) <= 2160 / factor,
              w * factor % 2 == 0, h * factor % 2 == 0 else { return nil }
        self.rawValue = rawValue
        (width, height, scale) = (w, h, factor)
    }

    public var title: String {
        fits ? String(localized: "Fit this screen") : "\(width) × \(height)"
    }

    public func withScale(_ value: Int) -> Self? {
        Self(rawValue: mode + (value == 2 ? "@2" : ""))
    }

    public func resolved(pixels: CGSize) -> Self {
        guard fits else { return self }
        let w = pixels.width, h = pixels.height
        guard w > 0, h > 0, w.isFinite, h.isFinite else { return .fullHD }
        let short = min(w, h)
        let ratio = min(max(1, 720 * CGFloat(scale) / short),
                        (scale == 2 ? 2560 : 2160) / max(w, h), sqrt(3_145_728 / w / h))
        // Align the encoded pixels, including the minimum, before converting to points.
        let block = 32
        let minimum = (600 * scale + block - 1) / block
        func points(_ axis: CGFloat) -> Int {
            max(minimum, Int(axis * ratio / CGFloat(block))) * block / scale
        }
        return Self(rawValue: "\(points(w))x\(points(h))" + (scale == 2 ? "@2" : "")) ?? .fullHD
    }

    public var pixels: (width: Int, height: Int) { (width * scale, height * scale) }
    // HEVC may centre the visible desktop inside a block-aligned buffer.
    public func visibleSize(codedWidth: Int, codedHeight: Int, dynamic: Bool) -> (Int, Int)? {
        let (w, h) = pixels
        func matches(_ coded: Int, _ visible: Int) -> Bool {
            visible > 0 && (coded == visible || [16, 32, 64].contains { (visible + $0 - 1) / $0 * $0 == coded })
        }
        if matches(codedWidth, w), matches(codedHeight, h) { return (w, h) }
        if dynamic, matches(codedWidth, h), matches(codedHeight, w) { return (h, w) }
        return nil
    }

    /// The server may substitute a different desktop (e.g. below its HiDPI minimum).
    /// Keep known codec padding out of both rendering and pointer geometry.
    public func receivedSize(width: Int, height: Int) -> (Int, Int) {
        visibleSize(codedWidth: width, codedHeight: height, dynamic: false) ?? (width, height)
    }

    public func request(dynamic: Bool) -> String {
        "\(width)x\(height)@\(scale)" + (dynamic ? "d" : "")
    }
}

/// A saved remote computer.
public struct ConnectionProfile: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    /// Missing in pre-SPICE libraries. The VNC and TLS ports are independent.
    public var protocolKind: DesktopProtocol?
    public var macDisplaySize: MacDisplaySize?
    public var hpBandwidth: UInt16?
    public var hpFitWindow: Bool?
    public var sunshineSettings: SunshineSettings?

    public var followsHPWindow: Bool {
        #if os(macOS)
        hpFitWindow ?? (macDisplaySize == nil)
        #else
        false
        #endif
    }
    public var spiceTLSPort: Int?
    public var spiceCAPEM: String?
    /// Only persistent PVE metadata. The API login and console ticket never enter the library.
    public var proxmoxPort: Int?
    public var proxmoxVMID: UInt32?
    public var proxmoxFingerprint: String?
    public var disconnectAction: DisconnectAction?
    public var platform: RemoteOS
    public var section: LibrarySection
    public var palette: TilePalette
    public var authentication: AuthenticationMethod
    public var username: String
    public var isFavorite: Bool
    public var isDiscovered: Bool
    /// Custom-library folder, when the connection belongs to one.
    public var groupID: UUID?
    public var controls: ControlPreferences
    public var tunnelID: UUID?
    // Legacy per-connection tunnels remain usable until explicitly replaced.
    public var ssh: SSHProfile?
    /// Full wg-quick configuration text. Mutually exclusive with `ssh` and OpenVPN.
    public var wireGuardConfig: String?
    /// Full `.ovpn` profile text. Mutually exclusive with `ssh` and WireGuard.
    public var openVpnConfig: String?
    public var createdAt: Date
    public var lastConnectedAt: Date?
    /// Sessions started from this connection. Optional so older stores decode.
    public var connectionCount: Int?
    /// Absent in older libraries, which started at high quality.
    public var quality: ConnectionQuality?
    public var frameUpdatePolicy: FrameUpdatePolicy?
    /// Absent in older libraries. Display memory is enabled by default.
    public var rememberSelectedDisplay: Bool?
    /// Last display explicitly selected while remembering was enabled.
    public var preferredDisplayID: Int?

    public init(
        id: UUID = UUID(),
        name: String = "",
        host: String = "",
        port: Int? = nil,
        protocolKind: DesktopProtocol? = nil,
        spiceTLSPort: Int? = nil,
        spiceCAPEM: String? = nil,
        platform: RemoteOS = .macos,
        section: LibrarySection = .custom,
        palette: TilePalette? = nil,
        authentication: AuthenticationMethod = .vncPassword,
        username: String = "",
        isFavorite: Bool = false,
        isDiscovered: Bool = false,
        groupID: UUID? = nil,
        controls: ControlPreferences = ControlPreferences(),
        ssh: SSHProfile? = nil,
        wireGuardConfig: String? = nil,
        openVpnConfig: String? = nil,
        createdAt: Date = .now,
        lastConnectedAt: Date? = nil,
        connectionCount: Int? = nil,
        quality: ConnectionQuality? = nil,
        frameUpdatePolicy: FrameUpdatePolicy? = nil,
        rememberSelectedDisplay: Bool? = nil,
        preferredDisplayID: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port ?? (protocolKind == .sunshine ? SunshineEndpoint.defaultPort : 5900)
        self.protocolKind = protocolKind
        self.spiceTLSPort = spiceTLSPort
        self.spiceCAPEM = spiceCAPEM
        self.platform = platform
        self.section = section
        self.palette = palette ?? ConnectionProfile.suggestedPalette(for: id)
        self.authentication = authentication
        self.username = username
        self.isFavorite = isFavorite
        self.isDiscovered = isDiscovered
        self.groupID = groupID
        self.controls = controls
        self.ssh = ssh
        self.wireGuardConfig = wireGuardConfig
        self.openVpnConfig = openVpnConfig
        self.createdAt = createdAt
        self.lastConnectedAt = lastConnectedAt
        self.connectionCount = connectionCount
        self.quality = quality
        self.frameUpdatePolicy = frameUpdatePolicy
        self.rememberSelectedDisplay = rememberSelectedDisplay
        self.preferredDisplayID = preferredDisplayID
    }

    /// Applies the launch choice to a session copy of the saved profile.
    public func forSession(observeOnly: Bool) -> Self {
        var profile = self
        profile.controls.startInObserveMode = observeOnly || controls.startInObserveMode
        return profile
    }

    // MARK: - Derived values

    public var engine: SessionEngine { (protocolKind ?? .vnc).engine }
    public var usesVNC: Bool { engine == .vnc }
    public var usesMacHighPerformance: Bool { engine == .macHighPerformance }
    public var usesSunshine: Bool { engine == .sunshine }

    // Match the endpoint and account constraints of the LAN transport.
    public static func validMacHost(_ host: String) -> Bool {
        let fields = host.split(separator: ".", omittingEmptySubsequences: false)
        let parts = fields.compactMap { UInt8($0) }
        guard fields.count == 4, parts.count == 4,
              parts.map({ String($0) }).joined(separator: ".") == host else { return false }
        return parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1]))
            || (parts[0] == 192 && parts[1] == 168)
    }

    public static func validMacAccount(_ name: String) -> Bool {
        (1...63).contains(name.utf8.count) && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public var usesProxmox: Bool { protocolKind == .proxmox }
    public var usesSpice: Bool { engine == .spice }
    public var connectionPort: Int {
        if usesMacHighPerformance { return 5900 }
        if usesProxmox { return proxmoxPort ?? 8006 }
        return usesSpice ? (spiceTLSPort ?? 5901) : port
    }
    public var normalizedSpiceCA: String? {
        guard let pem = spiceCAPEM?.trimmingCharacters(in: .whitespacesAndNewlines), !pem.isEmpty else { return nil }
        return pem
    }

    /// Only public certificate blocks can go into the JSON library. Chain and
    /// hostname verification belong to the TLS transport.
    public var spiceCAIsValid: Bool {
        guard let pem = normalizedSpiceCA else { return true }
        guard pem.utf8.count <= 256 * 1024 else { return false }
        let begin = "-----BEGIN CERTIFICATE-----"
        let end = "-----END CERTIFICATE-----"
        var rest = pem[...]
        while !rest.isEmpty {
            guard rest.hasPrefix(begin), let marker = rest.range(of: end) else { return false }
            let payload = rest[..<marker.lowerBound].dropFirst(begin.count).filter { !$0.isWhitespace }
            guard let der = Data(base64Encoded: String(payload)),
                  SecCertificateCreateWithData(nil, der as CFData) != nil else { return false }
            rest = rest[marker.upperBound...].drop(while: { $0.isWhitespace })
        }
        return true
    }

    public var hasTunnel: Bool { tunnelID != nil || hasInlineTunnel }
    public var hasInlineTunnel: Bool { ssh?.enabled == true || hasWireGuardConfig || hasOpenVpnConfig }

    public var remembersSelectedDisplay: Bool { rememberSelectedDisplay ?? true }
    public var initialQuality: ConnectionQuality { quality ?? .high }
    public var initialFrameUpdatePolicy: FrameUpdatePolicy { frameUpdatePolicy ?? .automatic }

    public var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var isValid: Bool {
        !trimmedName.isEmpty
            && !trimmedHost.isEmpty
            && (1...65535).contains(connectionPort)
            && (!usesSunshine || (!hasTunnel && sunshineEndpoint != nil && (1...150).contains(sunshineStream.bitrateMbps)))
            && (!usesMacHighPerformance || (!hasInlineTunnel && Self.validMacHost(trimmedHost)
                && Self.validMacAccount(username.trimmingCharacters(in: .whitespacesAndNewlines))))
            && (usesSpice ? !hasInlineTunnel && spiceCAIsValid : sshIsValid)
            && (!usesProxmox || (ProxmoxAccount(self) != nil && (proxmoxVMID ?? 0) > 0))
    }

    public var sshIsValid: Bool {
        guard let ssh, ssh.enabled else { return true }
        return ssh.isValid
    }

    public var hasWireGuardConfig: Bool {
        guard let wireGuardConfig else { return false }
        return !wireGuardConfig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var hasOpenVpnConfig: Bool {
        guard let openVpnConfig else { return false }
        return !openVpnConfig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// SSH, WireGuard and OpenVPN each build the transport tunnel; the core
    /// rejects a session that carries more than one.
    public var hasTunnelConflict: Bool {
        [tunnelID != nil, ssh?.enabled ?? false, hasWireGuardConfig, hasOpenVpnConfig]
            .filter { $0 }
            .count > 1
    }

    public var endpoint: String {
        if usesProxmox {
            let vm = proxmoxVMID.map { " · VM \($0)" } ?? ""
            return "PVE\(vm) · \(host):\(connectionPort)"
        }
        if usesMacHighPerformance { return String(localized: "Mac High Performance (Experimental)") + " · " + host }
        if usesSunshine { return "Sunshine · " + (sunshineEndpoint?.address ?? trimmedHost) }
        if usesSpice { return "SPICE TLS · \(host):\(connectionPort)" }
        return port == 5900 ? host : "\(host):\(port)"
    }

    /// Subtitle under the tile name.
    public var subtitle: String {
        if isDiscovered {
            guard !host.isEmpty else {
                return NSLocalizedString("Discovered nearby", comment: "Tile subtitle")
            }
            return String(
                format: NSLocalizedString("%@ · Nearby", comment: "Tile subtitle: host · Nearby"),
                host
            )
        }
        return endpoint
    }

    public var searchIndex: String {
        "\(name) \(host) \(username) \(section.title) \(usesVNC ? "" : endpoint)".lowercased()
    }

    /// Returns a trimmed copy with a valid port, ready to persist.
    public func normalized() -> ConnectionProfile {
        var copy = self
        copy.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.port = min(max(port, 1), 65535)
        copy.spiceCAPEM = protocolKind == .spice ? normalizedSpiceCA : nil
        if usesProxmox {
            copy.username = ProxmoxAccount.qualifiedUser(username)
            copy.proxmoxPort = connectionPort
            copy.spiceTLSPort = nil
            copy.authentication = .none
        } else {
            copy.clearProxmoxTarget()
        }
        if usesMacHighPerformance {
            copy.platform = .macos
            copy.authentication = .macOSAccount
            #if os(macOS)
            copy.hpFitWindow = followsHPWindow
            #endif
            copy.macDisplaySize = macDisplaySize ?? .fit
            copy.disconnectAction = nil
            copy.isDiscovered = false
        } else {
            copy.macDisplaySize = nil
        }
        if usesSunshine {
            copy.host = sunshineEndpoint?.host ?? trimmedHost
            copy.port = port
            copy.username = ""
            copy.authentication = .none
            copy.spiceTLSPort = nil
            copy.hpBandwidth = nil
            copy.hpFitWindow = nil
            copy.controls.hpSharedClipboard = nil
            copy.controls.sharedClipboard = false
            copy.controls.autoReconnect = false
            copy.disconnectAction = nil
            copy.isDiscovered = false
        } else {
            copy.sunshineSettings = nil
        }
        if !usesSpice { copy.controls.spiceSharedClipboard = nil }
        if var ssh = copy.ssh {
            ssh.host = ssh.host.trimmingCharacters(in: .whitespacesAndNewlines)
            ssh.username = ssh.username.trimmingCharacters(in: .whitespacesAndNewlines)
            ssh.keyPath = ssh.keyPath.trimmingCharacters(in: .whitespacesAndNewlines)
            ssh.hostKeyFingerprint = ssh.hostKeyFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
            ssh.port = min(max(ssh.port, 1), 65535)
            copy.ssh = ssh
        }
        if let config = copy.wireGuardConfig {
            let trimmed = config.trimmingCharacters(in: .whitespacesAndNewlines)
            copy.wireGuardConfig = trimmed.isEmpty ? nil : trimmed
        }
        if let config = copy.openVpnConfig {
            let trimmed = config.trimmingCharacters(in: .whitespacesAndNewlines)
            copy.openVpnConfig = trimmed.isEmpty ? nil : trimmed
        }
        return copy
    }

    mutating func clearProxmoxTarget() {
        proxmoxPort = nil
        proxmoxVMID = nil
        proxmoxFingerprint = nil
    }

    public static func draft(
        section: LibrarySection = .defaultDestination,
        platform: RemoteOS = .macos,
        controls: ControlPreferences = ControlPreferences()
    ) -> ConnectionProfile {
        var profile = ConnectionProfile(platform: platform, section: section)
        profile.controls = controls
        return profile
    }
}

/// Default presentation and input preferences for one connection.
public struct ControlPreferences: Codable, Hashable, Sendable {
    public var startInObserveMode: Bool
    public var sharedClipboard: Bool
    /// Legacy SPICE connections inherited a hidden VNC default. Require separate opt-in.
    public var spiceSharedClipboard: Bool?
    // Legacy HP preference, migrated on library load.
    public var hpControlOnConnect: Bool?
    public var hpSharedClipboard: Bool?
    public var cursorMode: CursorMode
    public var scaling: RemoteContentMode
    public var autoReconnect: Bool
    public var keepScreenAwake: Bool
    /// Optional so profiles saved before pinch zoom existed still decode.
    public var zoomEnabled: Bool?
    public var remoteScalePercent: Int?

    public init(
        startInObserveMode: Bool = false,
        sharedClipboard: Bool = true,
        cursorMode: CursorMode = .trackpadAndMouse,
        scaling: RemoteContentMode = .fit,
        autoReconnect: Bool = true,
        keepScreenAwake: Bool = true,
        zoomEnabled: Bool? = nil,
        remoteScalePercent: Int? = nil
    ) {
        self.startInObserveMode = startInObserveMode
        self.sharedClipboard = sharedClipboard
        self.cursorMode = cursorMode
        self.scaling = scaling
        self.autoReconnect = autoReconnect
        self.keepScreenAwake = keepScreenAwake
        self.zoomEnabled = zoomEnabled
        self.remoteScalePercent = remoteScalePercent
    }
}

/// The remote operating system, used for the tile glyph and sensible defaults.
public enum RemoteOS: String, Codable, CaseIterable, Identifiable, Sendable {
    case macos
    case windows
    case linux
    case unix
    case generic

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .macos: "macOS"
        case .windows: "Windows"
        case .linux: "Linux"
        case .unix: "Unix"
        case .generic: NSLocalizedString("Other", comment: "Remote operating system")
        }
    }

    public var symbolName: String {
        switch self {
        case .macos: "macwindow"
        case .windows: "pc"
        case .linux: "terminal"
        case .unix: "server.rack"
        case .generic: "display"
        }
    }

    public var defaultPort: Int { 5900 }
}

/// Authentication the server will ask for. Credentials are never persisted.
public enum AuthenticationMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    case vncPassword
    case macOSAccount
    case macOSAccountSharing
    case none

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .vncPassword: NSLocalizedString("VNC Password", comment: "Authentication method")
        case .macOSAccountSharing: NSLocalizedString("Mac Account — Request Shared Session", comment: "Authentication method")
        case .macOSAccount: NSLocalizedString("macOS Account", comment: "Authentication method")
        case .none: NSLocalizedString("None", comment: "Authentication method")
        }
    }

    public var requiresUsername: Bool { self == .macOSAccount || self == .macOSAccountSharing }
}

/// How touch input is translated into remote pointer movement.
public enum CursorMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case touch
    case trackpad
    case trackpadAndMouse

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .touch: NSLocalizedString("Touch", comment: "Cursor mode")
        case .trackpad: NSLocalizedString("Trackpad", comment: "Cursor mode")
        case .trackpadAndMouse: NSLocalizedString("Hybrid Mode", comment: "Cursor mode")
        }
    }

    public var systemImage: String {
        switch self {
        case .touch: "hand.tap"
        case .trackpad: "rectangle.and.hand.point.up.left"
        case .trackpadAndMouse: "computermouse"
        }
    }

    public var help: String {
        switch self {
        case .touch:
            NSLocalizedString(
                "Taps jump the pointer to the touched spot. Drag to move the pointer.",
                comment: "Cursor mode help"
            )
        case .trackpad:
            NSLocalizedString(
                "The screen behaves like a trackpad; the pointer moves relative to your fingers.",
                comment: "Cursor mode help"
            )
        case .trackpadAndMouse:
            NSLocalizedString(
                "Tap where you touch. Drag to move the cursor and follow it with the desktop.",
                comment: "Cursor mode help"
            )
        }
    }
}
