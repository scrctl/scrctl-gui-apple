import CoreGraphics
import Foundation
import ScrctlGuiCanvas

// MARK: - Session state

/// Classification of a session failure reported by the core. Frontends
/// localize on this value; the reason string is only a diagnostic fallback.
public enum RemoteFailureKind: Equatable, Sendable {
    case unknown
    case network
    case connectionRefused
    case missingUsername
    case missingPassword
    case authenticationFailed
    case unsupportedVersion
    case unsupportedSecurityType
    case protocolViolation
    case decode
    case tunnel
    case sshTunnel
    case closed
    case invalidInput
    case macSessionChoiceRequired
    case macCredentialsRequired
    case macGuestRequestFailed

    var requiresMacAccount: Bool {
        self == .missingUsername || offersMacGuestAccess
    }

    var offersMacGuestAccess: Bool {
        self == .macCredentialsRequired || self == .macGuestRequestFailed
    }
}

public enum MacSessionChoice: Sendable {
    case personal, share, guest
}

/// A failure raised while opening a session, carrying the core's error code
/// alongside its diagnostic text.
public struct RemoteSessionFailure: Error, LocalizedError, Sendable {
    public let kind: RemoteFailureKind
    public let reason: String

    public init(kind: RemoteFailureKind, reason: String) {
        self.kind = kind
        self.reason = reason
    }

    public var errorDescription: String? { reason }
}

public enum RemoteSessionState: Equatable, Sendable {
    case idle
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case disconnected(reason: String?, kind: RemoteFailureKind = .unknown)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var isTerminal: Bool {
        if case .disconnected = self { return true }
        return false
    }

    public var label: String {
        switch self {
        case .idle: NSLocalizedString("Idle", comment: "Session state")
        case .connecting: NSLocalizedString("Connecting…", comment: "Session state")
        case .connected: NSLocalizedString("Connected", comment: "Session state")
        case .reconnecting(let attempt):
            String(
                format: NSLocalizedString("Reconnecting… (%lld)", comment: "Session state with attempt"),
                attempt
            )
        case .disconnected: NSLocalizedString("Disconnected", comment: "Session state")
        }
    }
}

public struct RemoteDisplay: Identifiable, Hashable, Sendable {
    public var id: Int
    public var name: String
    public var width: Int
    public var height: Int
    public var isPrimary: Bool
    public var origin: CGPoint

    public init(id: Int, name: String, width: Int, height: Int, isPrimary: Bool = true, origin: CGPoint = .zero) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.origin = origin
        self.isPrimary = isPrimary
    }

    public var resolutionLabel: String { "\(width) × \(height)" }
}

/// One framebuffer update. `region == nil` means the payload is a full frame.
public struct RemoteFrame: Sendable {
    public var width: Int
    public var height: Int
    public var region: RemoteRegion?
    private enum Pixels: Sendable {
        case bytes(Data)
        case texture(RemoteCanvasTexture)
    }
    private var pixels: Pixels
    public var canvasTexture: RemoteCanvasTexture? {
        if case .texture(let texture) = pixels { return texture }
        return nil
    }
    public var data: Data {
        get {
            switch pixels {
            case .bytes(let bytes): return bytes
            case .texture(let texture): return texture.pixels()
            }
        }
        set { pixels = .bytes(newValue) }
    }
    /// All rectangles from one engine framebuffer update share this sequence.
    public var sequence: UInt64?
    public var viewport: RemoteViewport?
    /// Consecutive UI-bound updates while presentation diagnostics are enabled.
    public var presentationSequence: UInt64?

    public init(width: Int, height: Int, region: RemoteRegion? = nil, data: Data, sequence: UInt64? = nil, viewport: RemoteViewport? = nil) {
        self.width = width
        self.height = height
        self.region = region
        self.pixels = .bytes(data)
        self.sequence = sequence
        self.viewport = viewport
    }

