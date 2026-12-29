import CoreGraphics
import Foundation
import ScrctlGuiCanvas
import ScrctlGuiCore
import ScrctlGuiUI
import os

/// The production transport: drives the Rust RFB engine through UniFFI.
private struct SessionSetupError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

private extension ScrctlGuiCore.SessionFailureKind {
    var remoteKind: RemoteFailureKind {
        switch self {
        case .unknown: .unknown
        case .network: .network
        case .connectionRefused: .connectionRefused
        case .missingUsername: .missingUsername
        case .missingPassword: .missingPassword
        case .authenticationFailed: .authenticationFailed
        case .unsupportedVersion: .unsupportedVersion
        case .unsupportedSecurityType: .unsupportedSecurityType
        case .`protocol`: .protocolViolation
        case .decode: .decode
        case .tunnel: .tunnel
        case .sshTunnel: .sshTunnel
        case .closed: .closed
        case .invalidInput: .invalidInput
        case .macSessionChoiceRequired: .macSessionChoiceRequired
        case .macCredentialsRequired: .macCredentialsRequired
        case .macGuestRequestFailed: .macGuestRequestFailed
        }
    }
}

public struct UniFfiSessionService: ScrctlGuiUI.RemoteSessionService {
    private let videoDecoding: @MainActor @Sendable () -> VideoDecoding

    private let viewer: SpiceFileRequest?

    public init(viewer: SpiceFileRequest? = nil, videoDecoding: @escaping @MainActor @Sendable () -> VideoDecoding = { .software }) {
        self.viewer = viewer
        self.videoDecoding = videoDecoding
    }

    public var usesTemporarySpiceFile: Bool { viewer != nil }

    @MainActor
    public func makeSession() -> any ScrctlGuiUI.RemoteSessionProtocol {
        UniFfiRemoteSession(downloadDirectory: nil, videoDecoding: videoDecoding(), viewer: viewer)
    }
}

private enum InputCommand: Sendable {
    case spiceMode(Bool)
    case spiceRelative(UInt8, Int32, Int32, Int32)
    case pointer(mask: UInt8, x: UInt16, y: UInt16)
    case scroll(x: UInt16, y: UInt16, stepsX: Int32, stepsY: Int32)
    case key(down: Bool, keysym: UInt32)
    case typing(RemoteTypingBatch)
}

/// A regular file described for the Apple drag-and-drop upload protocol.
private struct UploadFile: Sendable {
    let url: URL
    let name: String
    let size: UInt64
    let entry: ScrctlGuiCore.TransferEntry
}