    public init(texture: RemoteCanvasTexture, sequence: UInt64) {
        self.width = texture.texture.width
        self.height = texture.texture.height
        self.pixels = .texture(texture)
        self.sequence = sequence
    }
}

/// Holds the patches for one pending UI delivery. The producer and consumer
/// access the buffer under the same lock.
public final class RemoteFrameBatch: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [RemoteFrame]
    private var consumed = false
    private static let maxPatches = 8

    public init(_ frame: RemoteFrame) {
        frames = [frame]
    }

    /// Returns false when the caller must start a new delivery.
    public func append(_ frame: RemoteFrame, snapshot: () -> RemoteFrame?) -> Bool {
        lock.withLock {
            guard !consumed, let first = frames.first,
                  first.width == frame.width, first.height == frame.height,
                  first.viewport == frame.viewport
            else { return false }

            guard let latest = frame.region else {
                frames = [frame]
                return true
            }
            // Only pending patches can be superseded. Preserve the baseline
            // and every partial overlap; the renderer still needs those pixels.
            if latest.isContained(inWidth: frame.width, height: frame.height) {
                frames.removeAll { old in
                    guard let r = old.region else { return false }
                    return r.x >= latest.x && r.y >= latest.y &&
                        r.x + r.width <= latest.x + latest.width &&
                        r.y + r.height <= latest.y + latest.height
                }
            }
            if frames.count >= Self.maxPatches {
                // A current full snapshot includes pixels from every skipped patch,
                // including damage outside the newest update rectangle.
                guard let fresh = snapshot() else { return false }
                frames = [fresh]
            } else {
                frames.append(frame)
            }
            return true
        }
    }

    public func take() -> [RemoteFrame] {
        lock.withLock {
            consumed = true
            let result = frames
            frames = []
            return result
        }
    }
}

/// A client-side cursor bitmap received through the Cursor pseudo-encoding.
/// `bgraPixels` is tightly packed BGRA8888 with the cursor mask folded into
/// the alpha channel.
public struct RemoteCursorShape: Sendable, Equatable {
    public var hotspotX: Int
    public var hotspotY: Int
    public var width: Int
    public var height: Int
    public var bgraPixels: Data

    public init(hotspotX: Int, hotspotY: Int, width: Int, height: Int, bgraPixels: Data) {
        self.hotspotX = hotspotX
        self.hotspotY = hotspotY
        self.width = width
        self.height = height
        self.bgraPixels = bgraPixels
    }

    public var isEmpty: Bool { width <= 0 || height <= 0 || bgraPixels.isEmpty }
}

/// One remote item offered by an Apple drag-out (message `0x20`).
public struct RemoteFile: Sendable, Hashable {
    /// Original `file://` URL from the remote pasteboard.
    public var url: String
    /// Absolute POSIX path on the remote computer.
    public var path: String
    /// Last path component, suitable as a local file name.
    public var name: String

    public init(url: String, path: String, name: String) {
        self.url = url
        self.path = path
        self.name = name
    }
}

public enum RemoteTransferError: LocalizedError, Sendable {
    case unsupported
    case notConnected
    case missingDownloadedFile(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported:
            NSLocalizedString("This connection does not support file transfer.", comment: "Transfer error")
        case .notConnected:
            NSLocalizedString("The session is not connected.", comment: "Transfer error")
        case .missingDownloadedFile(let name):
            String(
                format: NSLocalizedString("The downloaded file “%@” is missing.", comment: "Transfer error"),
                name
            )
        }
    }
}

/// Crop of the framebuffer currently delivered to the canvas. `x`, `y`,
/// `width` and `height` are framebuffer pixels; the delivered texture is this
/// crop sampled by `scale` (`bufferWidth` × `bufferHeight`).
public struct RemoteViewport: Sendable, Equatable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var scale: Int
    public var bufferWidth: Int
    public var bufferHeight: Int
    public var framebufferWidth: Int
    public var framebufferHeight: Int

    public init(
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        scale: Int,
        bufferWidth: Int,
        bufferHeight: Int,
        framebufferWidth: Int,
        framebufferHeight: Int
    ) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.scale = scale
        self.bufferWidth = bufferWidth
        self.bufferHeight = bufferHeight
        self.framebufferWidth = framebufferWidth
        self.framebufferHeight = framebufferHeight
    }
}

public enum RemoteSessionEvent: Sendable {
    /// A transport lost its usable picture. This never changes the user's observe preference.
    case inputSuspended(Bool)
    case state(RemoteSessionState)
    case curtainModeSupport(Bool)
    case serverFeatures(appleRemote: Bool, fileUpload: Bool, fileDownload: Bool)
    case frameUpdateMode(FrameUpdateMode, liveAvailable: Bool)
    case framebufferSize(width: Int, height: Int)
    case desktopResizeSupport(Bool)
    case displays([RemoteDisplay])
    case frame(RemoteFrame)
    case frameBatch(RemoteFrameBatch)
    case cursor(RemoteCursorShape)
    case spiceMouseMode(absolute: Bool, canAbsolute: Bool, canRelative: Bool)
    case spiceAgent(clipboard: Bool, resize: Bool, upload: Bool)
    case spiceAudio(available: Bool, enabled: Bool)
    /// Pointer position reported by the server, normalized to 0...1.
    case pointerPosition(x: Double, y: Double)
    case clipboard(String)
    case clipboardRequest
    case bell
    /// Upload status for files dropped onto the remote screen. `name` is the
    /// remote file currently being received; `fraction` is 0...1 when known.
    case transferProgress(name: String?, fraction: Double?)
    /// One upload ended. An empty list indicates failure.
    case transferFinished(names: [String], destination: String)
    /// Download status for a file requested with `download(remotePath:)`.
    /// `total` is 0 when the server does not report a size.
    case downloadProgress(name: String?, received: Int64, total: Int64)
    /// The top-level items written by this download, empty on failure.
    case downloadComplete(items: [URL], error: String?)
    case failure(String)
}

// MARK: - Input

public enum PointerAction: Sendable {
    case move
    case down
    case up
}

public enum PointerButton: Int, Sendable {
    case left = 1
    case middle = 2
    case right = 3
}

/// Absolute coordinates are normalized to 0...1 of the remote framebuffer.
/// Relative coordinates carry normalized deltas and are used by trackpad mode.
public struct PointerEvent: Sendable {
    public var action: PointerAction
    public var button: PointerButton
    public var x: Double
    public var y: Double
    public var isRelative: Bool

    public init(action: PointerAction, button: PointerButton = .left, x: Double, y: Double, isRelative: Bool = false) {
        self.action = action
        self.button = button
        self.x = x
        self.y = y
        self.isRelative = isRelative
    }
}

public struct RemoteModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let control = RemoteModifiers(rawValue: 1 << 0)
    public static let option = RemoteModifiers(rawValue: 1 << 1)
    public static let command = RemoteModifiers(rawValue: 1 << 2)
    public static let shift = RemoteModifiers(rawValue: 1 << 3)

    public static let all: RemoteModifiers = [.control, .option, .command, .shift]

    public var shortLabel: String {
        var value = ""
        if contains(.control) { value += "⌃" }
        if contains(.option) { value += "⌥" }
        if contains(.command) { value += "⌘" }
        if contains(.shift) { value += "⇧" }
        return value
    }
}

public enum RemoteKey: Hashable, Sendable {
    case text(String)
    case escape
    case tab
    case returnKey
    case backspace
    case deleteForward
    case insert
    case arrowUp
    case arrowDown
    case arrowLeft
    case arrowRight
    case home
    case end
    case pageUp
    case pageDown
    case function(Int)
}

public struct RemoteKeyEvent: Sendable {
    public var key: RemoteKey
    public var modifiers: RemoteModifiers