public actor UniFfiRemoteSession: ScrctlGuiUI.RemoteSessionProtocol {
    public nonisolated let events: AsyncStream<ScrctlGuiUI.RemoteSessionEvent>

    private let continuation: AsyncStream<ScrctlGuiUI.RemoteSessionEvent>.Continuation
    private nonisolated let inputContinuation: AsyncStream<InputCommand>.Continuation
    private let inputStream: AsyncStream<InputCommand>

    private var session: ScrctlGuiCore.RemoteSession?
    private var dctFrameSource: AppleDctFrameSource?
    private var hasDecoderBaseline = false
    private var eventTask: Task<Void, Never>?
    private var pendingFrameBatch: RemoteFrameBatch?
    private var measuresPresentation = false
    private var presentationSequence: UInt64 = 0
    private var lastMeasuredFrame: UInt64?
    private var inputTask: Task<Void, Never>?
    private var closingInput = false

    private var width: UInt16 = 0
    private var height: UInt16 = 0
    private var selectedDisplayID: UInt32?
    private var subscribedCrop: CGRect?
    private var subscriptionWrite: Task<Void, Error>?
    private var changingDisplay = false
    private var remoteDisplays: [ScrctlGuiCore.DisplayScreen] = []
    // Frames delivered before the first viewport are sampled down so a 6K host
    // does not allocate a full-resolution texture per frame. Once a viewport is
    // active the renderer only holds the visible crop.
    private var displayScale: UInt16 = 1
    private var scaledWidth = 0
    private var scaledHeight = 0
    /// Crop retained in the render texture.
    private var viewport: ScrctlGuiUI.RemoteViewport?
    private var needsViewportBaseline = false
    private var lastFrameSequence: UInt64?
    #if DEBUG
    private var receivedDesktopLayout = false
    #endif
    private var cursor = CGPoint(x: 0.5, y: 0.5)
    private var buttonMask: UInt8 = 0
    private var observing = false
    private var isSpice = false
    private var spiceViewOnly = false
    private var spiceClipboard = false
    private var spiceResize = false
    private var spiceUpload = false
    private var spiceUploadID: UInt32 = 0
    private var sendingSpiceFile = false
    private var audioTask: Task<Void, Never>?
    private var playback: SpicePlayback?
    private var spiceLayoutAllowsResize = true
    private var spiceRegion: SpiceDisplayRegion?
    private var spiceCursorPosition: (x: UInt16, y: UInt16)?
    private var spiceCursorShape: RemoteCursorShape?
    private var spiceCursorOutside = false
    private var connecting: ScrctlGuiCore.ConnectionAttempt?
    private var finished = false
    private var sharedClipboard = true
    private let videoDecoding: VideoDecoding
    /// Callers waiting for the 0x20 drag info that answers a 0x0E drag-out.
    private var dragOutWaiters: [UInt32: CheckedContinuation<[ScrctlGuiUI.RemoteFile], Never>] = [:]
    private var dragOutTimeouts: [UInt32: Task<Void, Never>] = [:]
    /// File-promise downloads wait for the engine's DownloadComplete event.
    private var downloadWaiters: [UInt32: CheckedContinuation<URL, Error>] = [:]
    private var downloadNames: [UInt32: String] = [:]

    /// Files announced to the server, keyed by their transfer handle. The
    /// server answers a drag-in with `.uploadRequest(handle:path:)`.
    private var hpServices = false
    private var pendingUploads: [UInt32: [URL]] = [:]
    /// Last file name seen for an upload, so a bare ack can clear the UI.
    private var uploadFileNames: [UInt32: String] = [:]
    /// Local destination folder for each download, keyed by transfer handle.
    private var downloadRoots: [UInt32: String] = [:]

    private let logger = Logger(subsystem: "app.openscreens", category: "Session")
    private static let displayTargetWidth = 2560
    /// Conservative Metal 2D texture limit; keeps the simulator and every
    /// supported device inside `maxTextureDimension2D`.
    private static let maxTextureDimension = 8192
    private static let maxSamplingScale = 16
    private static let maxViewportPixels = 6_000_000
    private static let uploadChunkSize = 64 * 1024
    /// POSIX 0100644: a plain file owned by the uploading user.
    private static let uploadFileMode: UInt16 = 0o100644
    private static let epoch1904Offset: UInt64 = 2_082_844_800
    private static let transferProgressSubtype: UInt16 = 0x00C8
    private static let transferAckSubtype: UInt16 = 0x012C

    private let downloadDirectory: URL?

    public init(videoDecoding: VideoDecoding = .software) {
        self.init(downloadDirectory: nil, videoDecoding: videoDecoding)
    }

    private let viewer: SpiceFileRequest?

    init(downloadDirectory: URL?, videoDecoding: VideoDecoding = .software, viewer: SpiceFileRequest? = nil) {
        self.viewer = viewer
        self.downloadDirectory = downloadDirectory
        self.videoDecoding = videoDecoding
        let (stream, continuation) = AsyncStream.makeStream(
            of: ScrctlGuiUI.RemoteSessionEvent.self,
            bufferingPolicy: .unbounded
        )
        self.events = stream
        self.continuation = continuation

        let (input, inputContinuation) = AsyncStream.makeStream(of: InputCommand.self)
        self.inputStream = input
        self.inputContinuation = inputContinuation
    }

    public func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) async throws {
        try await connect(profile: profile, password: password, macSessionChoice: macSessionChoice, tunnel: nil)
    }

    public func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?,
                        tunnel: TunnelConfiguration?) async throws {
        guard session == nil, connecting == nil, !finished else { return }
        try profile.validateTunnel(tunnel)
        guard profile.usesSpice || profile.usesVNC else {
            throw ScrctlGuiUI.RemoteSessionFailure(kind: .invalidInput, reason: "")
        }
        dctFrameSource = nil
        hasDecoderBaseline = false
        observing = profile.controls.startInObserveMode
        sharedClipboard = profile.controls.sharedClipboard
        cursor = CGPoint(x: 0.5, y: 0.5)
        buttonMask = 0
        viewport = nil
        needsViewportBaseline = false
        pendingFrameBatch = nil
        continuation.yield(.state(.connecting))

        if profile.usesSpice {
            try await connectSpice(profile: profile, ticket: password, tunnel: tunnel)
            return
        }

        var profile = profile
        var tunnelSecret: String?
        switch tunnel {
        case .ssh(let ssh, let secret):
            profile.ssh = ssh
            tunnelSecret = secret
        case .wireGuard(let text): profile.wireGuardConfig = text
        case .openVPN(let text): profile.openVpnConfig = text
        case nil: break
        }
        profile.tunnelID = nil

        let sessionPassword: String?
        if macSessionChoice == .guest {
            sessionPassword = nil
        } else if let password {
            sessionPassword = password
        } else if profile.authentication == .none {
            sessionPassword = nil
        } else {
            sessionPassword = OpenScreensCredentials.password(for: profile.id) ?? debugPassword()
        }
        let username = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)

        var sshHost: String?
        var sshPort: UInt16?
        var sshUsername: String?
        var sshAuth: ScrctlGuiCore.SshAuthConfig?
        var sshFingerprint: String?
        if let ssh = profile.ssh, ssh.enabled {
            let sshUser = ssh.username.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sshUser.isEmpty else {
                throw SessionSetupError(
                    NSLocalizedString("SSH user name is required.", comment: "Session setup error")
                )
            }
            let sshHostValue = ssh.host.trimmingCharacters(in: .whitespacesAndNewlines)
            sshHost = sshHostValue.isEmpty ? profile.trimmedHost : sshHostValue
            sshPort = UInt16(clamping: ssh.port)
            sshUsername = sshUser
            let kind = ssh.authMethod == .password ? "ssh-password" : "ssh-passphrase"
            let secret = tunnelSecret ?? OpenScreensCredentials.secret(kind: kind, for: profile.id) ?? ""
            sshAuth = try ssh.authentication(secret: secret)
            let fingerprint = ssh.hostKeyFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
            sshFingerprint = fingerprint.isEmpty ? nil : fingerprint
        }
        if profile.hasTunnelConflict {
            throw SessionSetupError(
                NSLocalizedString(
                    "SSH, WireGuard and OpenVPN are mutually exclusive. Choose one.",
                    comment: "Session setup error"
                )
            )
        }

        let config = ScrctlGuiCore.SessionConfig(
            host: profile.trimmedHost,
            port: UInt16(clamping: profile.port),
            username: username.isEmpty ? nil : username,
            password: (sessionPassword?.isEmpty == false) ? sessionPassword : nil,
            shared: true,
            localCursor: true,
            quality: profile.initialQuality.jpegLevel,
            frameIntervalMs: 16,
            wireguardConfig: profile.wireGuardConfig,
            wireguardDnsFallback: tunnel == nil,
            openvpnConfig: profile.openVpnConfig,
            sshHost: sshHost,
            sshPort: sshPort,
            sshUsername: sshUsername,
            sshAuth: sshAuth,
            sshHostKeyFingerprint: sshFingerprint
        )

        let target: MacSessionTarget?
        if macSessionChoice == .guest {
            target = .guest
        } else if macSessionChoice == .personal {
            target = .personal
        } else if macSessionChoice == .share {
            target = .shared
        } else {
            target = nil
        }
        let frameUpdatePolicy = profile.initialFrameUpdatePolicy
        let frameUpdateMode = frameUpdatePolicy.initialMode
        let attempt = frameUpdatePolicy == .automatic
            ? ScrctlGuiCore.ConnectionAttempt.withAutomaticFrameUpdates()
            : ScrctlGuiCore.ConnectionAttempt.withFrameUpdates(onDemand: frameUpdateMode == .onDemand)
        connecting = attempt
        defer { connecting = nil }
        do {
            let session = try await withTaskCancellationHandler {
                try await attempt.connect(config: config, target: target)
            } onCancel: {
                attempt.cancel()
            }
            guard !finished, !Task.isCancelled else { throw CancellationError() }
            if videoDecoding == .hardware {
                let source = AppleDctFrameSource()
                let token = source?.takeRegistrationToken() ?? 0
                if token != 0 {
                    if session.setDctBackend(token: token) {
                        dctFrameSource = source
                    } else {
                        AppleDctDecoding.discardHardware(token)
                        logger.notice("Metal Adaptive DCT backend could not be attached")
                    }
                } else {
                    logger.notice("Metal Adaptive DCT backend is unavailable")
                }
            }
            try await session.setClipboardSharing(enabled: sharedClipboard && !observing)
            guard !finished, !Task.isCancelled else { throw CancellationError() }
            self.session = session
            continuation.yield(.curtainModeSupport(session.supportsCurtainMode()))
            continuation.yield(.serverFeatures(
                appleRemote: session.isAppleRemote(),
                fileUpload: session.supportsFileUpload(),
                fileDownload: session.supportsFileDownload()
            ))
            continuation.yield(.frameUpdateMode(
                session.isAppleRemote() ? frameUpdateMode : .onDemand,
                liveAvailable: session.isAppleRemote()
            ))
            updateSize(session.size())
            pendingFrameBatch = nil
            continuation.yield(.framebufferSize(width: Int(width), height: Int(height)))
            pendingFrameBatch = nil
            continuation.yield(.state(.connected))
            startEventPump(session)
            startInputPump(session)
        } catch {
            if Task.isCancelled || finished { throw CancellationError() }
            logger.error("connect failed: \(error.localizedDescription, privacy: .public)")
            if case let ScrctlGuiCore.SessionFailure.Session(kind, reason) = error {
                throw RemoteSessionFailure(kind: kind.remoteKind, reason: reason)
            }
            throw error
        }
    }

    private func connectSpice(profile: ConnectionProfile, ticket: String?, tunnel: TunnelConfiguration?) async throws {
        // Validate again here, including profiles opened without visiting the editor.
        guard !profile.hasInlineTunnel else {
            throw SessionSetupError(NSLocalizedString(
                "Choose a shared tunnel for SPICE in the connection editor.",
                comment: "Legacy per-connection tunnel"
            ))
        }
        guard viewer == nil || tunnel == nil else {
            throw SessionSetupError(NSLocalizedString(
                "This protocol does not support the selected tunnel.",
                comment: "Unsupported SPICE tunnel"
            ))
        }
        guard let port = UInt16(exactly: profile.connectionPort), port > 0, !profile.trimmedHost.isEmpty else {
            throw SessionSetupError(NSLocalizedString("Check the SPICE hostname and TLS port.", comment: "SPICE address"))
        }
        guard profile.spiceCAIsValid else {
            throw SessionSetupError(NSLocalizedString("Check the CA certificate in Security.", comment: "SPICE CA"))
        }
        isSpice = true
        spiceViewOnly = observing
        sharedClipboard = viewer == nil && profile.controls.spiceSharedClipboard == true && !spiceViewOnly
        let attempt = ScrctlGuiCore.ConnectionAttempt()
        connecting = attempt
        defer { connecting = nil }
        do {
            let native = try await withTaskCancellationHandler {
                if profile.usesProxmox {
                    let viewOnly = spiceViewOnly
                    return try await connectProxmox(password: ticket, openConsole: { password in
                        try await ProxmoxSessions.shared.openConsole(profile: profile, password: password, tunnel: tunnel)
                    }, connect: { file in
                        try await attempt.connectSpiceFile(file: file, viewOnly: viewOnly)
                    })
                }
                if let viewer {
                    guard viewer.id == profile.id else { throw CancellationError() }
                    return try await attempt.connectSpiceFile(file: viewer.file, viewOnly: spiceViewOnly)
                }
                let ticket = ticket ?? OpenScreensCredentials.secret(
                    kind: OpenScreensCredentials.spiceTicketKind, for: profile.id
                ) ?? ""
                if let tunnel {
                    let route = try await tunnel.openRoute()
                    try Task.checkCancellation()
                    return try await attempt.connectSpiceVia(
                        route: route, host: profile.trimmedHost, port: port, ticket: ticket,
                        caPem: profile.normalizedSpiceCA, viewOnly: spiceViewOnly
                    )
                }
                return try await attempt.connectSpice(
                    host: profile.trimmedHost, port: port, ticket: ticket,
                    caPem: profile.normalizedSpiceCA, viewOnly: spiceViewOnly
                )
            } onCancel: {
                attempt.cancel()
            }
            guard !finished, !Task.isCancelled else {
                await native.disconnect()
                throw CancellationError()
            }
            do {
                try await native.setClipboardSharing(enabled: sharedClipboard)
                try Task.checkCancellation()
                guard !finished else { throw CancellationError() }
            } catch {
                await native.disconnect()
                throw error
            }
            session = native
            updateSize(native.size())
            if width > 0 && height > 0 {
                continuation.yield(.framebufferSize(width: Int(width), height: Int(height)))
            }
            continuation.yield(.state(.connected))
            continuation.yield(.spiceAudio(available: native.supportsSpiceAudio(), enabled: false))
            startEventPump(native)
            startInputPump(native)
        } catch {
            if Task.isCancelled || finished { throw CancellationError() }
            if case let ScrctlGuiCore.SessionFailure.Session(kind, reason) = error {
                throw RemoteSessionFailure(kind: kind.remoteKind, reason: reason)
            }
            throw error
        }
    }

    #if DEBUG && os(macOS)
    // Explicit live integration test. Age one real ticket without changing
    // the session deadline or logging any part of the viewer file.
    private static let expiryProbe = OSAllocatedUnfairLock(
        initialState: ProcessInfo.processInfo.arguments.contains("--test-pve-ticket-expiry")
    )
    private var awaitingProbeFrame = false
    #endif

    /// Only a rejected SPICE handshake can refresh a one-use PVE console ticket.
    /// API failures must reach the normal sign-in flow without replaying a password.
    func connectProxmox(
        password: String?,
        openConsole: @Sendable (String?) async throws -> SpiceViewerFile,
        connect: @Sendable (SpiceViewerFile) async throws -> ScrctlGuiCore.RemoteSession
    ) async throws -> ScrctlGuiCore.RemoteSession {
        for credential in [password, nil] {
            guard !finished, !Task.isCancelled else { throw CancellationError() }
            let file = try await openConsole(credential)
            #if DEBUG && os(macOS)
            if Self.expiryProbe.withLock({ armed in
                defer { armed = false }
                return armed
            }) {
                awaitingProbeFrame = true
                logger.notice("PVE expiry probe: first console issued, waiting 40 seconds")
                try await Task.sleep(for: .seconds(40))
            } else if awaitingProbeFrame {
                logger.notice("PVE expiry probe: replacement console issued")
            }
            #endif
            guard !finished, !Task.isCancelled else { throw CancellationError() }
            do {
                return try await connect(file)
            } catch ScrctlGuiCore.SessionFailure.Session(.authenticationFailed, _) {
                #if DEBUG && os(macOS)
                if awaitingProbeFrame { logger.notice("PVE expiry probe: console authentication rejected") }
                #endif
                continue
            }
        }
        throw SessionSetupError(NSLocalizedString(
            "The SPICE console ticket was rejected. Reconnect to request a new ticket.",
            comment: "PVE console authentication"
        ))
    }

    public func disconnect() async {
        closingInput = true
        stopPlayback()
        connecting?.cancel()
        let reason = NSLocalizedString("Connection closed", comment: "Session disconnect reason")
        guard let native = session else {
            finish(reason: reason)
            return
        }
        // Drain accepted button/key releases. If the peer has stopped reading,
        // close the native writer to unblock a send waiting for queue capacity.
        inputContinuation.finish()
        let drainDeadline = Task {
            try await Task.sleep(for: .seconds(1))
            await native.disconnect()
        }
        await inputTask?.value
        drainDeadline.cancel()
        // Stop observing transport events while the reader shuts down, then
        // discard incomplete downloads after the transport stops writing.
        eventTask?.cancel()
        await native.disconnect()
        finish(reason: reason)
    }

    public func requestSpiceMouseMode(absolute: Bool) async {
        guard isSpice, !observing else { return }
        inputContinuation.yield(.spiceMode(absolute))
    }

    public func sendSpiceRelative(mask: UInt8, dx: Int32, dy: Int32, wheel: Int32) async {
        guard isSpice, !observing else { return }
        inputContinuation.yield(.spiceRelative(mask, dx, dy, wheel))
    }

    public func sendPointer(_ event: PointerEvent) async {
        guard !observing, width > 0, height > 0 else { return }

        if event.isRelative {
            cursor.x += event.x
            cursor.y += event.y
        } else {
            cursor = CGPoint(x: event.x, y: event.y)
        }
        cursor.x = min(max(cursor.x, 0), 1)
        cursor.y = min(max(cursor.y, 0), 1)

        let bit = Self.bit(for: event.button)
        switch event.action {
        case .down:
            buttonMask |= bit
        case .up:
            buttonMask &= ~bit
        case .move:
            break
        }

        let (x, y) = spiceRegion?.point(cursor) ?? (
            UInt16(clamping: min(Int(cursor.x * Double(width)), Int(width) - 1)),
            UInt16(clamping: min(Int(cursor.y * Double(height)), Int(height) - 1))
        )
        if isSpice {
            spiceCursorPosition = (x, y)
            if spiceCursorOutside { publishSpiceCursorPosition() }
        }
        inputContinuation.yield(.pointer(mask: buttonMask, x: x, y: y))
    }

    public func sendScroll(at point: CGPoint, stepsX: Int32, stepsY: Int32) async {
        guard !observing, width > 0, height > 0, stepsX != 0 || stepsY != 0 else { return }
        let (x, y) = spiceRegion?.point(point) ?? (
            UInt16(clamping: min(Int(point.x * Double(width)), Int(width) - 1)),
            UInt16(clamping: min(Int(point.y * Double(height)), Int(height) - 1))
        )
        // Core preserves held buttons and translates horizontal SPICE scroll.
        if isSpice || buttonMask == 0 {
            inputContinuation.yield(.scroll(x: x, y: y, stepsX: stepsX, stepsY: stepsY))
        } else {
            // The plain wheel helper releases to mask zero. During a drag each
            // wheel pulse must instead restore all physically held buttons.
            for (steps, negative, positive): (Int32, UInt8, UInt8) in [(stepsY, 8, 16), (stepsX, 32, 64)] {
                for _ in 0..<min(steps.magnitude, 32) {
                    inputContinuation.yield(.pointer(mask: buttonMask | (steps < 0 ? negative : positive), x: x, y: y))
                    inputContinuation.yield(.pointer(mask: buttonMask, x: x, y: y))
                }
            }
        }
    }

    public func sendModifier(_ modifier: RemoteModifiers, down: Bool) async {
        guard !down || !observing else { return }
        for symbol in Keysym.modifiers(modifier) {
            inputContinuation.yield(.key(down: down, keysym: symbol))
        }
    }

    public func sendKey(_ event: RemoteKeyEvent) async {
        guard !observing else { return }
        let modifiers = Keysym.modifiers(event.modifiers)
        for keysym in modifiers {
            inputContinuation.yield(.key(down: true, keysym: keysym))
        }

        if case .text(let text) = event.key {
            for scalar in text.unicodeScalars {
                let keysym = Keysym.keysym(for: scalar)
                inputContinuation.yield(.key(down: true, keysym: keysym))
                inputContinuation.yield(.key(down: false, keysym: keysym))
            }
        } else if let keysym = Keysym.keysym(for: event.key) {
            inputContinuation.yield(.key(down: true, keysym: keysym))
            inputContinuation.yield(.key(down: false, keysym: keysym))
        }

        for keysym in modifiers.reversed() {
            inputContinuation.yield(.key(down: false, keysym: keysym))
        }
    }

    public func sendTyping(_ batch: RemoteTypingBatch) async {
        guard !observing, !finished, !closingInput, session != nil,
              case .enqueued = inputContinuation.yield(.typing(batch)) else {
            await batch.finish(false)
            return
        }
    }

    private func sendTypedKey(_ event: RemoteKeyEvent, to native: ScrctlGuiCore.RemoteSession) async throws {
        guard !observing, !finished, !closingInput, session === native,
              let symbol = Keysym.keysym(for: event.key) else { throw RemoteTransferError.notConnected }
        let modifiers = Keysym.modifiers(event.modifiers)
        for modifier in modifiers { try await native.sendKey(down: true, keysym: modifier) }
        try await native.sendKey(down: true, keysym: symbol)
        try await native.sendKey(down: false, keysym: symbol)
        for modifier in modifiers.reversed() { try await native.sendKey(down: false, keysym: modifier) }
    }

    public func setClipboardSharing(_ enabled: Bool) async throws {
        guard !isSpice || (viewer == nil && !spiceViewOnly) else {
            throw RemoteTransferError.unsupported
        }
        sharedClipboard = enabled
        try await session?.setClipboardSharing(enabled: enabled && !observing)
    }

    public func sendClipboard(_ text: String, automatic: Bool) async throws {
        guard !isSpice || (spiceClipboard && (!automatic || viewer == nil)) else {
            throw RemoteTransferError.unsupported
        }
        guard let session, !finished, !observing else { throw RemoteTransferError.notConnected }
        guard !automatic || sharedClipboard else { return }
        do {
            try await session.sendClipboard(text: text, automatic: automatic)
        } catch ScrctlGuiCore.SessionFailure.Session(let kind, let reason) {
            throw RemoteSessionFailure(kind: kind.remoteKind, reason: reason)
        }
    }

    public func requestClipboard() async throws -> Bool {
        guard !isSpice || (spiceClipboard && !observing) else { throw RemoteTransferError.unsupported }
        guard let session, !finished else { throw RemoteTransferError.notConnected }
        return try await session.requestClipboard()
    }

    public func setObserveMode(_ observing: Bool) async {
        self.observing = observing || spiceViewOnly
        try? await session?.setClipboardSharing(enabled: sharedClipboard && !self.observing)
    }

    public func setFrameUpdatePolicy(_ policy: FrameUpdatePolicy) async throws -> FrameUpdateMode {
        guard !isSpice else { throw RemoteTransferError.unsupported }
        guard let session, !finished else { throw RemoteTransferError.notConnected }
        let mode = policy.initialMode
        if policy == .automatic {
            try await session.setAutomaticFrameUpdates()
        } else {
            try await session.setOnDemandUpdates(enabled: mode == .onDemand)
        }
        guard self.session === session, !finished else { throw RemoteTransferError.notConnected }
        return mode
    }

    public func setFrameDiagnosticsEnabled(_ enabled: Bool) async {
        guard !isSpice else { return }
        measuresPresentation = enabled
        lastMeasuredFrame = nil
        session?.setFrameDiagnosticsEnabled(enabled: enabled)
    }

    public func trafficBytes() async -> (UInt64, UInt64)? {
        guard let totals = session?.trafficTotals() else { return nil }
        return (totals.received, totals.sent)
    }

    public func frameDiagnostics() async -> FrameDiagnosticsSnapshot? {
        guard !isSpice else { return nil }
        return session?.frameDiagnostics().map {
            FrameDiagnosticsSnapshot(received: $0.receivedUpdates, published: $0.publishedUpdates,
                                     pendingTcpBytes: $0.pendingTcpBytes, receivedBytes: $0.receivedBytes,
                                     coalescedUpdates: $0.coalescedUpdates,
                                     livePauseCount: $0.livePauseCount, livePaused: $0.livePaused,
                                     recentPixelEncodings: $0.recentPixelEncodings)
        }
    }

    public func setQuality(_ quality: ConnectionQuality) async throws {
        guard !isSpice else { throw RemoteTransferError.unsupported }
        guard let session else { throw RemoteSessionFailure(kind: .closed, reason: "The session is closed.") }
        try await session.setQuality(level: quality.jpegLevel)
    }

    public func requestCurtainMode(_ enabled: Bool) async {
        guard !isSpice else { return }
        guard let session, !observing, !finished else { return }
        do {
            try await session.requestCurtainMode(enabled: enabled)
        } catch {
            continuation.yield(.failure(error.localizedDescription))
        }
    }

    public func setDesktopSize(width: UInt16, height: UInt16) async throws -> Bool {
        guard let session, !finished, !observing else { throw CancellationError() }
        guard !isSpice || canResizeSpiceDesktop(session) else { throw RemoteTransferError.unsupported }
        return try await session.setDesktopSize(width: width, height: height)
    }

    private func canResizeSpiceDesktop(_ session: ScrctlGuiCore.RemoteSession) -> Bool {
        spiceResize && spiceLayoutAllowsResize && session.supportsDesktopResize()
    }

    private func publishDesktopSupport(_ session: ScrctlGuiCore.RemoteSession) {
        if isSpice {
            continuation.yield(.spiceAgent(
                clipboard: spiceClipboard, resize: canResizeSpiceDesktop(session), upload: spiceUpload
            ))
        } else {
            continuation.yield(.desktopResizeSupport(session.supportsDesktopResize()))
        }
    }

    public func selectDisplay(_ id: Int?) async throws {
        guard let session, !finished else { throw CancellationError() }
        let displayID = id.flatMap { UInt32(exactly: $0) }
        guard id == nil || displayID != nil else {
            throw SessionSetupError(NSLocalizedString("Invalid display ID.", comment: "Display switch error"))
        }
        if isSpice {
            let region = spiceDisplayRegion(for: displayID)
            guard displayID == nil || region != nil else { throw RemoteTransferError.unsupported }
            selectedDisplayID = displayID
            applySpiceDisplay(region, session: session)
            return
        }
        lastFrameSequence = nil
        changingDisplay = true
        defer { changingDisplay = false }
        _ = await subscriptionWrite?.result
        try await session.selectDisplay(displayId: displayID)
        selectedDisplayID = displayID
        try await refreshDisplaySubscription(session)
    }

    private func spiceDisplayRegion(for id: UInt32?) -> SpiceDisplayRegion? {
        guard let screen = remoteDisplays.first(where: { $0.id == id }),
              Int(screen.width) <= Self.maxTextureDimension, Int(screen.height) <= Self.maxTextureDimension
        else { return nil }
        return SpiceDisplayRegion(screen, surfaceWidth: width, surfaceHeight: height)
    }

    private func applySpiceDisplay(_ region: SpiceDisplayRegion?, session: ScrctlGuiCore.RemoteSession) {
        spiceRegion = region
        viewport = nil
        pendingFrameBatch = nil
        needsViewportBaseline = false
        let rect = region?.bounds ?? ScrctlGuiCore.Rect(x: 0, y: 0, width: width, height: height)
        continuation.yield(.framebufferSize(width: Int(rect.width), height: Int(rect.height)))
        publishSpiceCursorPosition()
        // Selecting a monitor on an idle desktop must not wait for new damage.
        guard let sequence = lastFrameSequence else { return }
        let scale: UInt16 = region == nil ? displayScale : 1
        guard let pixels = session.framePixels(rect: rect, scale: scale) else {
            lastFrameSequence = nil
            return
        }
        queueFrame(RemoteFrame(width: region == nil ? scaledWidth : Int(rect.width),
                               height: region == nil ? scaledHeight : Int(rect.height),
                               data: pixels, sequence: sequence), session: session)
    }

    private func refreshDisplaySubscription(_ session: ScrctlGuiCore.RemoteSession) async throws {
        try await writeSubscription(nil, session: session)
    }

    private func writeSubscription(_ crop: CGRect?, session: ScrctlGuiCore.RemoteSession) async throws {
        let display = remoteDisplays.first { $0.id == selectedDisplayID }
        let previous = subscriptionWrite
        let write = Task {
            // Actor methods can reenter while UniFFI is awaiting the writer.
            // Preserve wire order across display layout and pan events.
            _ = await previous?.result
            try await session.setViewport(
                x: UInt16(crop?.minX ?? 0), y: UInt16(crop?.minY ?? 0),
                width: crop.map { UInt16($0.width) } ?? display?.width ?? 0,
                height: crop.map { UInt16($0.height) } ?? display?.height ?? 0
            )
        }
        subscriptionWrite = write
        subscribedCrop = crop
        defer {
            if subscriptionWrite == write { subscriptionWrite = nil }
        }
        do {
            try await write.value
        } catch {
            if subscriptionWrite == write { subscribedCrop = nil }
            throw error
        }
    }

    public func setFrameUpdatesPaused(_ paused: Bool) async throws {
        guard !isSpice else { throw RemoteTransferError.unsupported }
        guard let session, !finished else { throw RemoteTransferError.notConnected }
        // Core serializes viewport changes with the pause. Do not chain this
        // call into subscriptionWrite: the event reader may itself need to
        // update the viewport while Core is draining outstanding frames.
        try await session.setFrameUpdatesPaused(paused: paused)
        guard self.session === session, !finished else { throw RemoteTransferError.notConnected }
    }

    public func requestRefresh() async throws {
        guard !isSpice else { throw RemoteTransferError.unsupported }
        guard let session, !finished else { throw CancellationError() }
        _ = await subscriptionWrite?.result
        try await session.requestRefresh()
    }

    /// Keep local sampling independent from the region requested on the wire.
    public func setViewport(_ normalizedRect: CGRect?, screenPixelWidth: Int) async {
        guard spiceRegion == nil, let session, !finished, width > 0, height > 0 else { return }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let fraction = (normalizedRect ?? unit).intersection(unit)
        guard fraction.width > 0, fraction.height > 0 else { return }

        let fullWidth = Int(width)
        let fullHeight = Int(height)
        let visible = CGRect(
            x: fraction.minX * CGFloat(fullWidth),
            y: fraction.minY * CGFloat(fullHeight),
            width: fraction.width * CGFloat(fullWidth),
            height: fraction.height * CGFloat(fullHeight)
        ).integral.intersection(CGRect(x: 0, y: 0, width: fullWidth, height: fullHeight))
        guard visible.width >= 1, visible.height >= 1 else { return }

        updateLocalViewport(visible, screenPixelWidth: screenPixelWidth, session: session)
        guard !isSpice, session.isAppleRemote(), !changingDisplay else { return }
        let display = remoteDisplays.first { $0.id == selectedDisplayID }
        let bounds = CGRect(
            x: 0, y: 0, width: Int(min(width, display?.width ?? width)),
            height: Int(min(height, display?.height ?? height))
        )
        let region = ViewportSubscription.region(
            visible: visible, display: bounds, previous: subscribedCrop ?? bounds
        )
        let crop = region == bounds ? nil : region
        guard crop != subscribedCrop else { return }
        do {
            try await writeSubscription(crop, session: session)
        } catch {
            logger.warning("viewport subscription failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func updateLocalViewport(
        _ visible: CGRect, screenPixelWidth: Int, session: ScrctlGuiCore.RemoteSession
    ) {
        let fullWidth = Int(width)
        let fullHeight = Int(height)
        // Keep a little slack around the visible area for panning.
        let margin = max(64, Int(visible.width) / 12)
        let expandedLeft = max(0, Int(visible.minX) - margin)
        let expandedTop = max(0, Int(visible.minY) - margin)
        let expandedRight = min(fullWidth, Int(visible.maxX) + margin)
        let expandedBottom = min(fullHeight, Int(visible.maxY) + margin)
        guard expandedRight > expandedLeft, expandedBottom > expandedTop else { return }

        var scale = max(1, Int(visible.width) / max(1, screenPixelWidth))
        scale = max(
            scale,
            (fullWidth + Self.maxTextureDimension - 1) / Self.maxTextureDimension,
            (fullHeight + Self.maxTextureDimension - 1) / Self.maxTextureDimension
        )
        scale = min(Self.maxSamplingScale, scale)
        func bufferPixels(_ divisor: Int) -> Int {
            let w = (expandedRight - expandedLeft + divisor - 1) / divisor
            let h = (expandedBottom - expandedTop + divisor - 1) / divisor
            return w * h
        }
        while scale < Self.maxSamplingScale && bufferPixels(scale) > Self.maxViewportPixels {
            scale += 1
        }

        // Align outward to the sampling grid so server rects map to the crop
        // without gaps.
        let alignedLeft = (expandedLeft / scale) * scale
        let alignedTop = (expandedTop / scale) * scale
        let alignedRight = min(fullWidth, ((expandedRight + scale - 1) / scale) * scale)
        let alignedBottom = min(fullHeight, ((expandedBottom + scale - 1) / scale) * scale)
        let alignedWidth = alignedRight - alignedLeft
        let alignedHeight = alignedBottom - alignedTop
        guard alignedWidth > 0, alignedHeight > 0 else { return }

        let next = ScrctlGuiUI.RemoteViewport(
            x: alignedLeft,
            y: alignedTop,
            width: alignedWidth,
            height: alignedHeight,
            scale: scale,
            bufferWidth: (alignedWidth + scale - 1) / scale,
            bufferHeight: (alignedHeight + scale - 1) / scale,
            framebufferWidth: fullWidth,
            framebufferHeight: fullHeight
        )
        if let viewport, viewport.scale == scale,
           viewport.framebufferWidth == fullWidth, viewport.framebufferHeight == fullHeight,
           viewport.width * 4 <= alignedWidth * 5, viewport.height * 4 <= alignedHeight * 5,
           CGRect(x: viewport.x, y: viewport.y, width: viewport.width, height: viewport.height).contains(visible) {
            return
        }
        viewport = next
        needsViewportBaseline = true
        logger.info(
            "viewport \(next.x),\(next.y) \(next.width)x\(next.height) sampling 1/\(next.scale)"
        )

        if let sequence = lastFrameSequence {
            publishViewportBaseline(next, sequence: sequence, session: session)
        }
    }

    /// A leased desktop and subsequent patches use the decoder's 1:1 pixel grid.
    private var decoderViewport: ScrctlGuiUI.RemoteViewport? {
        guard var frameViewport = viewport else { return nil }
        frameViewport.scale = 1
        frameViewport.bufferWidth = Int(width)
        frameViewport.bufferHeight = Int(height)
        return frameViewport
    }

    private func queueDecoderBaselinePatches(
        _ rects: [ScrctlGuiCore.Rect], sequence: UInt64, session: ScrctlGuiCore.RemoteSession
    ) -> Bool {
        // A sampled full upload is cheaper than expanding a large update to 1:1.
        let fullUploadPixels = viewport.map { $0.bufferWidth * $0.bufferHeight } ?? scaledWidth * scaledHeight
        var patchPixels = 0
        for rect in rects {
            guard Int(rect.x) + Int(rect.width) <= Int(width),
                  Int(rect.y) + Int(rect.height) <= Int(height) else { return false }
            patchPixels += Int(rect.width) * Int(rect.height)
            if patchPixels >= fullUploadPixels { return false }
        }
        let frameViewport = decoderViewport
        for rect in rects where rect.width > 0 && rect.height > 0 {
            guard let pixels = session.framePixels(rect: rect, scale: 1) else { return false }
            let region = RemoteRegion(x: Int(rect.x), y: Int(rect.y), width: Int(rect.width), height: Int(rect.height))
            queueFrame(RemoteFrame(width: Int(width), height: Int(height), region: region,
                                   data: pixels, sequence: sequence, viewport: frameViewport), session: session)
        }
        return true
    }

    private func publishViewportBaseline(
        _ viewport: ScrctlGuiUI.RemoteViewport,
        sequence: UInt64,
        session: ScrctlGuiCore.RemoteSession
    ) {
        guard let data = session.framePixels(
            rect: ScrctlGuiCore.Rect(
                x: UInt16(viewport.x), y: UInt16(viewport.y),
                width: UInt16(viewport.width), height: UInt16(viewport.height)
            ),
            scale: UInt16(viewport.scale)
        ) else { return }

        needsViewportBaseline = false
        hasDecoderBaseline = false
        queueFrame(RemoteFrame(
            width: viewport.bufferWidth, height: viewport.bufferHeight,
            data: data, sequence: sequence, viewport: viewport
        ), session: session)
    }

    private func queueFrame(_ update: RemoteFrame, session: ScrctlGuiCore.RemoteSession) {
        var frame = update
        if measuresPresentation, let sequence = frame.sequence {
            if sequence != lastMeasuredFrame {
                presentationSequence += 1
                lastMeasuredFrame = sequence
            }
            frame.presentationSequence = presentationSequence
        }
        if pendingFrameBatch?.append(frame, snapshot: {
            let viewport = frame.viewport
            let rect = spiceRegion?.bounds ?? ScrctlGuiCore.Rect(
                x: UInt16(viewport?.x ?? 0),
                y: UInt16(viewport?.y ?? 0),
                width: UInt16(viewport?.width ?? Int(width)),
                height: UInt16(viewport?.height ?? Int(height))
            )
            let scale = viewport.map { UInt16($0.scale) } ?? (hasDecoderBaseline || spiceRegion != nil ? 1 : displayScale)
            guard let data = session.framePixels(rect: rect, scale: scale)
            else { return nil }
            var snapshot = frame
            snapshot.region = nil
            snapshot.data = data
            return snapshot
        }) == true { return }

        let batch = RemoteFrameBatch(frame)
        pendingFrameBatch = batch
        continuation.yield(.frameBatch(batch))
    }

    // MARK: - SPICE guest services

    public func setSpiceAudio(_ enabled: Bool) async throws {
        guard isSpice, let session, !finished, !closingInput, session.supportsSpiceAudio() else {
            throw RemoteTransferError.unsupported
        }
        stopPlayback()
        try await session.enableSpiceAudio(enabled: enabled)
        guard !finished, !closingInput else { throw CancellationError() }
        continuation.yield(.spiceAudio(available: true, enabled: enabled))
        guard enabled else { return }
        playback = SpicePlayback()
        audioTask = Task { [weak self] in
            while !Task.isCancelled, let packet = await session.nextSpiceAudio() {
                guard !Task.isCancelled, let self else { return }
                do {
                    try await self.playAudio(packet)
                } catch {
                    break
                }
            }
            if !Task.isCancelled { await self?.playbackFailed(session) }
        }
    }

    private func playAudio(_ packet: ScrctlGuiCore.SpiceAudioPacket) throws {
        guard !Task.isCancelled else { return }
        try playback?.play(packet.pcm, rate: Int(packet.sampleRate), channels: Int(packet.channels))
    }

    private func stopPlayback() {
        audioTask?.cancel()
        audioTask = nil
        playback?.stop()
        playback = nil
    }

    private func playbackFailed(_ session: ScrctlGuiCore.RemoteSession) async {
        guard !Task.isCancelled, !finished, !closingInput else { return }
        audioTask = nil
        stopPlayback()
        try? await session.enableSpiceAudio(enabled: false)
        guard !finished, !closingInput, playback == nil else { return }
        continuation.yield(.spiceAudio(available: session.supportsSpiceAudio(), enabled: false))
        continuation.yield(.failure(NSLocalizedString("SPICE audio playback stopped.", comment: "Playback failure")))
    }

    public func sendSpiceFile(_ file: URL) async throws {
        guard isSpice, spiceUpload, !observing, !sendingSpiceFile, !finished, !closingInput, let session else {
            throw RemoteTransferError.unsupported
        }
        spiceUploadID = spiceUploadID == .max ? 1 : spiceUploadID + 1
        sendingSpiceFile = true
        defer { sendingSpiceFile = false }
        let events = continuation
        try await SpiceUpload.send(file, id: spiceUploadID, to: session) { fraction in
            events.yield(.transferProgress(name: nil, fraction: fraction))
        }
    }

    // MARK: - File upload

    /// Announces dropped files to the server. The upload itself starts when
    /// the server answers with an `.uploadRequest` carrying the destination.
    public func uploadFiles(_ urls: [URL]) async {
        guard !isSpice else { return }
        guard let session, !observing, !finished else { return }
        let files = urls.filter(Self.isUploadable)
        guard !files.isEmpty else {
            continuation.yield(.failure(NSLocalizedString(
                "Only regular files can be sent to the remote computer.",
                comment: "Upload error"
            )))
            continuation.yield(.transferFinished(names: [], destination: ""))
            return
        }

        let handle = session.nextTransferHandle()
        pendingUploads[handle] = files
        uploadFileNames[handle] = files[0].lastPathComponent
        do {
            try await session.announceUpload(
                handle: handle,
                fileUrls: files.map(\.absoluteString)
            )
            if hpServices {
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    await self?.expireUpload(handle)
                }
            }
        } catch {
            pendingUploads[handle] = nil
            uploadFileNames[handle] = nil
            logger.error(
                "upload announce failed: \(error.localizedDescription, privacy: .public)"
            )
            continuation.yield(.failure(String(
                format: NSLocalizedString("Could not send files: %@", comment: "Upload error"),
                error.localizedDescription
            )))
            continuation.yield(.transferFinished(names: [], destination: ""))
        }
    }

    private func expireUpload(_ handle: UInt32) async {
        guard pendingUploads.removeValue(forKey: handle) != nil else { return }
        uploadFileNames[handle] = nil
        continuation.yield(.failure(NSLocalizedString(
            "The Mac did not accept the drop. Show the desktop and try again.", comment: "HP upload")))
        continuation.yield(.transferFinished(names: [], destination: ""))
        try? await session?.cancelTransfer(handle: handle)
    }

    private static func isUploadable(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else { return false }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile != false && values?.isSymbolicLink != true
    }

    /// Uploads one announcement's files through the handle the server picked.
    private func performUpload(
        handle: UInt32,
        destination: String,
        urls: [URL],
        session: ScrctlGuiCore.RemoteSession
    ) async {
        defer { uploadFileNames.removeValue(forKey: handle) }
        let files = urls.compactMap(Self.describeUpload)
        guard !files.isEmpty else {
            try? await session.cancelTransfer(handle: handle)
            continuation.yield(.failure(NSLocalizedString(
                "The dropped items could not be read.",
                comment: "Upload error"
            )))
            continuation.yield(.transferFinished(names: [], destination: ""))
            return
        }

        let totalBytes = files.reduce(UInt64(0)) { $0 + $1.size }
        var sentBytes: UInt64 = 0
        do {
            try await session.uploadDestination(handle: handle, folder: destination)
            try await session.uploadSummary(
                handle: handle,
                totalBytes: totalBytes,
                files: UInt32(files.count),
                directories: 0
            )

            for file in files {
                continuation.yield(.transferProgress(name: file.name, fraction: nil))
                try await session.uploadEntry(handle: handle, entry: file.entry)

                // iOS hands out security-scoped URLs; macOS grants dragged
                // files directly and this is a no-op returning false.
                let accessing = file.url.startAccessingSecurityScopedResource()
                defer {
                    if accessing { file.url.stopAccessingSecurityScopedResource() }
                }
                let source = try FileHandle(forReadingFrom: file.url)
                defer { try? source.close() }

                while let chunk = try source.read(upToCount: Self.uploadChunkSize),
                      !chunk.isEmpty {
                    try await session.uploadData(handle: handle, chunk: chunk)
                    sentBytes += UInt64(chunk.count)
                    if totalBytes > 0 {
                        continuation.yield(.transferProgress(
                            name: file.name,
                            fraction: min(1, Double(sentBytes) / Double(totalBytes))
                        ))
                    }
                }
            }

            try await session.uploadComplete(handle: handle)
            guard !finished else { return }
            logger.info(
                "uploaded \(files.count) file(s), \(sentBytes) bytes to \(destination, privacy: .public)"
            )
            continuation.yield(.transferFinished(names: files.map(\.name), destination: destination))
        } catch {
            logger.error("upload failed: \(error.localizedDescription, privacy: .public)")
            try? await session.cancelTransfer(handle: handle)
            continuation.yield(.failure(String(
                format: NSLocalizedString("File transfer failed: %@", comment: "Upload error"),
                error.localizedDescription
            )))
            continuation.yield(.transferFinished(names: [], destination: ""))
        }
    }

    private static func describeUpload(_ url: URL) -> UploadFile? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }

        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = (attributes?[.size] as? NSNumber)?.uint64Value
            ?? values?.fileSize.map({ UInt64($0) })
        else { return nil }

        let modified = attributes?[.modificationDate] as? Date ?? Date()
        let created = attributes?[.creationDate] as? Date ?? modified
        let name = url.lastPathComponent.isEmpty
            ? NSLocalizedString("file", comment: "Fallback file name")
            : url.lastPathComponent
        let stamp = appleTimestamp(modified)

        return UploadFile(
            url: url,
            name: name,
            size: size,
            entry: ScrctlGuiCore.TransferEntry(
                kind: .file,
                name: name,
                dataSize: size,
                resourceSize: 0,
                mode: uploadFileMode,
                nesting: 0,
                created: appleTimestamp(created),
                accessed: stamp,
                changed: stamp,
                modified: stamp,
                finderInfo: Data(count: 32),
                linkTarget: nil
            )
        )
    }

    /// Apple file transfer timestamps count seconds since 1904-01-01.
    private static func appleTimestamp(_ date: Date) -> UInt32 {
        let unix = UInt64(max(0, date.timeIntervalSince1970))
        return UInt32(truncatingIfNeeded: unix &+ epoch1904Offset)
    }

    // MARK: - File download

    /// Asks the server for a remote POSIX path and stores what it sends below
    /// the local Downloads directory (or Documents when that is unavailable).
    public func download(remotePath: String) async {
        guard !isSpice else { return }
        let path = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else {
            yieldDownloadFailure(NSLocalizedString("Enter a remote path to download.", comment: "Download error"))
            return
        }
        guard let session, !finished else {
            yieldDownloadFailure(NSLocalizedString("The session is not connected.", comment: "Download error"))
            return
        }
        guard let directory = downloadDirectory ?? downloadRootDirectory() else {
            yieldDownloadFailure(NSLocalizedString("No local folder is available for downloads.", comment: "Download error"))
            return
        }

        let handle = session.nextTransferHandle()
        // A fresh directory lets completion identify exactly what this request saved.
        let root = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            downloadRoots[handle] = root.path
            try await session.startDownload(handle: handle, path: path, root: root.path)
            logger.info(
                "download started handle=\(handle) path=\(path, privacy: .public) root=\(root.path, privacy: .public)"
            )
        } catch {
            if downloadRoots.removeValue(forKey: handle) != nil {
                try? FileManager.default.removeItem(at: root)
            }
            let message = error.localizedDescription
            logger.error("download failed: \(message, privacy: .public)")
            continuation.yield(.failure(String(
                format: NSLocalizedString("Could not download “%@”: %@", comment: "Download error"),
                path,
                message
            )))
            // Also closes the in-flight status in the UI.
            continuation.yield(.downloadComplete(items: [], error: message))
        }
    }

    // MARK: - Drag out

    /// Sends Apple message 0x0E and waits for the 0x20 drag info. The server
    /// answers with the file URLs on its current drag pasteboard.
    public func beginDragOut() async -> [ScrctlGuiUI.RemoteFile] {
        guard !isSpice else { return [] }
        guard let session, !finished else { return [] }
        do {
            let handle = try await session.beginDragOut(handle: nil)
            return await withCheckedContinuation { continuation in
                dragOutWaiters[handle] = continuation
                dragOutTimeouts[handle]?.cancel()
                dragOutTimeouts[handle] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    await self?.resolveDragOut(handle: handle, files: [])
                }
            }
        } catch {
            logger.error("drag-out start failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    private func resolveDragOut(handle: UInt32, files: [ScrctlGuiUI.RemoteFile]) {
        dragOutTimeouts.removeValue(forKey: handle)?.cancel()
        dragOutWaiters.removeValue(forKey: handle)?.resume(returning: files)
    }

    /// Downloads one remote drag item into a private temporary folder and
    /// returns the local item. File promises call this only after a drop.
    public func download(remotePath: String, toDirectory directory: URL) async throws -> URL {
        guard !isSpice else { throw RemoteTransferError.unsupported }
        guard let session, !finished else {
            throw RemoteTransferError.notConnected
        }
        let path = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else {
            throw RemoteTransferError.missingDownloadedFile(remotePath)
        }

        let handle = session.nextTransferHandle()
        let name = Self.fileName(inRemotePath: path)
        let root = directory.appendingPathComponent(
            ".openscreens-\(handle)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        downloadNames[handle] = name
        downloadRoots[handle] = root.path
        return try await withCheckedThrowingContinuation { continuation in
            downloadWaiters[handle] = continuation
            Task {
                do {
                    try await session.startDownload(handle: handle, path: path, root: root.path)
                } catch {
                    await self.failDownload(handle: handle, error: error)
                }
            }
        }
    }

    private static func fileName(inRemotePath path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let name = (trimmed as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    private func failDownload(handle: UInt32, error: Error) {
        guard let waiter = downloadWaiters.removeValue(forKey: handle) else { return }
        if let root = downloadRoots.removeValue(forKey: handle) {
            try? FileManager.default.removeItem(atPath: root)
        }
        downloadNames.removeValue(forKey: handle)
        waiter.resume(throwing: error)
    }

    /// Resolves a file-promise download from the engine's completion event.
    private func resolveDownload(handle: UInt32, error: String?) {
        guard let waiter = downloadWaiters.removeValue(forKey: handle) else { return }
        let rootPath = downloadRoots.removeValue(forKey: handle)
        let name = downloadNames.removeValue(forKey: handle)
        if let error {
            if let rootPath {
                try? FileManager.default.removeItem(atPath: rootPath)
            }
            waiter.resume(throwing: NSError(
                domain: "app.openscreens",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: error]
            ))
            return
        }
        guard let rootPath else {
            waiter.resume(throwing: RemoteTransferError.missingDownloadedFile(name ?? ""))
            return
        }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let expected = name.map { root.appendingPathComponent($0) }
        let local = expected.flatMap {
            FileManager.default.fileExists(atPath: $0.path) ? $0 : nil
        } ?? Self.firstItem(in: root)
        if let local {
            waiter.resume(returning: local)
        } else {
            waiter.resume(throwing: RemoteTransferError.missingDownloadedFile(name ?? ""))
        }
    }

    private static func firstItem(in directory: URL) -> URL? {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []
        return contents.first { !$0.lastPathComponent.hasPrefix(".") }
    }

    /// Reports a download that could not start and clears any UI progress.
    private func yieldDownloadFailure(_ message: String) {
        continuation.yield(.failure(message))
        continuation.yield(.downloadComplete(items: [], error: message))
    }

    private func downloadRootDirectory() -> URL? {
        let manager = FileManager.default
        #if os(iOS)
        // Files exposes the app's Documents directory under On My iPhone/iPad.
        return manager.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Downloads", isDirectory: true)
        #else
        return manager.urls(for: .downloadsDirectory, in: .userDomainMask).first?
            .appendingPathComponent("OpenScreens", isDirectory: true)
        #endif
    }

    private func handleFileTransfer(subtype: UInt16, handle: UInt32, payload: Data) {
        switch subtype {
        case Self.transferProgressSubtype:
            guard uploadFileNames[handle] != nil,
                  let progress = ScrctlGuiCore.parseTransferProgress(payload: payload)
            else { return }
            switch progress {
            case .ratio(let value):
                continuation.yield(.transferProgress(
                    name: uploadFileNames[handle],
                    fraction: min(max(value, 0), 1)
                ))
            case .name(let name):
                uploadFileNames[handle] = name
                continuation.yield(.transferProgress(name: name, fraction: nil))
            }
        case Self.transferAckSubtype:
            if let ack = ScrctlGuiCore.parseTransferAck(payload: payload), !ack.isEmpty {
                logger.info("file transfer ack: \(ack, privacy: .public)")
            }
        default:
            break
        }
    }

    /// Only the HP service receiver is consumed here. The HP player owns video and input.
    public func attachHPServices(_ native: ScrctlGuiCore.RemoteSession, observing: Bool) {
        guard session == nil, !finished else { return }
        self.observing = observing
        sharedClipboard = false
        hpServices = true
        session = native
        startEventPump(native)
    }

    public func observeHPServices(_ value: Bool) {
        observing = value
    }

    public func detachHPServices() {
        finish(reason: nil)
    }

    private func startEventPump(_ session: ScrctlGuiCore.RemoteSession) {
        eventTask = Task { [weak self] in
            while !Task.isCancelled, let event = await session.nextEvent() {
                guard !Task.isCancelled, let self else { return }
                await self.handle(event, session: session)
            }
            if !Task.isCancelled { await self?.finish(reason: nil) }
        }
    }

    private func handle(
        _ event: ScrctlGuiCore.SessionEvent,
        session: ScrctlGuiCore.RemoteSession
    ) async {
        switch event {
        case .connected(let width, let height, _):
            self.width = width
            self.height = height
            updateDisplayScale()
            pendingFrameBatch = nil
            continuation.yield(.framebufferSize(width: Int(width), height: Int(height)))
            pendingFrameBatch = nil
            continuation.yield(.state(.connected))

        case .frame(let sequence, let rects):
            #if DEBUG
            if CanvasPresentation.isEnabled, sequence == 1 {
                logger.info("Received first RFB pixel update with \(rects.count) damage rectangles")
            }
            #endif
            guard width > 0, height > 0, !rects.isEmpty else { return }
            #if DEBUG && os(macOS)
            if awaitingProbeFrame {
                awaitingProbeFrame = false
                logger.notice("PVE expiry probe: first nonempty frame received")
            }
            #endif
            let followsBaseline = lastFrameSequence.map { $0 &+ 1 == sequence } ?? false
            lastFrameSequence = sequence
            if let region = spiceRegion {
                if !followsBaseline {
                    applySpiceDisplay(region, session: session)
                } else {
                    for rect in rects {
                        guard let patch = region.clip(rect),
                              let pixels = session.framePixels(rect: patch.source, scale: 1) else { continue }
                        queueFrame(RemoteFrame(width: Int(region.bounds.width), height: Int(region.bounds.height),
                                               region: patch.target, data: pixels, sequence: sequence), session: session)
                    }
                }
                return
            }
            // The native publication describes the whole desktop, even when Core
            // reports several dirty regions. Cropped views keep their sampled path.
            let fullView = viewport.map {
                $0.x == 0 && $0.y == 0 && $0.width == Int(width) && $0.height == Int(height)
            } ?? true
            if fullView, Int(width) <= Self.maxTextureDimension, Int(height) <= Self.maxTextureDimension,
               let lease = dctFrameSource?.lease(sequence: sequence),
               lease.texture.width == Int(width), lease.texture.height == Int(height) {
                hasDecoderBaseline = true
                needsViewportBaseline = false
                var frame = RemoteFrame(texture: RemoteCanvasTexture(texture: lease.texture, lease: lease),
                                        sequence: sequence)
                frame.viewport = decoderViewport
                queueFrame(frame, session: session)
                return
            }
            if hasDecoderBaseline {
                if fullView, followsBaseline, !needsViewportBaseline,
                   queueDecoderBaselinePatches(rects, sequence: sequence, session: session) {
                    return
                }
                // Geometry changes and gaps need a fresh baseline.
                if let viewport {
                    publishViewportBaseline(viewport, sequence: sequence, session: session)
                } else if let pixels = session.framePixels(
                    rect: ScrctlGuiCore.Rect(x: 0, y: 0, width: width, height: height), scale: displayScale
                ) {
                    hasDecoderBaseline = false
                    queueFrame(RemoteFrame(width: scaledWidth, height: scaledHeight,
                                           data: pixels, sequence: sequence), session: session)
                }
                return
            }
            if let viewport {
                if needsViewportBaseline {
                    publishViewportBaseline(viewport, sequence: sequence, session: session)
                    return
                }
                let scale = viewport.scale
                for rect in rects where rect.width > 0 && rect.height > 0 {
                    let left = max(Int(rect.x), viewport.x)
                    let top = max(Int(rect.y), viewport.y)
                    let right = min(Int(rect.x) + Int(rect.width), viewport.x + viewport.width)
                    let bottom = min(Int(rect.y) + Int(rect.height), viewport.y + viewport.height)
                    guard right > left, bottom > top else { continue }

                    let destLeft = left / scale - viewport.x / scale
                    let destTop = top / scale - viewport.y / scale
                    let destRight = (right - 1) / scale - viewport.x / scale
                    let destBottom = (bottom - 1) / scale - viewport.y / scale
                    let destWidth = destRight - destLeft + 1
                    let destHeight = destBottom - destTop + 1
                    guard destWidth > 0, destHeight > 0 else { continue }

                    guard let data = session.framePixels(
                        rect: ScrctlGuiCore.Rect(
                            x: UInt16(left),
                            y: UInt16(top),
                            width: UInt16(right - left),
                            height: UInt16(bottom - top)
                        ),
                        scale: UInt16(scale)
                    ) else { continue }

                    let coversViewport = left <= viewport.x && top <= viewport.y
                        && right >= viewport.x + viewport.width
                        && bottom >= viewport.y + viewport.height
                    let region: RemoteRegion? = coversViewport ? nil : RemoteRegion(
                        x: destLeft,
                        y: destTop,
                        width: destWidth,
                        height: destHeight
                    )
                    queueFrame(RemoteFrame(
                        width: viewport.bufferWidth,
                        height: viewport.bufferHeight,
                        region: region,
                        data: data,
                        sequence: sequence,
                        viewport: viewport
                    ), session: session)
                }
                return
            }

            guard displayScale > 0 else { return }
            let scale = Int(displayScale)
            for rect in rects where rect.width > 0 && rect.height > 0 {
                guard let data = session.framePixels(rect: rect, scale: displayScale)
                else { continue }
                let coversFrame = rect.x == 0 && rect.y == 0
                    && Int(rect.width) == Int(width) && Int(rect.height) == Int(height)
                let region: RemoteRegion?
                if coversFrame {
                    region = nil
                } else {
                    let left = Int(rect.x) / scale
                    let top = Int(rect.y) / scale
                    let right = (Int(rect.x) + Int(rect.width) - 1) / scale
                    let bottom = (Int(rect.y) + Int(rect.height) - 1) / scale
                    region = RemoteRegion(
                        x: left,
                        y: top,
                        width: right - left + 1,
                        height: bottom - top + 1
                    )
                }
                queueFrame(RemoteFrame(
                    width: scaledWidth,
                    height: scaledHeight,
                    region: region,
                    data: data,
                    sequence: sequence
                ), session: session)
            }

        case .resized(let width, let height):
            publishDesktopSupport(session)
            lastFrameSequence = nil
            self.width = width
            self.height = height
            viewport = nil
            needsViewportBaseline = false
            updateDisplayScale()
            pendingFrameBatch = nil
            if isSpice, selectedDisplayID != nil {
                let region = spiceDisplayRegion(for: selectedDisplayID)
                if region == nil {
                    selectedDisplayID = nil
                    continuation.yield(.displays([]))
                }
                applySpiceDisplay(region, session: session)
                return
            }
            if subscribedCrop != nil {
                do {
                    try await refreshDisplaySubscription(session)
                } catch {
                    logger.warning("resize subscription failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            continuation.yield(.framebufferSize(width: Int(width), height: Int(height)))

        case .desktopLayout(let width, let height, let screens):
            // Before a layout the agent decides. Check the raw heads before canvas filtering.
            if isSpice { spiceLayoutAllowsResize = screens.count == 1 && screens.first?.id == 0 }
            publishDesktopSupport(session)
            #if DEBUG
            if CanvasPresentation.isEnabled, !receivedDesktopLayout {
                logger.info("Received first desktop layout: \(width)x\(height), \(screens.count) displays")
                receivedDesktopLayout = true
            }
            #endif
            let previousWidth = self.width
            let previousHeight = self.height
            let sizeChanged = previousWidth != width || previousHeight != height
            let previousDisplay = remoteDisplays.first { $0.id == selectedDisplayID }
            self.width = width
            self.height = height
            let layoutChanged = remoteDisplays != screens
            remoteDisplays = screens
            if isSpice {
                remoteDisplays = screens.filter {
                    Int($0.width) <= Self.maxTextureDimension && Int($0.height) <= Self.maxTextureDimension
                        && SpiceDisplayRegion($0, surfaceWidth: width, surfaceHeight: height) != nil
                }
            }
            let display = screens.first { $0.id == selectedDisplayID }
            if sizeChanged {
                lastFrameSequence = nil
                viewport = nil
                needsViewportBaseline = false
            }
            updateDisplayScale()
            pendingFrameBatch = nil
            if isSpice, selectedDisplayID != nil {
                let region = spiceDisplayRegion(for: selectedDisplayID)
                if region == nil { selectedDisplayID = nil }
                applySpiceDisplay(region, session: session)
            } else {
                continuation.yield(.framebufferSize(width: Int(width), height: Int(height)))
            }
            pendingFrameBatch = nil
            continuation.yield(.displays(remoteDisplays.map { screen in
                RemoteDisplay(
                    id: Int(screen.id),
                    name: String(
                        format: NSLocalizedString("Display %lld", comment: "Fallback display name with index"),
                        Int64(screen.id)
                    ),
                    width: Int(screen.width),
                    height: Int(screen.height),
                    origin: CGPoint(x: Int(screen.x), y: Int(screen.y))
                )
            }))
            if isSpice { return }
            let subscriptionExpanded = display.map {
                min($0.width, width) > min($0.width, previousWidth)
                    || min($0.height, height) > min($0.height, previousHeight)
            } ?? false
            if (subscribedCrop != nil && (sizeChanged || layoutChanged))
                || (selectedDisplayID != nil && (subscriptionExpanded || display != previousDisplay)) {
                // Restore a valid region before sampling the new layout.
                do {
                    try await refreshDisplaySubscription(session)
                } catch {
                    logger.warning("display subscription failed: \(error.localizedDescription, privacy: .public)")
                }
            }

        case .spiceAgent(let clipboard, let resize, let upload):
            guard isSpice else { return }
            spiceClipboard = clipboard
            spiceResize = resize
            spiceUpload = upload
            publishDesktopSupport(session)

        case .clipboard(let text):
            guard !isSpice || (spiceClipboard && !observing) else { return }
            continuation.yield(.clipboard(text))

        case .clipboardRequest:
            // SPICE responds from the text already offered by the user.
            guard !isSpice, sharedClipboard, !observing else { return }
            continuation.yield(.clipboardRequest)

        case .continuousUpdates(let live):
            guard !isSpice else { return }
            continuation.yield(.frameUpdateMode(live ? .live : .onDemand, liveAvailable: true))

        case .bell:
            continuation.yield(.bell)

        case .cursor(let hotspotX, let hotspotY, let width, let height, let pixels):
            let shape = scaledCursor(
                hotspotX: hotspotX,
                hotspotY: hotspotY,
                width: width,
                height: height,
                pixels: pixels
            )
            if isSpice {
                spiceCursorShape = shape
                if spiceCursorOutside { return }
            }
            continuation.yield(.cursor(shape))

        case .spiceMouseMode(let absolute, let canAbsolute, let canRelative):
            continuation.yield(.spiceMouseMode(absolute: absolute, canAbsolute: canAbsolute, canRelative: canRelative))
        case .pointerPosition(let x, let y):
            guard width > 0, height > 0 else { return }
            if isSpice {
                spiceCursorPosition = (x, y)
                publishSpiceCursorPosition()
                return
            }
            continuation.yield(.pointerPosition(
                x: Double(x) / Double(width),
                y: Double(y) / Double(height)
            ))

        case .uploadRequest(let handle, let path):
            guard let urls = pendingUploads.removeValue(forKey: handle) else { return }
            Task {
                await self.performUpload(
                    handle: handle,
                    destination: path,
                    urls: urls,
                    session: session
                )
            }

        case .dragOutInfo(let handle, let files):
            resolveDragOut(
                handle: handle,
                files: files.map {
                    ScrctlGuiUI.RemoteFile(url: $0.url, path: $0.path, name: $0.name)
                }
            )

        case .fileTransfer(let subtype, let handle, let payload):
            handleFileTransfer(subtype: subtype, handle: handle, payload: payload)

        case .downloadProgress(let handle, let name, let bytes, let total):
            guard downloadRoots[handle] != nil else { return }
            continuation.yield(.downloadProgress(
                name: name,
                received: Int64(clamping: bytes),
                total: Int64(clamping: total)
            ))

        case .downloadComplete(let handle, let files, let directories, let bytes, let error):
            // A file promise consumes the result directly instead of showing
            // the "saved to Downloads" completion alert.
            if downloadWaiters[handle] != nil {
                resolveDownload(handle: handle, error: error)
                return
            }
            guard let root = downloadRoots.removeValue(forKey: handle) else { return }
            if let error {
                try? FileManager.default.removeItem(atPath: root)
                logger.error("download \(handle) failed: \(error, privacy: .public)")
                continuation.yield(.failure(String(
                    format: NSLocalizedString("Download failed: %@", comment: "Download error"),
                    error
                )))
                continuation.yield(.downloadComplete(items: [], error: error))
            } else {
                logger.info(
                    "downloaded \(files) file(s), \(directories) folder(s), \(bytes) bytes to \(root, privacy: .public)"
                )
                do {
                    let directory = URL(fileURLWithPath: root, isDirectory: true)
                    let items = try FileManager.default.contentsOfDirectory(
                        at: directory,
                        includingPropertiesForKeys: nil
                    ).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    guard !items.isEmpty else {
                        try? FileManager.default.removeItem(at: directory)
                        yieldDownloadFailure(NSLocalizedString("No items were saved.", comment: "Download error"))
                        return
                    }
                    continuation.yield(.downloadComplete(items: items, error: nil))
                } catch {
                    yieldDownloadFailure(error.localizedDescription)
                }
            }

        case .disconnected(let kind, let reason):
            finish(reason: reason, kind: kind.remoteKind)
        }
    }

    private func startInputPump(_ session: ScrctlGuiCore.RemoteSession) {
        let stream = inputStream
        let usingSpice = isSpice
        inputTask = Task { [weak self] in
            for await command in stream {
                do {
                    switch command {
                    case .spiceMode(let absolute):
                        try await session.requestSpiceMouseMode(absolute: absolute)
                    case .spiceRelative(let mask, let dx, let dy, let wheel):
                        try await session.sendSpiceRelative(mask: mask, dx: dx, dy: dy, wheel: wheel)
                    case .pointer(let mask, let x, let y):
                        try await session.sendPointer(mask: mask, x: x, y: y)
                    case .scroll(let x, let y, let stepsX, let stepsY):
                        try await session.sendScroll(x: x, y: y, stepsX: stepsX, stepsY: stepsY)
                    case .key(let down, let keysym):
                        try await session.sendKey(down: down, keysym: keysym)
                    case .typing(let batch):
                        await batch.perform { [weak self] key in
                            guard let self else { throw RemoteTransferError.notConnected }
                            try await self.sendTypedKey(key, to: session)
                        }
                    }
                } catch {
                    // An unmapped keysym must not kill the pump or strand a
                    // modifier whose release is already queued.
                    if usingSpice,
                       case ScrctlGuiCore.SessionFailure.Session(.invalidInput, _) = error {
                        continue
                    }
                    return
                }
            }
        }
    }

    private func finish(reason: String?, kind: RemoteFailureKind = .unknown) {
        guard !finished else { return }
        finished = true
        stopPlayback()
        dctFrameSource = nil
        hasDecoderBaseline = false
        viewport = nil
        needsViewportBaseline = false
        pendingUploads.removeAll()
        uploadFileNames.removeAll()
        for root in downloadRoots.values {
            try? FileManager.default.removeItem(atPath: root)
        }
        downloadRoots.removeAll()
        for task in dragOutTimeouts.values {
            task.cancel()
        }
        dragOutTimeouts.removeAll()
        for (_, waiter) in dragOutWaiters {
            waiter.resume(returning: [])
        }
        dragOutWaiters.removeAll()
        for (_, waiter) in downloadWaiters {
            waiter.resume(throwing: RemoteTransferError.notConnected)
        }
        downloadWaiters.removeAll()
        downloadNames.removeAll()
        pendingFrameBatch = nil
        continuation.yield(.state(.disconnected(reason: reason, kind: kind)))
        continuation.finish()
        eventTask?.cancel()
        eventTask = nil
        inputTask?.cancel()
        inputTask = nil
        inputContinuation.finish()
        session = nil
    }

    private func updateSize(_ size: ScrctlGuiCore.SessionSize?) {
        guard let size else { return }
        width = size.width
        height = size.height
        updateDisplayScale()
    }

    private func updateDisplayScale() {
        guard width > 0, height > 0 else {
            displayScale = 1
            scaledWidth = 0
            scaledHeight = 0
            return
        }
        var scale = max(1, min(8, Int(width) / Self.displayTargetWidth))
        scale = max(
            scale,
            (Int(width) + Self.maxTextureDimension - 1) / Self.maxTextureDimension,
            (Int(height) + Self.maxTextureDimension - 1) / Self.maxTextureDimension
        )
        scale = min(Self.maxSamplingScale, scale)
        displayScale = UInt16(scale)
        scaledWidth = (Int(width) + scale - 1) / scale
        scaledHeight = (Int(height) + scale - 1) / scale
        logger.info(
            "display sampling 1/\(scale) (\(self.scaledWidth)x\(self.scaledHeight)) for \(self.width)x\(self.height)"
        )
    }

    private func publishSpiceCursorPosition() {
        guard let position = spiceCursorPosition, width > 0, height > 0 else { return }
        let point: CGPoint
        if let spiceRegion {
            guard let local = spiceRegion.cursor(x: position.x, y: position.y) else {
                if !spiceCursorOutside {
                    continuation.yield(.cursor(RemoteCursorShape(
                        hotspotX: 0, hotspotY: 0, width: 0, height: 0, bgraPixels: Data()
                    )))
                    spiceCursorOutside = true
                }
                return
            }
            point = local
        } else {
            point = CGPoint(x: CGFloat(position.x) / CGFloat(width), y: CGFloat(position.y) / CGFloat(height))
        }
        if spiceCursorOutside, let spiceCursorShape { continuation.yield(.cursor(spiceCursorShape)) }
        spiceCursorOutside = false
        continuation.yield(.pointerPosition(x: Double(point.x), y: Double(point.y)))
    }

    private func scaledCursor(
        hotspotX: UInt16,
        hotspotY: UInt16,
        width: UInt16,
        height: UInt16,
        pixels: Data
    ) -> RemoteCursorShape {
        #if os(macOS)
        let scale = isSpice ? 1 : Int(displayScale)
        #else
        // Mobile cursors are drawn at a fixed UI size, independent of framebuffer sampling.
        let scale = 1
        #endif
        let sourceWidth = Int(width)
        let sourceHeight = Int(height)
        guard scale > 1, sourceWidth > 0, sourceHeight > 0,
              pixels.count >= sourceWidth * sourceHeight * 4
        else {
            return RemoteCursorShape(
                hotspotX: Int(hotspotX),
                hotspotY: Int(hotspotY),
                width: sourceWidth,
                height: sourceHeight,
                bgraPixels: pixels
            )
        }

        let destWidth = (sourceWidth + scale - 1) / scale
        let destHeight = (sourceHeight + scale - 1) / scale
        let source = [UInt8](pixels)
        var output = [UInt8](repeating: 0, count: destWidth * destHeight * 4)
        for y in 0..<destHeight {
            let sourceY = y * scale
            guard sourceY < sourceHeight else { continue }
            for x in 0..<destWidth {
                let sourceX = x * scale
                guard sourceX < sourceWidth else { continue }
                let s = (sourceY * sourceWidth + sourceX) * 4
                let d = (y * destWidth + x) * 4
                output[d] = source[s]
                output[d + 1] = source[s + 1]
                output[d + 2] = source[s + 2]
                output[d + 3] = source[s + 3]
            }
        }
        return RemoteCursorShape(
            hotspotX: Int(hotspotX) / scale,
            hotspotY: Int(hotspotY) / scale,
            width: destWidth,
            height: destHeight,
            bgraPixels: Data(output)
        )
    }

    private static func bit(for button: PointerButton) -> UInt8 {
        switch button {
        case .left: 1 << 0
        case .middle: 1 << 1
        case .right: 1 << 2
        }
    }

    private func debugPassword() -> String? {
        #if DEBUG
        return ProcessInfo.processInfo.environment["OPENSCREENS_PASSWORD"]
        #else
        return nil
        #endif
    }
}