    public init(key: RemoteKey, modifiers: RemoteModifiers = []) {
        self.key = key
        self.modifiers = modifiers
    }
}

// MARK: - Transport contracts (UniFFI integration seam)

/// The transport surface the UI depends on. A UniFFI-backed implementation only
/// needs to conform to this protocol and to `RemoteSessionService`; no shared
/// view or app target changes are required.
public struct FrameDiagnosticsSnapshot: Sendable {
    public let received: UInt64
    public let published: UInt64
    public let pendingTcpBytes: UInt64?
    public let receivedBytes: UInt64
    public let coalescedUpdates: UInt64
    public let livePauseCount: UInt64
    public let livePaused: Bool?
    public let recentPixelEncodings: [String]
    public init(received: UInt64, published: UInt64, pendingTcpBytes: UInt64?, receivedBytes: UInt64,
                coalescedUpdates: UInt64, livePauseCount: UInt64, livePaused: Bool?,
                recentPixelEncodings: [String]) {
        self.received = received
        self.published = published
        self.pendingTcpBytes = pendingTcpBytes
        self.receivedBytes = receivedBytes
        self.coalescedUpdates = coalescedUpdates
        self.livePauseCount = livePauseCount
        self.livePaused = livePaused
        self.recentPixelEncodings = recentPixelEncodings
    }
}

public protocol RemoteSessionProtocol: Sendable {
    func hpReportedKbps() async -> UInt16?
    func trafficBytes() async -> (UInt64, UInt64)?
    func setFrameDiagnosticsEnabled(_ enabled: Bool) async
    func frameDiagnostics() async -> FrameDiagnosticsSnapshot?
    var events: AsyncStream<RemoteSessionEvent> { get }
    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) async throws
    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?,
                 tunnel: TunnelConfiguration?) async throws
    func disconnect() async
    func setSpiceAudio(_ enabled: Bool) async throws
    func sendSpiceFile(_ file: URL) async throws
    func requestSpiceMouseMode(absolute: Bool) async
    func sendSpiceRelative(mask: UInt8, dx: Int32, dy: Int32, wheel: Int32) async
    func sendPointer(_ event: PointerEvent) async
    /// Sends wheel clicks at a normalized remote position. Positive Y scrolls
    /// the remote content down; positive X scrolls it right.
    func sendScroll(at point: CGPoint, stepsX: Int32, stepsY: Int32) async
    func sendModifier(_ modifier: RemoteModifiers, down: Bool) async
    func sendKey(_ event: RemoteKeyEvent) async
    func sendTyping(_ batch: RemoteTypingBatch) async
    func sendClipboard(_ text: String, automatic: Bool) async throws
    func setClipboardSharing(_ enabled: Bool) async throws
    /// True when a request was sent. Push-only sessions return false.
    func requestClipboard() async throws -> Bool
    func setObserveMode(_ observing: Bool) async
    /// Switches the host to one display, or shows every display when `id` is
    /// `nil`.
    func requestCurtainMode(_ enabled: Bool) async
    func setQuality(_ quality: ConnectionQuality) async throws
    func setFrameUpdatePolicy(_ policy: FrameUpdatePolicy) async throws -> FrameUpdateMode
    /// Temporarily stop requesting pictures without changing the saved update policy.
    func setFrameUpdatesPaused(_ paused: Bool) async throws
    /// Requests a complete framebuffer update, including when the desktop is idle.
    func requestRefresh() async throws
    func setDesktopSize(width: UInt16, height: UInt16) async throws -> Bool
    func selectDisplay(_ id: Int?) async throws
    /// Sets the visible crop in normalized framebuffer coordinates (0...1)
    /// and supplies the screen width for sampling. `nil` restores the full
    /// framebuffer. Frames carry their viewport together with their pixels.
    func setViewport(_ normalizedRect: CGRect?, screenPixelWidth: Int) async
    /// Sends local files to the remote desktop through Apple's drag-and-drop
    /// file transfer protocol. Progress and completion arrive as events.
    func uploadFiles(_ urls: [URL]) async
    /// Downloads a remote POSIX path to the local Downloads folder. Progress
    /// and completion arrive as events.
    func download(remotePath: String) async
    /// Asks the Apple server for its drag pasteboard (message 0x0E) and
    /// returns the remote files it currently offers. Empty when the server has
    /// no file drag in progress or the session is not an Apple session.
    func beginDragOut() async -> [RemoteFile]
    /// Downloads one remote file into `directory` and returns the local URL.
    /// Used by file promises, which write the item only when it is dropped.
    func download(remotePath: String, toDirectory directory: URL) async throws -> URL
}

public extension RemoteSessionProtocol {
    func sendModifier(_ modifier: RemoteModifiers, down: Bool) async {}
    func setSpiceAudio(_ enabled: Bool) async throws { throw RemoteTransferError.unsupported }
    func sendSpiceFile(_ file: URL) async throws { throw RemoteTransferError.unsupported }
    func requestSpiceMouseMode(absolute: Bool) async {}
    func sendSpiceRelative(mask: UInt8, dx: Int32, dy: Int32, wheel: Int32) async {}

    func sendTyping(_ batch: RemoteTypingBatch) async {
        await batch.perform { key in await self.sendKey(key) }
    }

    func hpReportedKbps() async -> UInt16? { nil }
    func trafficBytes() async -> (UInt64, UInt64)? { nil }
    func setFrameDiagnosticsEnabled(_ enabled: Bool) async {}
    func frameDiagnostics() async -> FrameDiagnosticsSnapshot? { nil }

    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?,
                 tunnel: TunnelConfiguration?) async throws {
        guard tunnel == nil, profile.tunnelID == nil else { throw TunnelFailure.unsupported }
        try await connect(profile: profile, password: password, macSessionChoice: macSessionChoice)
    }

    func connect(profile: ConnectionProfile) async throws {
        try await connect(profile: profile, password: nil, macSessionChoice: nil)
    }

    /// Transports without wheel support ignore the request.
    func sendScroll(at point: CGPoint, stepsX: Int32, stepsY: Int32) async {}
    func requestCurtainMode(_ enabled: Bool) async {}
    func setFrameUpdatesPaused(_ paused: Bool) async throws {
        throw RemoteTransferError.unsupported
    }
    func setFrameUpdatePolicy(_ policy: FrameUpdatePolicy) async throws -> FrameUpdateMode {
        throw RemoteSessionFailure(kind: .invalidInput, reason: "This session cannot change frame update mode.")
    }

    func setQuality(_ quality: ConnectionQuality) async throws {
        throw RemoteSessionFailure(kind: .invalidInput, reason: "This session cannot change picture quality.")
    }
    func setDesktopSize(width: UInt16, height: UInt16) async throws -> Bool { false }
    func requestRefresh() async throws {}
    /// Transports without viewport cropping ignore the request.
    func setViewport(_ normalizedRect: CGRect?, screenPixelWidth: Int) async {}
    /// Transports without file transfer support ignore the request.
    func uploadFiles(_ urls: [URL]) async {}
    /// Transports without file download support ignore the request.
    func download(remotePath: String) async {}
    /// Transports without drag-out support offer no files.
    func beginDragOut() async -> [RemoteFile] { [] }
    /// Transports without drag-out support cannot materialise remote files.
    func download(remotePath: String, toDirectory directory: URL) async throws -> URL {
        throw RemoteTransferError.unsupported
    }
}

public protocol RemoteSessionService: Sendable {
    var usesTemporarySpiceFile: Bool { get }
    @MainActor func makeSession() -> any RemoteSessionProtocol
}

public extension RemoteSessionService {
    var usesTemporarySpiceFile: Bool { false }
}
