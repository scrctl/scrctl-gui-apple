import CoreGraphics
import Foundation
#if os(iOS)
import Network
#endif
import Observation

/// Screen-edge pointer targets: the four hot corners and the Dock edge.
public enum RemoteHotCorner: String, CaseIterable, Identifiable, Sendable {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    case dock

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .topLeft: NSLocalizedString("Top Left", comment: "Hot corner")
        case .topRight: NSLocalizedString("Top Right", comment: "Hot corner")
        case .bottomLeft: NSLocalizedString("Bottom Left", comment: "Hot corner")
        case .bottomRight: NSLocalizedString("Bottom Right", comment: "Hot corner")
        case .dock: NSLocalizedString("Show Dock", comment: "Hot corner")
        }
    }

    public var systemImage: String {
        switch self {
        case .topLeft: "arrow.up.left"
        case .topRight: "arrow.up.right"
        case .bottomLeft: "arrow.down.left"
        case .bottomRight: "arrow.down.right"
        case .dock: "dock.rectangle"
        }
    }

    /// Normalized framebuffer position on the target edge. The transport
    /// clamps 1.0 to the last pixel column or row.
    public var normalizedPoint: CGPoint {
        switch self {
        case .topLeft: CGPoint(x: 0, y: 0)
        case .topRight: CGPoint(x: 1, y: 0)
        case .bottomLeft: CGPoint(x: 0, y: 1)
        case .bottomRight: CGPoint(x: 1, y: 1)
        case .dock: CGPoint(x: 0.5, y: 1)
        }
    }

    public static var corners: [RemoteHotCorner] {
        [.topLeft, .topRight, .bottomLeft, .bottomRight]
    }
}
import ScrctlGuiCanvas
import SwiftUI

/// Drives one remote session: transport lifecycle, frame uploads, pointer and
/// keyboard input, clipboard actions and reconnection.
@MainActor
@Observable
public final class SessionViewModel {
    public let profile: ConnectionProfile
    private var qualityOverride: ConnectionQuality?
    private var frameUpdatePolicyOverride: FrameUpdatePolicy?
    var showResolutionInput = false
    var resolutionWidth = ""
    var resolutionHeight = ""
    private(set) var supportsDesktopResize = false
    private(set) var followsWindowSize = false
    private(set) var resizingDesktop = false
    @ObservationIgnored private var resizeTask: Task<Void, Never>?
    @ObservationIgnored private var pendingWindowSize: CGSize?
    private(set) var frameUpdateMode: FrameUpdateMode?
    private(set) var liveUpdatesAvailable = false
    private(set) var changingFrameUpdatePolicy = false

    var frameUpdatePolicy: FrameUpdatePolicy {
        frameUpdatePolicyOverride ?? (store?.connection(id: profile.id) ?? profile).initialFrameUpdatePolicy
    }
    private(set) var changingQuality = false
    private(set) var isAppleRemote = false
    public private(set) var supportsFileUpload = false
    public private(set) var supportsFileDownload = false

    public var supportsFileTransfer: Bool { supportsFileUpload || supportsFileDownload }
    private(set) var supportsSpiceAudio = false
    private(set) var spiceAudioEnabled = false
    private(set) var changingSpiceAudio = false
    @ObservationIgnored private var spiceAudioTask: Task<Void, Never>?
    @ObservationIgnored private var spiceUploadTask: Task<Void, Never>?
    private(set) var spiceUploadContext = UUID()
    var sendingSpiceFile: Bool { profile.usesSpice && activeUploads > 0 }

    var quality: ConnectionQuality {
        qualityOverride ?? (store?.connection(id: profile.id) ?? profile).initialQuality
    }
    public let renderer: RemoteCanvasRenderer
    private(set) var sunshineBrowser: SunshineBrowser?

    func performSunshineAction(_ action: SunshineAction) {
        guard !recoveryTiming.enabled || sceneIsActive else { return }
        (session as? any SunshineSession)?.perform(action)
    }

    var nativeCanvas: (any NativeCanvasSession)? { session as? any NativeCanvasSession }
    var nativeService: (any NativeCanvasSessionService)? { service as? any NativeCanvasSessionService }

    public private(set) var state: RemoteSessionState = .idle {
        didSet {
            if !state.isConnected { cancelKeyboardTyping() }
            updateIdleTimer()
        }
    }
    public private(set) var displays: [RemoteDisplay] = []
    public private(set) var selectedDisplayID: Int?
    public var isSwitchingDisplay: Bool { displaySelectionTask != nil }
    /// Size of the server framebuffer; frames may be sampled down from this.
    public private(set) var serverSize: CGSize?
    public private(set) var frameSize: CGSize?
    /// Crop of the framebuffer currently delivered to the canvas.
    public private(set) var viewport: RemoteViewport?

    /// Full framebuffer size in pixels, independent of the delivered crop.
    public var framebufferSize: CGSize? {
        if let viewport {
            return CGSize(width: viewport.framebufferWidth, height: viewport.framebufferHeight)
        }
        return frameSize ?? serverSize
    }

    public var cursorMode: CursorMode
    public private(set) var sharedClipboard: Bool
    private var spiceClipboard = false
    private var spiceResize = false
    private(set) var spiceLayoutAllowsResize = true
    var clipboardAvailable: Bool {
        if profile.usesSunshine { return false }
        if profile.usesMacHighPerformance {
            return state.isConnected && !isObserving
        }
        return !profile.usesSpice || (spiceClipboard && state.isConnected && !isObserving)
    }
    var canShareClipboard: Bool {
        #if os(iOS)
        if profile.usesMacHighPerformance { return false }
        #endif
        return clipboardAvailable && !service.usesTemporarySpiceFile
    }
    var shouldWatchClipboard: Bool { !profile.usesMacHighPerformance && canShareClipboard && sharedClipboard && state.isConnected && !isObserving }
    @ObservationIgnored private var clipboardGeneration = 0
    public private(set) var canToggleObserveMode = true
    private(set) var inputSuspended = false
    private(set) var inputGeneration: UInt64 = 0
    var acceptsInput: Bool {
        state.isConnected && !isObserving && !inputSuspended && (!(profile.usesSunshine || recoveryTiming.enabled) || sceneIsActive)
    }

    private func suspendInput(_ suspended: Bool) {
        guard suspended != inputSuspended else { return }
        if suspended {
            releasePointerInput()
            clearStickyModifiers()
            cancelKeyboardTyping()
            inputGeneration &+= 1
        }
        inputSuspended = suspended
        if profile.usesSunshine { gamepads.update(self) }
    }

    public var isObserving: Bool {
        didSet {
            if isObserving {
                if profile.usesSunshine { gamepads.suspend(self) }
                cancelKeyboardTyping()
                keepDesktopSize()
            }
        }
    }
    private(set) var typingPreview: KeyboardTypingPreview?
    private(set) var isTypingPreview = false
    public var scaling: RemoteContentMode
    public var showsChrome = true
    public var zoomEnabled: Bool { profile.controls.zoomEnabled ?? true }
    var hpLocalIME = false
    var showsTraffic = false

    func refreshHPPicture() {
        guard state.isConnected, profile.usesMacHighPerformance else { return }
        if (nativeCanvas as? any HPPictureTarget)?.refreshPicture() != true {
            showMessage(String(localized: "Could not request a fresh picture. Try again."))
        }
    }

    func toggleHPInput() {
        guard acceptsInput, let target = nativeCanvas as? any HPTextTarget else { return }
        clearStickyModifiers()
        hpLocalIME.toggle()
        target.localIME = hpLocalIME
        if hpLocalIME {
            showMessage(String(localized: "Committed text replaces the remote clipboard and is pasted automatically."))
        }
    }

    public var isKeyboardActive = false {
        didSet { if !isKeyboardActive { clearStickyModifiers() } }
    }
    public var keyboardModifiers: RemoteModifiers = []
    private(set) var lockedModifiers: RemoteModifiers = []
    private var pressedModifiers: RemoteModifiers = []
    private var usedWhilePressed: RemoteModifiers = []
    private var physicalModifiers: RemoteModifiers = []
    private var sentModifiers: RemoteModifiers = []
    private var lastModifierTap: [RemoteModifiers: TimeInterval] = [:]
    private var didScrollWithModifier = false

    public private(set) var clipboardMessage: String?
    public private(set) var failureMessage: String?
    private(set) var credentialChallenge: RemoteFailureKind?
    private(set) var loginUsername: String
    @ObservationIgnored private var sessionPassword: String?
    @ObservationIgnored private var pendingProxmoxPassword: String?
    private(set) var rememberLogin = false
    @ObservationIgnored private weak var store: ConnectionStore?
    @ObservationIgnored private let previewRecorder: SessionPreviewRecorder
    @ObservationIgnored private var recordedConnection = false
    public private(set) var receivedFrames = 0
    #if DEBUG
    @ObservationIgnored private var firstSequence: UInt64?
    private(set) var firstUpdateHasColor: Bool?
    #endif
    public private(set) var remoteCursorShape: RemoteCursorShape?
    public private(set) var remoteCursorImage: CGImage?
    /// Name of the file currently being received by the remote desktop.
    public private(set) var uploadFileName: String?
    /// Overall transfer progress (0...1) when the server reports it.
    public private(set) var uploadFraction: Double?
    /// Name of the file currently being downloaded from the remote desktop.
    public private(set) var downloadFileName: String?
    /// Download progress (0...1) when the server reports the total size.
    public private(set) var downloadFraction: Double?
    private var activeUploads = 0
    private var activeDownloads = 0
    private var promiseDownloads: Set<UUID> = []
    var sentFiles: [SessionTransferItem] = []
    var receivedFiles: [SessionTransferItem] = []
    public var showsFileTransfers = false
    private(set) var disconnectRequest: SessionDisconnectRequest?
    var showingDisconnectRequest = false
    public var hasActiveTransfers: Bool {
        activeUploads > 0 || activeDownloads > 0 || !promiseDownloads.isEmpty
    }
    /// Last known pointer position, normalized to the remote framebuffer.
    public private(set) var remoteCursor = CGPoint(x: 0.5, y: 0.55)
    /// Magnification applied to the remote image; 1 shows the whole desktop.
    public private(set) var zoom: CGFloat = 1
    /// On-screen translation of the zoomed image, in points.
    public private(set) var pan: CGSize = .zero

    @ObservationIgnored private let idleTimerOwner = UUID()
    private var displaySelectionTask: Task<Void, Never>?
    @ObservationIgnored private var pendingDisplayRestore: Int?
    @ObservationIgnored private let readClipboardChangeCount: @MainActor () -> Int
    @ObservationIgnored private let readClipboard: @MainActor () -> String?
    @ObservationIgnored private let writeClipboard: @MainActor (String) -> Void
    @ObservationIgnored private var latestRemoteText: String?
    @ObservationIgnored private var clipboardChangeCount: Int?
    @ObservationIgnored private var fetchTask: Task<Void, Never>?
    @ObservationIgnored private let service: any RemoteSessionService
    @ObservationIgnored private var session: (any RemoteSessionProtocol)?
    @ObservationIgnored private(set) var inputQueue: SessionInputQueue?
    @ObservationIgnored var gamepads = SunshineGamepadRouter.shared
    #if os(macOS)
    public var sunshineLocalIME = false
    @ObservationIgnored lazy var mouseInput = RemoteMouseInput(model: self)
    private(set) var spiceMouseAbsolute: Bool?
    private(set) var canUseSpiceAbsolute = false
    private(set) var canUseSpiceRelative = false
    var mouseReleaseKey: MouseReleaseKey?
    var mouseCaptured: Bool { mouseReleaseKey != nil }
    public var mouseReleaseHint: String? { mouseReleaseKey?.hint }

    var usesRelativeMouse: Bool {
        spiceMouseAbsolute == false && acceptsInput
    }

    func requestMouseMode(absolute: Bool) {
        guard state.isConnected, !isObserving, spiceMouseAbsolute != absolute,
              absolute ? canUseSpiceAbsolute : canUseSpiceRelative else { return }
        mouseInput.cancel()
        inputQueue?.events.yield(.spiceMode(absolute))
    }

    func sendCapturedMotion(mask: UInt8, dx: Int32 = 0, dy: Int32 = 0, wheel: Int32 = 0) {
        guard !inputSuspended else { return }
        inputQueue?.events.yield(.spiceRelative(mask, dx, dy, wheel))
    }
    #endif
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var connectionDeadlineTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var messageTask: Task<Void, Never>?
    @ObservationIgnored private var dragAnchor: CGPoint? {
        didSet { if oldValue == nil { touchPointerMotion = GestureMotion(pointer: true) } }
    }
    @ObservationIgnored private var recenterTask: Task<Void, Never>?
    @ObservationIgnored private var recenterStart: CGSize?
    @ObservationIgnored private var recenterProgress: CGFloat = 1
    @ObservationIgnored private var pressedButton: PointerButton?
    @ObservationIgnored private var isStopping = false
    @ObservationIgnored private var reconnectAttempts = 0
    @ObservationIgnored private var lastHoverPixel: CGPoint?
    @ObservationIgnored private var sceneIsActive = true
    @ObservationIgnored private var backgroundedAt: Date?
    @ObservationIgnored private var parkedStream: ParkedStream?
    @ObservationIgnored private var closingStream: Task<Void, Never>?
    @ObservationIgnored private var framePauseTask: Task<Void, Never>?
    @ObservationIgnored private var vncPaused = false
    @ObservationIgnored private var resumingVNC = false
    @ObservationIgnored private var resumeFrameReceived = false
    @ObservationIgnored private var waitingForResumeFrame = false
    @ObservationIgnored private var deferredStart = false
    @ObservationIgnored private var restoreSpiceAudio = false
    @ObservationIgnored private var originalSavedTarget: ConnectionProfile?
    @ObservationIgnored private var originalTunnelRevision: UUID?
    @ObservationIgnored var recoveryTiming = SessionRecoveryTiming.platform
    @ObservationIgnored private var recovery = SessionRecoveryPolicy()
    @ObservationIgnored private var recoveryWatchTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryProbeTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryWriteTask: Task<Void, Never>?
    @ObservationIgnored private var pathAvailable: Bool?
    @ObservationIgnored private var lastTransferProgressAt: TimeInterval?
    @ObservationIgnored private var lastDownloadProgressBytes: Int64 = 0
    #if os(iOS)
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var pathMonitorGeneration: UInt64 = 0
    @ObservationIgnored private var pathMonitorHasUpdate = false
    #endif
    @ObservationIgnored private var touchPointerMotion = GestureMotion(pointer: true)
    @ObservationIgnored private var touchScrollMotion = GestureMotion()
    @ObservationIgnored private var scrollRemainder = CGSize.zero
    @ObservationIgnored private var viewportDirty = false
    @ObservationIgnored private var viewportTask: Task<Void, Never>?
    @ObservationIgnored private var canvasSize: CGSize = .zero
    private var keyboardReference: CGSize?
    @ObservationIgnored private var renderBounds: CGRect = .zero
    @ObservationIgnored private var canvasPixelWidth = 0
    #if os(macOS)
    @ObservationIgnored private var desktopSubfitZoom: CGFloat?
    #endif
    @ObservationIgnored private var lastViewportRect: CGRect?
    @ObservationIgnored private var lastViewportPixelWidth = 0

    private static let resumeReconnectDelay: TimeInterval = 5
    private static let maxLogicalZoom: CGFloat = 4
    /// Points of two-finger travel that make one wheel click.
    private static let scrollStepPoints: CGFloat = 24

    public init(
        profile: ConnectionProfile,
        service: any RemoteSessionService = MockSessionService(),
        connectionStore: ConnectionStore? = nil,
        initialHPPassword: String? = nil,
        rememberHP: Bool = false,
        initialMacSessionChoice: MacSessionChoice? = nil,
        readClipboardChangeCount: @escaping @MainActor () -> Int = { PlatformClipboard.changeCount },
        readClipboard: @escaping @MainActor () -> String? = { PlatformClipboard.string },
        writeClipboard: @escaping @MainActor (String) -> Void = { PlatformClipboard.setString($0) }
    ) {
        self.loginUsername = profile.protocolKind == .spice ? "" : profile.username
        self.selectedMacSession = profile.usesVNC ? initialMacSessionChoice : nil
        self.profile = profile
        self.service = service
        self.store = connectionStore
        self.readClipboardChangeCount = readClipboardChangeCount
        self.readClipboard = readClipboard
        self.writeClipboard = writeClipboard
        self.sharedClipboard = profile.usesSpice
            ? !service.usesTemporarySpiceFile && profile.controls.spiceSharedClipboard == true
            : profile.controls.sharedClipboard
        #if os(macOS)
        self.cursorMode = .trackpadAndMouse
        #else
        self.cursorMode = connectionStore?.cursorMode(for: profile) ?? profile.controls.cursorMode
        #endif
        self.isObserving = profile.controls.startInObserveMode
        self.scaling = profile.controls.scaling
        let renderer = RemoteCanvasRenderer()
        self.renderer = renderer
        self.previewRecorder = SessionPreviewRecorder(id: profile.id, renderer: renderer)
        if profile.usesSunshine { self.sharedClipboard = false }
        if profile.usesMacHighPerformance {
            self.sharedClipboard = false
            self.sessionPassword = initialHPPassword
            self.rememberLogin = rememberHP
        }
    }

    // MARK: - Lifecycle

    public func start(store: ConnectionStore? = nil) {
        guard !temporarySpiceFileUsed, parkedStream == nil, !deferredStart,
              credentialChallenge == nil, eventTask == nil, connectTask == nil else { return }
        if let store {
            self.store = store
            #if os(iOS)
            cursorMode = store.cursorMode(for: profile)
            #endif
        }
        originalSavedTarget = self.store?.connection(id: profile.id)
        originalTunnelRevision = self.store?.tunnels.first { $0.id == profile.tunnelID }?.revision
        previewRecorder.store = self.store
        recordedConnection = false
        isStopping = false
        reconnectAttempts = 0
        failureMessage = nil
        startPathMonitoring()
        beginSession(isReconnect: false)
    }

    func flushSessionPreview() { previewRecorder.flush() }

    public func stop() {
        stopRecentering()
        isStopping = true
        stopPathMonitoring()
        clearCredentials()
        isKeyboardActive = false
        reconnectTask?.cancel()
        reconnectTask = nil
        if temporarySpiceFileUsed, !state.isTerminal {
            // A scene that reappears with this model must not display a stale live session.
            endTemporarySpiceFile(.closed, reason: nil)
        } else {
            endTransport()
        }
        PlatformScreen.setIdleTimerDisabled(false, for: idleTimerOwner)
    }

    /// Return true when a native confirmation owns this close request.
    public func requestDisconnectConfirmation(alwaysConfirm: Bool = false) -> Bool {
        guard !isStopping else { return false }
        let action: DisconnectAction = state.isConnected && !isObserving ? profile.supportedDisconnectAction : .none
        guard hasActiveTransfers || action != .none || (alwaysConfirm && state.isConnected) else { return false }
        disconnectRequest = SessionDisconnectRequest(
            action: action,
            interruptsTransfers: hasActiveTransfers,
            usesTemporarySpiceFile: service.usesTemporarySpiceFile
        )
        showingDisconnectRequest = true
        return true
    }

    func cancelDisconnectConfirmation() {
        disconnectRequest = nil
        showingDisconnectRequest = false
    }

    func confirmDisconnect(_ request: SessionDisconnectRequest) -> Bool {
        guard request.id == disconnectRequest?.id else { return false }
        cancelDisconnectConfirmation()
        if state.isConnected, !isObserving, request.action == profile.supportedDisconnectAction {
            releasePointerInput()
            clearStickyModifiers()
            switch request.action {
            case .lockScreen: sendCommand(profile.platform == .windows ? .lockWindows : .lockMac)
            case .logOut: sendCommand(.logOutMac)
            case .ctrlAltDelete: sendCommand(.ctrlAltDelete)
            default:
                if let corner = request.action.corner { jumpPointer(to: corner.normalizedPoint) }
            }
        }
        disconnect()
        return true
    }

    public func disconnect() {
        isStopping = true
        stopPathMonitoring()
        clearCredentials()
        isKeyboardActive = false
        reconnectTask?.cancel()
        reconnectTask = nil
        if temporarySpiceFileUsed {
            endTemporarySpiceFile(.closed, reason: nil)
        } else {
            state = .disconnected(reason: NSLocalizedString("Disconnected", comment: "Session state"))
            endTransport()
        }
    }

    @ObservationIgnored private var selectedMacSession: MacSessionChoice?

    var isAwaitingMacPermission: Bool {
        selectedMacSession == .guest && !state.isConnected && !state.isTerminal && credentialChallenge == nil
    }

    var needsMacSessionChoice: Bool {
        if case .disconnected(_, .macSessionChoiceRequired) = state { return true }
        return false
    }

    func chooseMacSession(_ choice: MacSessionChoice) {
        guard needsMacSessionChoice, !isStopping else { return }
        endTransport()
        failureMessage = nil
        selectedMacSession = choice
        beginSession(isReconnect: false)
    }

    // Core takes the viewer endpoint before network I/O. The same request cannot
    // be reused after any connection attempt, including a failed handshake.
    private var temporarySpiceFileUsed = false

    public var canReconnect: Bool {
        !temporarySpiceFileUsed && credentialChallenge == nil && !needsMacSessionChoice && state.isTerminal
    }

    public func reconnect() {
        guard canReconnect else { return }
        if let nativeService {
            guard failureMessage == nil, nativeService.canRemember, let saved = store?.connection(id: profile.id),
                  saved.host == profile.host, saved.username == profile.username,
                  saved.tunnelID == profile.tunnelID,
                  store?.hpTunnelRevision(saved.tunnelID) == nativeService.tunnelRevision,
                  let password = store?.hpPassword(for: profile) else {
                _ = challengeIfNeeded(.missingPassword)
                return
            }
            sessionPassword = password
        }
        restartTransport()
    }

    /// Scene phase hook. A suspended app can return with a socket that never
    /// reports an error, which would leave the last frame on screen forever.
    public func handleScenePhase(_ phase: ScenePhase) {
        let wasActive = sceneIsActive
        sceneIsActive = phase == .active
        if profile.usesSunshine { gamepads.update(self) }
        if profile.usesSpice, wasActive != sceneIsActive, followsWindowSize {
            // The scene can change while debouncing or awaiting the guest's reply.
            if sceneIsActive {
                scheduleDesktopResize(canvasSize)
            } else {
                invalidateResizeRequest()
            }
        }
        if !sceneIsActive {
            releasePointerInput()
            #if os(iOS)
            releaseDesktopInput()
            #endif
            clearStickyModifiers()
            cancelClipboardFetch()
            cancelKeyboardTyping()
        }
        if phase == .background { previewRecorder.flush() }
        guard recoveryTiming.enabled else { return }
        if !sceneIsActive {
            stopPathMonitoring()
            cancelRecovery()
            reconnectTask?.cancel()
            reconnectTask = nil
            if phase == .background {
                backgroundedAt = Date()
                pauseBackgroundStream()
            }
            return
        }
        let background = backgroundedAt
        backgroundedAt = nil
        startPathMonitoring()
        if parkedStream != nil || vncPaused || deferredStart || waitingForResumeFrame {
            resumeForegroundStream()
        } else if case .reconnecting = state, session == nil, reconnectTask == nil {
            scheduleReconnect()
        } else if let background, Date().timeIntervalSince(background) >= Self.resumeReconnectDelay {
            probeExistingTransport()
        }
    }

    // MARK: Mobile background streaming

    private struct ParkedStream {
        var sunshine: SunshineResumeTarget?
        var localIME: Bool
        var spiceAudio: Bool
        var followsWindow: Bool
        var selectedDisplay: Int?
        var cursor: CGPoint
    }

    /// Inactive also covers Control Center, permission dialogs and Face ID.
    /// Only a real background transition should tear down a live transport.
    private func pauseBackgroundStream() {
        guard backgroundedAt != nil, !isStopping, session != nil, !temporarySpiceFileUsed,
              !state.isTerminal, !vncPaused else { return }
        if profile.usesVNC && state.isConnected {
            vncPaused = true
            suspendInput(true)
            connectionDeadlineTask?.cancel()
            connectionDeadlineTask = nil
            setFramePause(true)
            return
        }
        // A pending invitation or PIN is a user interaction, not a stream.
        guard selectedMacSession != .guest, !hasActiveTransfers else { return }
        if let sunshine = session as? any SunshineSession, !state.isConnected, sunshine.resumeTarget == nil { return }
        parkTransport()
    }

    /// Serialize pause and resume across rapid task switches. The completed
    /// request always rechecks the latest scene before sending its opposite.
    private func setFramePause(_ paused: Bool) {
        guard framePauseTask == nil, let session else { return }
        framePauseTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                self?.resumingVNC = !paused
                self?.resumeFrameReceived = false
                try await session.setFrameUpdatesPaused(paused)
            } catch {
                guard !Task.isCancelled, let self else { return }
                framePauseTask = nil
                resumingVNC = false
                vncPaused = false
                // Never reinvite a guest or discard a transfer on a rejected pause.
                if selectedMacSession == .guest || hasActiveTransfers {
                    waitingForResumeFrame = false
                    cancelRecovery()
                    if paused { suspendInput(false) }
                    if sceneIsActive { probeExistingTransport() }
                } else {
                    parkTransport()
                }
                return
            }
            guard !Task.isCancelled, let self else { return }
            framePauseTask = nil
            resumingVNC = false
            if paused != (backgroundedAt != nil) {
                setFramePause(!paused)
            } else if !paused {
                vncPaused = false
                // Core requests a complete picture when updates resume.
                if resumeFrameReceived { acceptResumeFrame() }
            }
        }
    }

    private func parkTransport() {
        guard let disconnected = inputQueue?.disconnected else { return }
        let parked = ParkedStream(sunshine: (session as? any SunshineSession)?.resumeTarget,
                                  localIME: hpLocalIME, spiceAudio: spiceAudioEnabled || restoreSpiceAudio,
                                  followsWindow: followsWindowSize, selectedDisplay: selectedDisplayID ?? pendingDisplayRestore,
                                  cursor: remoteCursor)
        state = .reconnecting(attempt: 1)
        endTransport()
        if profile.usesMacHighPerformance { sessionPassword = nil }
        parkedStream = parked
        closingStream = Task { [weak self] in
            for await _ in disconnected {}
            guard !Task.isCancelled, let self else { return }
            closingStream = nil
            resumeForegroundStream()
        }
    }

    /// Planned suspension is independent of the preference for retrying
    /// network failures. Do not fetch credentials until the scene is unlocked.
    private func resumeForegroundStream() {
        guard sceneIsActive, !isStopping, pathAvailable != false else { return }
        if vncPaused || waitingForResumeFrame {
            waitingForResumeFrame = true
            if vncPaused { setFramePause(false) }
            // Include a stuck pause or resume write in the picture deadline.
            probeExistingTransport(requestRefresh: false)
            return
        }
        guard session == nil, closingStream == nil, deferredStart || parkedStream != nil else { return }
        if let saved = originalSavedTarget {
            guard let current = store?.connection(id: saved.id), saved.sameSessionTarget(as: current),
                  originalTunnelRevision == store?.tunnels.first(where: { $0.id == saved.tunnelID })?.revision else {
                handleTransportFailure(RemoteSessionFailure(kind: .invalidInput,
                    reason: String(localized: "This connection has changed. Open it again.")), isReconnect: false)
                return
            }
        }
        if deferredStart {
            deferredStart = false
            beginSession(isReconnect: false)
            return
        }
        guard let parked = parkedStream else { return }
        parkedStream = nil
        if let nativeService {
            guard nativeService.canRemember, store?.hpTunnelRevision(profile.tunnelID) == nativeService.tunnelRevision,
                  let password = store?.hpPassword(for: profile) else {
                _ = challengeIfNeeded(.missingPassword)
                return
            }
            sessionPassword = password
        }
        beginSession(isReconnect: true, restoring: parked)
    }

    private func acceptResumeFrame() {
        waitingForResumeFrame = false
        cancelRecovery()
        suspendInput(false)
    }

    private func startPathMonitoring() {
        #if os(iOS)
        guard recoveryTiming.enabled, pathMonitor == nil, !isStopping, sceneIsActive else { return }
        pathMonitorGeneration &+= 1
        let generation = pathMonitorGeneration
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        pathMonitorHasUpdate = false
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                guard let self, generation == self.pathMonitorGeneration else { return }
                let isInitial = !self.pathMonitorHasUpdate
                self.pathMonitorHasUpdate = true
                self.handleRecoveryPath(available: available, isInitial: isInitial)
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        #endif
    }

    private func stopPathMonitoring() {
        #if os(iOS)
        pathMonitorGeneration &+= 1
        pathMonitor?.cancel()
        pathMonitor = nil
        #endif
    }

    func handleRecoveryPath(available: Bool, isInitial: Bool = false) {
        let previous = pathAvailable
        pathAvailable = available
        guard recoveryTiming.enabled, !isStopping, sceneIsActive else { return }
        if !available {
            cancelRecovery()
            reconnectTask?.cancel()
            reconnectTask = nil
        } else if parkedStream != nil || vncPaused || deferredStart || waitingForResumeFrame {
            resumeForegroundStream()
        } else if case .reconnecting = state, session == nil, reconnectTask == nil {
            scheduleReconnect()
        } else if previous == false || (!isInitial && previous != nil) {
            probeExistingTransport()
        }
    }

    private var canProbeTransport: Bool {
        profile.usesVNC && recoveryTiming.enabled && !isStopping && sceneIsActive && pathAvailable != false
            && state.isConnected && (waitingForResumeFrame || (!vncPaused && receivedFrames > 0))
    }

    private func recoveryFrameArrived(sequence: UInt64?) {
        guard profile.usesVNC, recoveryTiming.enabled, !waitingForResumeFrame else { return }
        let now = recoveryTiming.now()
        if recoveryProbeTask != nil {
            // Cached geometry and cursor changes are not framebuffer answers.
            guard recovery.isNewFrame(sequence: sequence) else { return }
            cancelRecovery()
            recovery.record(sequence: sequence, at: now, canArm: false)
            return
        }
        recovery.record(sequence: sequence, at: now, canArm: true)
        guard canProbeTransport, recovery.naturalStreamArmed, recoveryWatchTask == nil else { return }
        let timing = recoveryTiming
        recoveryWatchTask = Task { [weak self] in
            while let duration = self?.recovery.watchDelay(at: timing.now(), quiet: timing.quiet) {
                if duration <= 0 {
                    self?.recoveryWatchTask = nil
                    self?.probeExistingTransport()
                    return
                }
                do { try await timing.sleep(duration) } catch { return }
                guard !Task.isCancelled else { return }
            }
            self?.recoveryWatchTask = nil
        }
    }

    private func verifyAfterInput() {
        guard canProbeTransport, recovery.inputNeedsProbe(at: recoveryTiming.now(), quiet: recoveryTiming.quiet)
        else { return }
        probeExistingTransport()
    }

    private func probeExistingTransport(requestRefresh: Bool = true) {
        guard canProbeTransport, recoveryProbeTask == nil, let session else { return }
        recoveryWatchTask?.cancel()
        recoveryWatchTask = nil
        recovery.disarm()
        if requestRefresh { recoveryWriteTask = Task { try? await session.requestRefresh() } }
        let timing = recoveryTiming
        recoveryProbeTask = Task { [weak self] in
            var delay = timing.deadline
            while true {
                do { try await timing.sleep(delay) } catch { return }
                guard !Task.isCancelled, let self, self.canProbeTransport else { return }
                if self.waitingForResumeFrame, self.selectedMacSession != .guest {
                    if self.hasActiveTransfers {
                        delay = timing.deadline
                        continue
                    }
                    self.parkTransport()
                    return
                }
                if self.hasActiveTransfers, let progress = self.lastTransferProgressAt {
                    delay = progress + timing.deadline - timing.now()
                    if delay > 0 { continue }
                }
                self.handleTransportFailure(RemoteSessionFailure(
                    kind: .network,
                    reason: NSLocalizedString("The remote computer did not send a picture.",
                                              comment: "First framebuffer timeout")
                ), isReconnect: true)
                return
            }
        }
    }

    private func cancelRecovery() {
        recoveryWatchTask?.cancel()
        recoveryWatchTask = nil
        recoveryProbeTask?.cancel()
        recoveryProbeTask = nil
        recoveryWriteTask?.cancel()
        recoveryWriteTask = nil
        recovery.disarm()
    }

    private func updateIdleTimer() {
        let isActive = !isStopping && state != .idle && !state.isTerminal
        PlatformScreen.setIdleTimerDisabled(profile.controls.keepScreenAwake && isActive, for: idleTimerOwner)
    }

    private func restartTransport() {
        guard !isStopping else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        endTransport()
        reconnectAttempts = 0
        failureMessage = nil
        beginSession(isReconnect: false)
    }

    private func beginSession(isReconnect: Bool, restoring parked: ParkedStream? = nil) {
        guard !isStopping, !temporarySpiceFileUsed, session == nil else { return }
        if recoveryTiming.enabled && !sceneIsActive {
            deferredStart = true
            return
        }
        // An imported or restored native profile must never fall back to VNC.
        let session = service.makeSession()
        guard profile.usesMacHighPerformance == (nativeService != nil),
              profile.usesSunshine == (session is any SunshineSession) else {
            state = .disconnected(reason: String(localized: "This connection type is unavailable on this device."))
            return
        }
        temporarySpiceFileUsed = service.usesTemporarySpiceFile
        self.session = session
        if let sunshine = session as? any SunshineSession { sunshine.resumeTarget = parked?.sunshine }
        sunshineBrowser = (session as? any SunshineSession)?.browser
        hpLocalIME = parked?.localIME ?? false
        (session as? any HPTextTarget)?.localIME = hpLocalIME
        restoreSpiceAudio = parked?.spiceAudio ?? false
        if let native = nativeCanvas {
            native.bind(renderer) { [weak self, weak native] observing, sharing in
                guard let self, let native, self.nativeCanvas === native else { return }
                self.isObserving = observing
                self.sharedClipboard = sharing
            }
        }
        resetDisplaySelection()
        serverSize = nil
        let saved = store?.connection(id: profile.id) ?? profile
        if let parked {
            pendingDisplayRestore = parked.selectedDisplay
            followsWindowSize = parked.followsWindow
        } else {
            pendingDisplayRestore = saved.remembersSelectedDisplay ? saved.preferredDisplayID : nil
        }
        inputQueue?.events.finish()
        inputQueue = SessionInputQueue(session: session)
        // Reconnected transports can authenticate before the first replacement picture.
        if isReconnect && nativeCanvas == nil { suspendInput(true) }
        previewRecorder.beginSession()
        renderer.reset()
        receivedFrames = 0
        recovery = SessionRecoveryPolicy()
        #if DEBUG
        firstSequence = nil
        firstUpdateHasColor = nil
        #endif
        frameSize = nil
        lastViewportRect = nil
        viewport = nil
        state = isReconnect ? .reconnecting(attempt: reconnectAttempts) : .connecting
        remoteCursorShape = nil
        remoteCursorImage = nil
        #if os(iOS)
        remoteCursor = parked?.cursor ?? CGPoint(x: 0.5, y: isCenteredTrackpad ? 0.5 : 0.55)
        #endif
        lastHoverPixel = nil

        eventTask = Task { [weak self, session] in
            for await event in session.events {
                guard !Task.isCancelled, let self else { return }
                self.handle(event)
            }
        }

        var profile = profile
        profile.quality = qualityOverride ?? saved.quality
        profile.frameUpdatePolicy = frameUpdatePolicyOverride ?? saved.frameUpdatePolicy
        profile.controls.startInObserveMode = isObserving
        canToggleObserveMode = !(profile.usesSpice && isObserving)
        profile.username = loginUsername
        var password = sessionPassword
        if let account = ProxmoxAccount(profile) {
            // Read only for an initial sign-in. Ticket refresh and automatic
            // reconnection must never replay a password.
            if password == nil, !isReconnect, ProxmoxSessions.shared.canAutoLogin(account),
               let current = store?.connection(id: profile.id), ProxmoxAccount(current) == account {
                password = OpenScreensCredentials.secret(kind: account.passwordKind, for: profile.id)
            }
            pendingProxmoxPassword = rememberLogin ? sessionPassword : nil
            sessionPassword = nil
        }
        let macSessionChoice = selectedMacSession
        profile.controls.sharedClipboard = sharedClipboard
        if profile.usesSpice { profile.controls.spiceSharedClipboard = sharedClipboard }
        // Sunshine has separate host and first-frame deadlines. The user may
        // take as long as needed to pick an app between them.
        connectionDeadlineTask = profile.usesSunshine ? nil : Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(45))
            } catch {
                return
            }
            guard let self, !self.state.isConnected else { return }
            self.handleTransportFailure(RemoteSessionFailure(
                kind: .network,
                reason: NSLocalizedString("The connection timed out.", comment: "Connection timeout")
            ), isReconnect: isReconnect)
        }
        connectTask = Task { [weak self, session, profile] in
            do {
                if profile.usesMacHighPerformance {
                    // The native adapter validates the pinned tunnel revision before and after opening.
                    try await session.connect(profile: profile, password: password, macSessionChoice: nil)
                    return
                }
                let tunnel = try self?.store?.resolveTunnel(for: profile)
                try profile.validateTunnel(tunnel)
                try await session.connect(profile: profile, password: password,
                                          macSessionChoice: macSessionChoice, tunnel: tunnel)
            } catch is CancellationError {
                // The user stopped the session while it was connecting.
            } catch {
                guard !Task.isCancelled else { return }
                self?.handleTransportFailure(error, isReconnect: isReconnect)
            }
        }
    }

    private(set) var supportsCurtainMode = false

    private func endTransport() {
        framePauseTask?.cancel()
        framePauseTask = nil
        vncPaused = false
        resumingVNC = false
        resumeFrameReceived = false
        waitingForResumeFrame = false
        closingStream?.cancel()
        closingStream = nil
        parkedStream = nil
        deferredStart = false
        restoreSpiceAudio = false
        if profile.usesSunshine { gamepads.suspend(self) }
        (session as? any SunshineSession)?.cancelSetup()
        pendingProxmoxPassword = nil
        if profile.usesMacHighPerformance { sharedClipboard = false }
        cancelRecovery()
        stopRecentering()
        previewRecorder.flush()
        previewRecorder.reset()
        cancelDisconnectConfirmation()
        supportsCurtainMode = false
        isAppleRemote = false
        spiceClipboard = false
        spiceResize = false
        supportsDesktopResize = false
        cancelDesktopResize()
        frameUpdateMode = nil
        liveUpdatesAvailable = false
        supportsFileUpload = false
        supportsFileDownload = false
        spiceAudioTask?.cancel()
        spiceAudioTask = nil
        supportsSpiceAudio = false
        spiceAudioEnabled = false
        changingSpiceAudio = false
        invalidateSpiceUpload()
        releasePointerInput()
        #if os(macOS)
        spiceMouseAbsolute = nil
        canUseSpiceAbsolute = false
        canUseSpiceRelative = false
        #endif
        clearStickyModifiers()
        inputQueue?.close()
        inputQueue = nil
        inputSuspended = false
        inputGeneration &+= 1
        resetClipboard()
        session = nil
        sunshineBrowser = nil
        resetDisplaySelection()
        connectionDeadlineTask?.cancel()
        connectionDeadlineTask = nil
        connectTask?.cancel()
        connectTask = nil
        eventTask?.cancel()
        eventTask = nil
        viewportTask?.cancel()
        viewportTask = nil
        lastViewportRect = nil
        viewport = nil
        resetTransferProgress()
    }

    // MARK: - Events

    private func handle(_ event: RemoteSessionEvent) {
        switch event {
        case .inputSuspended(let suspended):
            suspendInput(suspended)
        case .state(let newState):
            let wasConnected = state.isConnected
            state = newState
            if newState.isConnected {
                if !wasConnected {
                    waitForFirstFrame()
                    scheduleCurrentViewport()
                }
                if let nativeService {
                    if rememberLogin, nativeService.canRemember, let sessionPassword,
                       store?.rememberHPPassword(for: profile, revision: nativeService.tunnelRevision, password: sessionPassword) != true {
                        showMessage(NSLocalizedString("The credentials could not be saved.", comment: "Credential storage failure"))
                    }
                    rememberLogin = false
                    sessionPassword = nil
                } else if let password = pendingProxmoxPassword {
                    pendingProxmoxPassword = nil
                    rememberLogin = false
                    if store?.rememberProxmoxPassword(for: profile, password: password) != true {
                        showMessage(NSLocalizedString("The credentials could not be saved.", comment: "Credential storage failure"))
                    }
                } else if rememberLogin, let sessionPassword {
                    if store?.rememberLogin(for: profile, username: loginUsername, password: sessionPassword) != true {
                        showMessage(NSLocalizedString("The credentials could not be saved.", comment: "Credential storage failure"))
                    } else if profile.usesVNC, let current = store?.connection(id: profile.id) {
                        originalSavedTarget?.username = current.username
                        originalSavedTarget?.authentication = current.authentication
                    }
                    rememberLogin = false
                }
                if !recordedConnection {
                    store?.markConnected(id: profile.id)
                    recordedConnection = true
                }
                if !recoveryTiming.enabled || receivedFrames > 0 { reconnectAttempts = 0 }
                failureMessage = nil
                reconcileDisplaySelection()
                pauseBackgroundStream()
            }
            if case .disconnected(let reason, let kind) = newState {
                if profile.usesMacHighPerformance { sessionPassword = nil }
                resetDisplaySelection()
                resetTransferProgress()
                resetClipboard()
                handleRemoteClose(reason: reason, kind: kind)
            }

        case .curtainModeSupport(let supported):
            guard !profile.usesSpice else { return }
            supportsCurtainMode = supported
        case .serverFeatures(let appleRemote, let fileUpload, let fileDownload):
            guard !profile.usesSpice else { return }
            isAppleRemote = appleRemote
            supportsFileUpload = fileUpload
            supportsFileDownload = fileDownload

        case .spiceAudio(let available, let enabled):
            guard profile.usesSpice else { return }
            supportsSpiceAudio = available
            spiceAudioEnabled = available && enabled
            if restoreSpiceAudio && available {
                restoreSpiceAudio = false
                setSpiceAudio(true)
            }

        case .spiceAgent(let clipboard, let resize, let upload):
            guard profile.usesSpice else { return }
            defer { pauseBackgroundStream() }
            if supportsFileUpload != upload {
                invalidateSpiceUpload()
                supportsFileUpload = upload
            }
            if spiceClipboard != clipboard {
                resetClipboard()
                spiceClipboard = clipboard
            }
            spiceResize = resize
            updateSpiceResizeSupport()

        case .desktopResizeSupport(let supported):
            guard !profile.usesSpice else { return }
            supportsDesktopResize = supported
            if !supported { keepDesktopSize() }

        case .frameUpdateMode(let mode, let liveAvailable):
            guard !profile.usesSpice else { return }
            frameUpdateMode = mode
            liveUpdatesAvailable = liveAvailable

        case .framebufferSize(let width, let height):
            let size = CGSize(width: width, height: height)
            if nativeCanvas != nil {
                // Native transports report this only after presenting the first complete frame.
                frameSize = size
                receivedFrames += 1
                connectionDeadlineTask?.cancel()
                connectionDeadlineTask = nil
            }
            if serverSize != size {
                if serverSize != nil && nativeCanvas == nil {
                    releasePointerInput()
                    clearStickyModifiers()
                    inputGeneration &+= 1
                }
                previewRecorder.reset()
                serverSize = size
                if canvasSize.width > 0, canvasSize.height > 0 {
                    constrainViewZoom(in: canvasSize)
                    recenterTrackpad(in: canvasSize)
                }
                lastViewportRect = nil
                scheduleCurrentViewport()
            }

        case .displays(let list):
            if displays != list {
                previewRecorder.reset()
                lastViewportRect = nil
                scheduleCurrentViewport()
            }
            displays = list
            if profile.usesSpice {
                // An explicitly empty layout differs from not having received a layout yet.
                spiceLayoutAllowsResize = list.count == 1 && list.first?.id == 0
                updateSpiceResizeSupport()
            }
            // Some transports report a single display before the first frame.
            if serverSize == nil, list.count == 1, let display = list.first {
                serverSize = CGSize(width: display.width, height: display.height)
                scheduleCurrentViewport()
            }
            reconcileDisplaySelection()

        case .frameBatch(let batch):
            for frame in batch.take() {
                handle(.frame(frame))
            }

        case .frame(let frame):
            // The event pump may deliver the only fresh static desktop frame
            // before the asynchronous resume command returns.
            guard !vncPaused || (resumingVNC && backgroundedAt == nil) else { return }
            if receivedFrames == 0 {
                reconnectAttempts = 0
                connectionDeadlineTask?.cancel()
                connectionDeadlineTask = nil
            }
            #if DEBUG
            if CanvasPresentation.isEnabled {
                if receivedFrames == 0 { firstSequence = frame.sequence }
                if receivedFrames == 0 || (firstSequence != nil && frame.sequence == firstSequence && firstUpdateHasColor == false) {
                    firstUpdateHasColor = Self.containsNonblackPixel(frame.data)
                }
            }
            #endif
            receivedFrames += 1
            recoveryFrameArrived(sequence: frame.sequence)
            frameSize = CGSize(width: frame.width, height: frame.height)
            let revision = renderer.frameRevision
            if let region = frame.region {
                renderer.update(
                    region: region,
                    width: frame.width,
                    height: frame.height,
                    pixels: frame.data
                )
            } else if frame.canvasTexture.map({ renderer.updateFullFrame(texture: $0) }) != true {
                renderer.updateFullFrame(width: frame.width, height: frame.height, pixels: frame.data)
            }

            guard renderer.frameRevision != revision else { return }
            if resumingVNC { resumeFrameReceived = true }
            else if waitingForResumeFrame { acceptResumeFrame() }
            else if nativeCanvas == nil { suspendInput(false) }
            renderer.recordFrameUpdate(frame.presentationSequence)
            if viewport != frame.viewport {
                viewport = frame.viewport
                renderer.textureCrop = frame.viewport.map {
                    CGRect(
                        x: CGFloat($0.x) / CGFloat($0.framebufferWidth),
                        y: CGFloat($0.y) / CGFloat($0.framebufferHeight),
                        width: CGFloat($0.width) / CGFloat($0.framebufferWidth),
                        height: CGFloat($0.height) / CGFloat($0.framebufferHeight)
                    )
                }
                previewRecorder.reset()
            }
            if state.isConnected, !isSwitchingDisplay {
                previewRecorder.received(frame, displays: displays, selectedID: selectedDisplayID,
                                         viewport: viewport, serverSize: serverSize)
            }

        case .cursor(let shape):
            if shape.isEmpty {
                remoteCursorShape = nil
                remoteCursorImage = nil
            } else {
                remoteCursorShape = shape
                remoteCursorImage = makeCursorImage(shape)
            }

        case .spiceMouseMode(let absolute, let canAbsolute, let canRelative):
            #if os(macOS)
            guard profile.usesSpice || profile.usesSunshine else { return }
            if spiceMouseAbsolute != absolute { mouseInput.cancel() }
            spiceMouseAbsolute = absolute
            canUseSpiceAbsolute = canAbsolute
            canUseSpiceRelative = canRelative
            #else
            break
            #endif
        case .pointerPosition(let x, let y):
            #if os(iOS)
            // Interactive mobile sessions predict their local pointer. In
            // observe-only SPICE sessions the server owns its position.
            guard profile.usesSpice && isObserving else { return }
            #endif
            remoteCursor = CGPoint(
                x: min(max(x, 0), 1),
                y: min(max(y, 0), 1)
            )

        case .clipboard(let text):
            guard clipboardAvailable, state.isConnected else { return }
            // VNC may only provide push updates. SPICE requires a fresh reply.
            if !profile.usesSpice { latestRemoteText = text }
            guard sceneIsActive, sharedClipboard || fetchTask != nil else { return }
            cancelClipboardFetch()
            writeClipboard(text)
            if sharedClipboard { clipboardChangeCount = readClipboardChangeCount() }

        case .clipboardRequest:
            guard !profile.usesSpice else { return }
            shareLocalClipboardIfNeeded()

        case .bell:
            PlatformFeedback.selection()

        case .transferProgress(let name, let fraction):
            guard !profile.usesSpice || sendingSpiceFile else { return }
            if let name, !name.isEmpty {
                uploadFileName = name
            }
            if let fraction {
                let progress = min(max(fraction, 0), 1)
                if recoveryTiming.enabled, progress > (uploadFraction ?? 0) {
                    lastTransferProgressAt = recoveryTiming.now()
                }
                uploadFraction = progress
            }

        case .transferFinished(let names, let destination):
            guard !profile.usesSpice else { return }
            defer { pauseBackgroundStream() }
            activeUploads = max(0, activeUploads - 1)
            if activeUploads == 0 { clearUploadState() }
            sentFiles.insert(contentsOf: names.map {
                SessionTransferItem(name: $0, folder: destination)
            }, at: 0)

        case .downloadProgress(let name, let received, let total):
            if let name, !name.isEmpty, downloadFileName != name {
                downloadFileName = name
                lastDownloadProgressBytes = 0
            }
            if recoveryTiming.enabled, received > lastDownloadProgressBytes {
                lastDownloadProgressBytes = received
                lastTransferProgressAt = recoveryTiming.now()
            }
            if total > 0 {
                downloadFraction = min(max(Double(received) / Double(total), 0), 1)
            }

        case .downloadComplete(let items, let error):
            defer { pauseBackgroundStream() }
            lastDownloadProgressBytes = 0
            activeDownloads = max(0, activeDownloads - 1)
            clearDownloadProgressIfIdle()
            if error == nil, !items.isEmpty {
                recordReceivedFiles(items)
            }

        case .failure(let message):
            failureMessage = message
            showMessage(message)
        }
    }

    #if DEBUG
    /// Inspect only the BGRA payloads already going to Metal in the first RFB
    /// update. Alpha varies by encoding and carries no colour information.
    static func containsNonblackPixel(_ pixels: Data) -> Bool {
        pixels.withUnsafeBytes { bytes in
            guard bytes.count >= 4, let base = bytes.baseAddress else { return false }
            if bytes.loadUnaligned(as: UInt32.self) & 0x00ff_ffff != 0 { return true }
            // A uniform black desktop is common. libc can compare its repeated
            // pixels in bulk even in an unoptimised diagnostic build.
            if memcmp(base, base + 4, bytes.count - 4) == 0 { return false }
            for offset in stride(from: 4, to: bytes.count - 3, by: 4) {
                if bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self) & 0x00ff_ffff != 0 {
                    return true
                }
            }
            return false
        }
    }
    #endif

    private func waitForFirstFrame() {
        connectionDeadlineTask?.cancel()
        connectionDeadlineTask = nil
        guard let session, receivedFrames == 0 else { return }
        connectionDeadlineTask = Task { [weak self, session] in
            do {
                try await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, self?.receivedFrames == 0 else { return }
                // Keep the deadline independent of a stalled transport write.
                let refresh = Task { [weak self] in
                    guard self?.profile.usesSpice == false else { return }
                    try? await session.requestRefresh()
                }
                defer { refresh.cancel() }
                try await Task.sleep(for: .seconds(40))
                guard !Task.isCancelled, let self, self.receivedFrames == 0 else { return }
                let retrying = self.recoveryTiming.enabled && self.reconnectAttempts > 0
                self.handleTransportFailure(RemoteSessionFailure(
                    kind: retrying ? .network : .unknown,
                    reason: NSLocalizedString(
                        "The remote computer did not send a picture.",
                        comment: "First framebuffer timeout"
                    )
                ), isReconnect: retrying)
            } catch {
                // The first frame arrived, or the session ended before the deadline.
            }
        }
    }

    private func endTemporarySpiceFile(_ kind: RemoteFailureKind, reason: String?) {
        let message: String
        switch kind {
        case .authenticationFailed, .missingPassword, .missingUsername:
            message = NSLocalizedString(
                "The SPICE ticket may have expired. Download a fresh .vv file and open it again.",
                comment: "Temporary SPICE authentication failed"
            )
        default:
            let detail = SessionFailureText.localized(kind, reason: reason ?? "")
            let reopen = NSLocalizedString("To reconnect, open a fresh .vv file.", comment: "Temporary SPICE session ended")
            message = detail.isEmpty ? reopen : detail + "\n" + reopen
        }
        failureMessage = message
        state = .disconnected(reason: message, kind: kind)
        endTransport()
    }

    private func handleRemoteClose(reason: String?, kind: RemoteFailureKind) {
        guard !isStopping else { return }
        if temporarySpiceFileUsed {
            endTemporarySpiceFile(kind, reason: reason)
            return
        }
        if challengeIfNeeded(kind) { return }
        if (vncPaused || waitingForResumeFrame) && selectedMacSession != .guest && !needsMacSessionChoice {
            parkTransport()
            return
        }
        endTransport()
        if let reason, !reason.isEmpty {
            failureMessage = SessionFailureText.localized(kind, reason: reason)
        }
        if !profile.usesMacHighPerformance && !needsMacSessionChoice { scheduleReconnect() }
    }

    private func scheduleReconnect() {
        guard parkedStream == nil, !profile.usesSunshine, !profile.usesMacHighPerformance,
              !isStopping, !temporarySpiceFileUsed, session == nil, selectedMacSession != .guest,
              profile.controls.autoReconnect, reconnectAttempts < 3 else { return }
        let attempt = reconnectAttempts + 1
        state = .reconnecting(attempt: attempt)
        reconnectTask?.cancel()
        reconnectTask = nil
        guard !recoveryTiming.enabled || (sceneIsActive && pathAvailable != false) else { return }
        let sleep = recoveryTiming.sleep
        reconnectTask = Task { [weak self] in
            do { try await sleep(2) } catch { return }
            guard !Task.isCancelled, let self, !self.isStopping else { return }
            self.reconnectTask = nil
            guard !self.recoveryTiming.enabled || (self.sceneIsActive && self.pathAvailable != false)
            else { return }
            self.reconnectAttempts = attempt
            self.beginSession(isReconnect: true)
        }
    }

    private func handleTransportFailure(_ error: Error, isReconnect: Bool) {
        if profile.usesMacHighPerformance { sessionPassword = nil }
        let failure = error as? RemoteSessionFailure
        if temporarySpiceFileUsed {
            endTemporarySpiceFile(failure?.kind ?? .unknown, reason: failure?.reason ?? error.localizedDescription)
            return
        }
        if let failure, challengeIfNeeded(failure.kind) { return }
        let localized = failure.map {
            SessionFailureText.localized($0.kind, reason: $0.reason)
        } ?? error.localizedDescription
        failureMessage = localized
        let kind = failure?.kind ?? .unknown
        state = .disconnected(reason: localized, kind: kind)
        endTransport()
        if isReconnect && (kind == .network || kind == .connectionRefused || kind == .closed) {
            scheduleReconnect()
        }
    }

    private func challengeIfNeeded(_ kind: RemoteFailureKind) -> Bool {
        guard !profile.usesSunshine else { return false }
        guard kind == .missingUsername || kind == .missingPassword
                || kind == .authenticationFailed || kind.offersMacGuestAccess else { return false }
        endTransport()
        sessionPassword = nil
        credentialChallenge = kind
        state = .disconnected(reason: nil, kind: kind)
        return true
    }

    func submitCredentials(username: String, password: String, remember: Bool) {
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let credentialChallenge, !password.isEmpty,
              !credentialChallenge.requiresMacAccount || !username.isEmpty else { return }
        if selectedMacSession == .guest { selectedMacSession = nil }
        self.credentialChallenge = nil
        loginUsername = profile.usesProxmox ? profile.username : username
        sessionPassword = password
        rememberLogin = remember
        restartTransport()
    }

    func requestMacGuestAccess() {
        guard credentialChallenge?.offersMacGuestAccess == true else { return }
        credentialChallenge = nil
        rememberLogin = false
        selectedMacSession = .guest
        restartTransport()
    }

    private func clearCredentials() {
        credentialChallenge = nil
        sessionPassword = nil
        loginUsername = profile.username
        selectedMacSession = nil
        rememberLogin = false
    }

    // MARK: - Pointer input

    var isCenteredTrackpad: Bool { cursorMode == .trackpad && !isObserving }

    private func trackpadPan(in size: CGSize) -> CGSize {
        guard let base = remoteImageRect(in: size) else { return pan }
        let width = base.width * zoom
        let height = base.height * zoom
        let maxX = max(0, (width - size.width) / 2)
        let maxY = max(0, (height - size.height) / 2)
        return CGSize(
            width: min(max((0.5 - remoteCursor.x) * width, -maxX), maxX),
            height: min(max((0.5 - remoteCursor.y) * height, -maxY), maxY)
        )
    }

    private func followTrackpadCursor(in size: CGSize) {
        let target = trackpadPan(in: size)
        guard let start = recenterStart else {
            pan = target
            return
        }
        pan = CGSize(
            width: start.width + (target.width - start.width) * recenterProgress,
            height: start.height + (target.height - start.height) * recenterProgress
        )
    }

    func recenterTrackpad(in size: CGSize) {
        guard isCenteredTrackpad, size.width > 0, size.height > 0 else { return }
        startRecentering(in: size)
    }

    private func startRecentering(in size: CGSize) {
        guard recenterTask == nil else { return }
        let target = trackpadPan(in: size)
        guard hypot(target.width - pan.width, target.height - pan.height) >= 0.5 else { return }
        recenterStart = pan
        recenterProgress = 0
        recenterTask = Task { [weak self] in
            let clock = ContinuousClock()
            let start = clock.now
            while !Task.isCancelled {
                guard let self else { return }
                let elapsed = start.duration(to: clock.now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let t = CGFloat(min(seconds / 0.5, 1))
                self.recenterProgress = t * t * (3 - 2 * t)
                self.followTrackpadCursor(in: size)
                self.scheduleCurrentViewport()
                if t == 1 {
                    self.recenterStart = nil
                    self.recenterTask = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func stopRecentering() {
        recenterTask?.cancel()
        recenterTask = nil
        recenterStart = nil
        scheduleCurrentViewport()
    }

    private func moveCenteredTrackpad(to point: CGPoint, in size: CGSize) {
        defer { dragAnchor = point }
        guard let anchor = dragAnchor else {
            if cursorMode == .trackpadAndMouse { startRecentering(in: size) }
            return
        }
        guard let rect = displayedImageRect(in: size) else { return }
        recenterTrackpad(in: size)
        let delta = CGSize(width: point.x - anchor.x, height: point.y - anchor.y)
        let gain = touchPointerMotion.gain(for: delta, at: ProcessInfo.processInfo.systemUptime, began: false)
        remoteCursor = CGPoint(
            x: min(max(remoteCursor.x + delta.width * gain / rect.width, 0), 1),
            y: min(max(remoteCursor.y + delta.height * gain / rect.height, 0), 1)
        )
        followTrackpadCursor(in: size)
        queuePointer([PointerEvent(action: .move, x: remoteCursor.x, y: remoteCursor.y)])
        scheduleCurrentViewport()
    }

    public func tap(at point: CGPoint, in size: CGSize) {
        guard acceptsInput, size.width > 0, size.height > 0 else { return }
        // Trackpad clicks target the pointer anywhere on the touch surface.
        // Direct taps outside the image must not clamp to a desktop edge.
        if !isCenteredTrackpad {
            guard let image = displayedImageRect(in: size), image.contains(point) else { return }
        }
        if isCenteredTrackpad { recenterTrackpad(in: size) } else { stopRecentering() }
        let normalized = normalized(point, in: size)
        let button: PointerButton = PlatformInput.currentModifiers.contains(.control) ? .right : .left

        switch cursorMode {
        case .touch, .trackpadAndMouse:
            remoteCursor = normalized
            if keyboardReference != nil && cursorMode == .trackpadAndMouse { startRecentering(in: size) }
            queuePointer([
                PointerEvent(action: .move, x: normalized.x, y: normalized.y),
                PointerEvent(action: .down, button: button, x: normalized.x, y: normalized.y),
                PointerEvent(action: .up, button: button, x: normalized.x, y: normalized.y)
            ])
        case .trackpad:
            queuePointer([
                PointerEvent(action: .move, x: remoteCursor.x, y: remoteCursor.y),
                PointerEvent(action: .down, button: button, x: remoteCursor.x, y: remoteCursor.y),
                PointerEvent(action: .up, button: button, x: remoteCursor.x, y: remoteCursor.y)
            ])
        }
    }

    public func drag(to point: CGPoint, in size: CGSize) {
        guard acceptsInput, size.width > 0, size.height > 0 else { return }
        if cursorMode == .touch {
            guard !profile.usesSunshine || displayedImageRect(in: size)?.contains(point) == true else { return }
            let target = normalized(point, in: size)
            remoteCursor = target
            queuePointer([PointerEvent(action: .move, x: target.x, y: target.y)])
        } else {
            moveCenteredTrackpad(to: point, in: size)
        }
    }

    public func endDrag() {
        dragAnchor = nil
    }

    /// Starts a held-button drag (long press): the button goes down under the
    /// finger and stays down until `endPress`.
    public func beginPress(button: PointerButton, at point: CGPoint, in size: CGSize) {
        guard acceptsInput, size.width > 0, size.height > 0 else { return }
        guard !profile.usesSunshine || isCenteredTrackpad || displayedImageRect(in: size)?.contains(point) == true else { return }
        if isCenteredTrackpad { recenterTrackpad(in: size) } else { stopRecentering() }
        let target = isCenteredTrackpad ? remoteCursor : normalized(point, in: size)
        if isCenteredTrackpad { dragAnchor = point }
        remoteCursor = target
        pressedButton = button
        queuePointer([
            PointerEvent(action: .move, x: target.x, y: target.y),
            PointerEvent(action: .down, button: button, x: target.x, y: target.y)
        ])
    }

    public func movePress(to point: CGPoint, in size: CGSize) {
        guard pressedButton != nil, acceptsInput else { return }
        if isCenteredTrackpad {
            moveCenteredTrackpad(to: point, in: size)
            return
        }
        let target = normalized(point, in: size)
        remoteCursor = target
        queuePointer([PointerEvent(action: .move, x: target.x, y: target.y)])
    }

    func moveHeldDrag(by delta: CGPoint, in size: CGSize) {
        guard pressedButton == .left, acceptsInput,
              let rect = displayedImageRect(in: size) else { return }
        recenterTrackpad(in: size)
        remoteCursor = CGPoint(
            x: min(max(remoteCursor.x + delta.x / rect.width, 0), 1),
            y: min(max(remoteCursor.y + delta.y / rect.height, 0), 1)
        )
        if isCenteredTrackpad {
            followTrackpadCursor(in: size)
            scheduleCurrentViewport()
        }
        queuePointer([PointerEvent(action: .move, x: remoteCursor.x, y: remoteCursor.y)])
    }

    public func endPress() {
        guard let button = pressedButton else { return }
        dragAnchor = nil
        pressedButton = nil
        queuePointer([
            PointerEvent(action: .up, button: button, x: remoteCursor.x, y: remoteCursor.y)
        ])
    }

    /// Parks the remote pointer on a normalized framebuffer point without
    /// clicking, so remote hot corners and an auto-hidden Dock react. Works in
    /// trackpad mode too, where an absolute move would otherwise be unavailable.
    public func jumpPointer(to normalized: CGPoint) {
        guard acceptsInput else { return }
        let target = CGPoint(
            x: min(max(normalized.x, 0), 1),
            y: min(max(normalized.y, 0), 1)
        )
        stopRecentering()
        remoteCursor = target
        dragAnchor = nil
        recenterTrackpad(in: canvasSize)
        queuePointer([PointerEvent(action: .move, x: target.x, y: target.y)])
    }

    /// Tracks the pointer on pointer-capable platforms and forwards absolute
    /// moves, so the remote desktop follows hover without a button held.
    public func hover(at point: CGPoint, in size: CGSize) {
        guard acceptsInput, size.width > 0, size.height > 0 else { return }
        guard cursorMode != .trackpad, dragAnchor == nil else { return }
        guard !profile.usesSunshine || displayedImageRect(in: size)?.contains(point) == true else { return }

        let normalized = normalized(point, in: size)
        remoteCursor = normalized

        if let framebufferSize, framebufferSize.width >= 1, framebufferSize.height >= 1 {
            let pixel = CGPoint(
                x: (normalized.x * framebufferSize.width).rounded(.down),
                y: (normalized.y * framebufferSize.height).rounded(.down)
            )
            if pixel == lastHoverPixel { return }
            lastHoverPixel = pixel
        }

        queuePointer([PointerEvent(action: .move, x: normalized.x, y: normalized.y)])
    }

    /// Two-finger tap. In touch mode the click lands under the fingers; in
    /// trackpad mode it clicks whatever the virtual cursor points at.
    public func rightClick(at point: CGPoint? = nil, in size: CGSize) {
        click(button: .right, at: point, in: size)
    }

    /// Three-finger tap.
    public func middleClick(at point: CGPoint? = nil, in size: CGSize) {
        click(button: .middle, at: point, in: size)
    }

    private func click(button: PointerButton, at point: CGPoint?, in size: CGSize) {
        guard acceptsInput else { return }
        let target: CGPoint
        if let point, cursorMode != .trackpad, size.width > 0, size.height > 0 {
            guard !profile.usesSunshine || displayedImageRect(in: size)?.contains(point) == true else { return }
            target = normalized(point, in: size)
            remoteCursor = target
        } else {
            target = remoteCursor
        }
        queuePointer([
            PointerEvent(action: .move, x: target.x, y: target.y),
            PointerEvent(action: .down, button: button, x: target.x, y: target.y),
            PointerEvent(action: .up, button: button, x: target.x, y: target.y)
        ])
    }

    /// Translates two-finger travel into wheel clicks. Callers pass natural
    /// deltas: dragging fingers down scrolls the remote content down.
    func scrollGesture(_ delta: CGSize, began: Bool) {
        if began { scrollRemainder = .zero }
        let gain = touchScrollMotion.gain(for: delta, at: ProcessInfo.processInfo.systemUptime, began: began)
        scroll(by: CGSize(width: delta.width * gain, height: delta.height * gain))
    }

    func endScrollGesture() {
        if didScrollWithModifier { consumeModifiers() }
        didScrollWithModifier = false
    }

    public func scroll(by delta: CGSize) {
        guard acceptsInput,
              delta.width != 0 || delta.height != 0
        else { return }
        let multiplier = touchScrollMultiplier
        scrollRemainder.width += delta.width * multiplier
        scrollRemainder.height += delta.height * multiplier
        let stepsX = Int(scrollRemainder.width / Self.scrollStepPoints)
        let stepsY = Int(scrollRemainder.height / Self.scrollStepPoints)
        guard stepsX != 0 || stepsY != 0 else { return }
        scrollRemainder.width -= CGFloat(stepsX) * Self.scrollStepPoints
        scrollRemainder.height -= CGFloat(stepsY) * Self.scrollStepPoints
        inputQueue?.events.yield(.scroll(remoteCursor, Int32(stepsX), Int32(stepsY)))
        if !keyboardModifiers.isEmpty { didScrollWithModifier = true }
        verifyAfterInput()
    }

    private var touchScrollMultiplier: CGFloat {
        guard isAppleRemote else { return 1 }
        let desktopSize = serverSize ?? framebufferSize
        let layout = displays.filter { $0.width > 0 && $0.height > 0 }

        // A wheel step on Apple Screen Sharing covers less of a high-resolution
        // display. Compensate at the touch input boundary using remote pixels.
        let activeDisplay = layout.first { $0.id == selectedDisplayID } ?? desktopSize.flatMap { size -> RemoteDisplay? in
            guard size.width >= 1, size.height >= 1 else { return nil }
            let point = CGPoint(
                x: min(remoteCursor.x * size.width, size.width - 1),
                y: min(remoteCursor.y * size.height, size.height - 1)
            )
            let matches = layout.filter { display in
                CGRect(origin: display.origin, size: CGSize(width: display.width, height: display.height))
                    .contains(point)
            }
            // Some Apple servers report multiple displays at the same origin.
            return matches.count == 1 ? matches.first : nil
        } ?? layout.first { $0.isPrimary } ?? layout.first

        let shortEdge: CGFloat
        if let activeDisplay {
            shortEdge = CGFloat(min(activeDisplay.width, activeDisplay.height))
        } else if let desktopSize {
            shortEdge = min(desktopSize.width, desktopSize.height)
        } else {
            shortEdge = 1080
        }
        // Screen Sharing delivers wheel ticks as roughly one point of
        // precise scrolling. Use more ticks for the same touch travel.
        let displayGain = max(shortEdge / 1080, 1)
        return min(displayGain * 10, 24)
    }

    /// Moves the zoomed image while two fingers drag it.
    public func panZoom(by delta: CGSize, in size: CGSize) {
        guard canPanZoom(in: size), !isCenteredTrackpad else { return }
        pan = clampedPan(
            CGSize(width: pan.width + delta.width, height: pan.height + delta.height),
            in: size
        )
    }

    /// Applies a pinch around the touches' midpoint. The remote point under
    /// `startFocal` stays under `currentFocal`, so the content follows fingers.
    public func applyPinch(
        scale: CGFloat,
        startZoom: CGFloat,
        startPan: CGSize,
        startFocal: CGPoint,
        currentFocal: CGPoint,
        in size: CGSize
    ) {
        guard let base = remoteImageRect(in: size) else { return }
        let bounds = zoomBounds(in: size)
        let newZoom = min(max(startZoom * scale, bounds.minimum), bounds.maximum)
        stopRecentering()
        if newZoom <= bounds.minimum * 1.001 {
            zoom = bounds.minimum
            pan = keyboardReference == nil ? .zero : trackpadPan(in: size)
            return
        }
        let center = CGPoint(x: base.midX, y: base.midY)
        let content = CGPoint(
            x: center.x + (startFocal.x - center.x - startPan.width) / startZoom,
            y: center.y + (startFocal.y - center.y - startPan.height) / startZoom
        )
        zoom = newZoom
        pan = clampedPan(
            CGSize(
                width: currentFocal.x - center.x - (content.x - center.x) * newZoom,
                height: currentFocal.y - center.y - (content.y - center.y) * newZoom
            ),
            in: size
        )
    }

    private func zoomBounds(in size: CGSize) -> (minimum: CGFloat, actual: CGFloat, maximum: CGFloat) {
        guard let base = remoteImageRect(in: size), let framebuffer = serverSize ?? framebufferSize else {
            return (1, 1, Self.maxLogicalZoom)
        }
        let reference = keyboardReference ?? size
        let minimum = min(reference.width / base.width, reference.height / base.height)
        // UIKit already measures the local canvas in logical points.
        let remoteScale = CGFloat(max(1, profile.controls.remoteScalePercent ?? 100)) / 100
        let actual = framebuffer.width / remoteScale / base.width
        #if os(iOS)
        let fill = max(reference.width / base.width, reference.height / base.height)
        return (minimum, actual, max(2 * minimum, fill, actual * Self.maxLogicalZoom))
        #else
        return (min(minimum, desktopSubfitZoom ?? minimum), actual, max(minimum, actual * Self.maxLogicalZoom))
        #endif
    }

    func isFitted(zoom value: CGFloat) -> Bool {
        value <= zoomBounds(in: canvasSize).minimum * 1.001
    }

    func canPanZoom(in size: CGSize) -> Bool {
        zoom > zoomBounds(in: size).minimum * 1.001
    }

    public func resetZoom() {
        #if os(macOS)
        desktopSubfitZoom = nil
        #endif
        setViewZoom(zoomBounds(in: canvasSize).minimum)
    }

    func showActualSize() {
        setViewZoom(zoomBounds(in: canvasSize).actual)
    }

    func toggleMobileZoom() {
        let fitted = isFitted(zoom: zoom)
        scaling = .fit
        setViewZoom(zoomBounds(in: canvasSize).minimum * (fitted ? 2 : 1))
        if fitted && !isObserving {
            stopRecentering()
            pan = trackpadPan(in: canvasSize)
            scheduleCurrentViewport()
        }
    }

    #if os(iOS)
    func zoomToFit() {
        scaling = .fit
        resetZoom()
    }

    func zoomToFill() {
        scaling = .fit
        guard let base = remoteImageRect(in: canvasSize) else {
            resetZoom()
            return
        }
        setViewZoom(max(canvasSize.width / base.width, canvasSize.height / base.height))
    }

    func zoomToActualSize() {
        scaling = .fit
        showActualSize()
    }
    #elseif os(macOS)
    func zoomToActualSize() {
        scaling = .fit
        guard let base = remoteImageRect(in: canvasSize),
              let framebuffer = serverSize ?? framebufferSize,
              canvasPixelWidth > 0 else {
            resetZoom()
            return
        }
        // The canvas is measured in points. Use its backing scale for 1:1
        // framebuffer pixels, including when the remote desktop is smaller.
        let displayScale = CGFloat(canvasPixelWidth) / canvasSize.width
        let nativeZoom = framebuffer.width / (base.width * displayScale)
        desktopSubfitZoom = nativeZoom < 1 ? nativeZoom : nil
        setViewZoom(nativeZoom)
    }
    #endif

    private func setViewZoom(_ newZoom: CGFloat) {
        stopRecentering()
        let bounds = zoomBounds(in: canvasSize)
        zoom = min(max(newZoom, bounds.minimum), bounds.maximum)
        if isCenteredTrackpad {
            recenterTrackpad(in: canvasSize)
        } else {
            pan = .zero
        }
        scheduleCurrentViewport()
    }

    private func constrainViewZoom(in size: CGSize) {
        let bounds = zoomBounds(in: size)
        zoom = min(max(zoom, bounds.minimum), bounds.maximum)
        if keyboardReference == nil && !isCenteredTrackpad && !canPanZoom(in: size) { pan = .zero }
    }

    /// Debounces a viewport subscription for the visible part of the image, so
    /// a pinch or pan settles before the server is re-asked.
    public func scheduleViewportUpdate(
        in size: CGSize, screenPixelWidth: CGFloat, renderBounds: CGRect? = nil,
        keyboardReference: CGSize? = nil
    ) {
        let changed = canvasSize != size || self.keyboardReference != keyboardReference
        let wasTyping = self.keyboardReference != nil
        if self.keyboardReference != keyboardReference { self.keyboardReference = keyboardReference }
        if changed {
            stopRecentering()
            if followsWindowSize { scheduleDesktopResize(size) }
        }
        constrainViewZoom(in: size)
        if changed && keyboardReference != nil && !isObserving {
            pan = trackpadPan(in: size)
        } else if changed && wasTyping && keyboardReference == nil {
            pan = isCenteredTrackpad ? trackpadPan(in: size) : clampedPan(pan, in: size)
        } else {
            recenterTrackpad(in: size)
        }
        canvasSize = size
        self.renderBounds = renderBounds ?? CGRect(origin: .zero, size: size)
        canvasPixelWidth = Int(max(1, screenPixelWidth.rounded()))
        scheduleCurrentViewport()
    }

    // While a projector is showing the full desktop, keep a single full-frame
    // subscription. The iPad still applies its own zoom and pan when drawing.
    @ObservationIgnored private var externalDisplayPixelWidth: Int?

    func setExternalDisplayPixelWidth(_ width: Int?) {
        guard externalDisplayPixelWidth != width else { return }
        externalDisplayPixelWidth = width
        scheduleCurrentViewport()
    }

    func scheduleCurrentViewport() {
        guard state.isConnected, serverSize != nil, canvasSize.width > 0, canvasSize.height > 0 else { return }
        // Coalesce motion without waiting for the gesture to end. Only
        // one request may be in progress, and the last position always wins.
        viewportDirty = true
        guard viewportTask == nil else { return }
        viewportTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, !Task.isCancelled else { return }
                viewportDirty = false
                await updateViewport()
                guard !Task.isCancelled else { return }
                if !viewportDirty {
                    viewportTask = nil
                    return
                }
            }
        }
    }

    private func updateViewport() async {
        let size = canvasSize
        guard let session,
              let displayed = displayedImageRect(in: size),
              displayed.width > 0, displayed.height > 0
        else { return }

        let visible = displayed.intersection(renderBounds)
        guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { return }

        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let normalized = externalDisplayPixelWidth != nil ? unit : CGRect(
            x: (visible.minX - displayed.minX) / displayed.width,
            y: (visible.minY - displayed.minY) / displayed.height,
            width: visible.width / displayed.width,
            height: visible.height / displayed.height
        ).intersection(unit)
        guard normalized.width > 0, normalized.height > 0 else { return }
        let pixelWidth = max(canvasPixelWidth, externalDisplayPixelWidth ?? 0)
        guard normalized != lastViewportRect || pixelWidth != lastViewportPixelWidth else { return }
        lastViewportRect = normalized
        lastViewportPixelWidth = pixelWidth
        await session.setViewport(normalized, screenPixelWidth: pixelWidth)
    }

    private func clampedPan(_ value: CGSize, in size: CGSize) -> CGSize {
        guard let base = remoteImageRect(in: size) else { return .zero }
        // When the image covers the viewport, keep its edges outside; when it
        // is smaller, let it move inside so a pinch can stay anchored between
        // the fingers instead of snapping back to the centre.
        let maxX = abs(base.width * zoom - size.width) / 2
        let maxY = abs(base.height * zoom - size.height) / 2
        return CGSize(
            width: min(max(value.width, -maxX), maxX),
            height: min(max(value.height, -maxY), maxY)
        )
    }

    private func queuePointer(_ events: [PointerEvent]) {
        guard !inputSuspended else { return }
        for event in events {
            inputQueue?.events.yield(.pointer(event))
            if event.action == .up { consumeModifiers() }
        }
        if !events.isEmpty { verifyAfterInput() }
    }

    func sendMousePointer(_ action: PointerAction, button: PointerButton, to point: CGPoint) {
        guard !inputSuspended else { return }
        remoteCursor = point
        inputQueue?.events.yield(.pointer(PointerEvent(action: action, button: button, x: point.x, y: point.y)))
        if action == .up { consumeModifiers() }
    }

    func sendMouseScroll(at point: CGPoint, x: Int32, y: Int32) {
        guard !inputSuspended else { return }
        remoteCursor = point
        inputQueue?.events.yield(.scroll(point, x, y))
    }

    private func releasePointerInput() {
        #if os(macOS)
        mouseInput.cancel()
        #endif
        endPress()
        endDrag()
        scrollRemainder = .zero
        lastHoverPixel = nil
    }

    /// Rect the remote framebuffer occupies inside the view, mirroring the
    /// canvas renderer's fit/fill layout.
    public func remoteImageRect(in size: CGSize) -> CGRect? {
        guard let framebufferSize = serverSize ?? self.framebufferSize,
              framebufferSize.width > 0, framebufferSize.height > 0,
              size.width > 0, size.height > 0
        else { return nil }

        let imageAspect = framebufferSize.width / framebufferSize.height
        let reference = keyboardReference ?? size
        let viewAspect = reference.width / reference.height
        let imageSize: CGSize
        switch scaling {
        case .stretch:
            imageSize = reference
        case .fit:
            imageSize = viewAspect > imageAspect
                ? CGSize(width: reference.height * imageAspect, height: reference.height)
                : CGSize(width: reference.width, height: reference.width / imageAspect)
        case .fill:
            imageSize = viewAspect > imageAspect
                ? CGSize(width: reference.width, height: reference.width / imageAspect)
                : CGSize(width: reference.height * imageAspect, height: reference.height)
        }
        return CGRect(
            x: (size.width - imageSize.width) / 2,
            y: (size.height - imageSize.height) / 2,
            width: imageSize.width,
            height: imageSize.height
        )
    }

    /// Rect the remote image occupies after the current zoom and pan.
    public func displayedImageRect(in size: CGSize) -> CGRect? {
        guard let base = remoteImageRect(in: size) else { return nil }
        let width = base.width * zoom
        let height = base.height * zoom
        return CGRect(
            x: base.midX + pan.width - width / 2,
            y: base.midY + pan.height - height / 2,
            width: width,
            height: height
        )
    }


    private func normalized(_ point: CGPoint, in size: CGSize) -> CGPoint {
        guard let rect = displayedImageRect(in: size), rect.width > 0, rect.height > 0 else {
            return CGPoint(x: 0.5, y: 0.5)
        }
        return Self.normalized(point, in: rect)
    }

    static func normalized(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(max((point.x - rect.minX) / rect.width, 0), 1),
            y: min(max((point.y - rect.minY) / rect.height, 0), 1)
        )
    }

    private func makeCursorImage(_ shape: RemoteCursorShape) -> CGImage? {
        guard !shape.isEmpty,
              shape.bgraPixels.count >= shape.width * shape.height * 4,
              let provider = CGDataProvider(data: shape.bgraPixels as CFData)
        else { return nil }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
            .union(.byteOrder32Little)
        return CGImage(
            width: shape.width,
            height: shape.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: shape.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    // MARK: - Keyboard input

    private func acceptsKeyboardText(_ text: String) -> Bool {
        if profile.usesMacHighPerformance, hpLocalIME, keyboardModifiers.isEmpty,
           !["\r", "\n", "\t"].contains(text) {
            if (nativeCanvas as? any HPTextTarget)?.pasteCommit(text) != true {
                showMessage(String(localized: "Could not send text. Release modifiers or try a shorter message."))
            }
            return false
        }
        if profile.usesMacHighPerformance && !text.unicodeScalars.allSatisfy(\.isASCII) {
            clearStickyModifiers()
            showMessage(String(localized: "Enable Local Input Method to send composed text."))
            return false
        }
        guard profile.usesSpice, !text.unicodeScalars.allSatisfy(\.isASCII) else { return true }
        clearStickyModifiers()
        let message = clipboardAvailable
            ? NSLocalizedString("SPICE cannot type this text. Use Send Local Clipboard instead.", comment: "SPICE keyboard")
            : NSLocalizedString("SPICE cannot type this text. Clipboard transfer requires a SPICE guest agent.", comment: "SPICE keyboard")
        showMessage(message)
        return false
    }

    public func type(_ text: String) {
        guard typingPreview == nil, !text.isEmpty, acceptsInput, acceptsKeyboardText(text) else { return }
        verifyAfterInput()
        if !keyboardModifiers.isEmpty, let first = text.unicodeScalars.first {
            // The accessory modifiers apply to one remote key, even when an
            // input method commits multiple characters in the same callback.
            sendKey(.text(String(first)))
            let remaining = String(text.unicodeScalars.dropFirst())
            if !remaining.isEmpty {
                inputQueue?.events.yield(.key(RemoteKeyEvent(key: .text(remaining))))
            }
        } else {
            inputQueue?.events.yield(.key(RemoteKeyEvent(key: .text(text))))
        }
    }

    public func sendKey(_ key: RemoteKey, extraModifiers: RemoteModifiers = []) {
        guard typingPreview == nil, acceptsInput else { return }
        if case .text(let text) = key, !acceptsKeyboardText(text) { return }
        verifyAfterInput()
        let modifiers = keyboardModifiers.union(extraModifiers).subtracting(sentModifiers)
        inputQueue?.events.yield(.key(RemoteKeyEvent(key: key, modifiers: modifiers)))
        consumeModifiers()
    }

    /// A menu command has an exact chord, independent of the accessory row's sticky modifiers.
    func sendCommand(_ command: RemoteDesktopCommand) {
        guard acceptsInput else { return }
        verifyAfterInput()
        clearStickyModifiers()
        inputQueue?.events.yield(.key(command.event))
    }

    private func syncModifiers() {
        let desired = keyboardModifiers.union(physicalModifiers)
        guard desired != sentModifiers else { return }
        let keys: [RemoteModifiers] = [.control, .option, .shift, .command]
        for key in keys.reversed() where sentModifiers.contains(key) && !desired.contains(key) {
            inputQueue?.events.yield(.modifier(key, false))
        }
        for key in keys where desired.contains(key) && !sentModifiers.contains(key) {
            inputQueue?.events.yield(.modifier(key, true))
        }
        sentModifiers = desired
    }

    func setPhysicalModifiers(_ flags: RemoteModifiers) {
        physicalModifiers = acceptsInput && sceneIsActive ? flags : []
        syncModifiers()
    }

    func beginModifier(_ key: RemoteModifiers, at now: TimeInterval) {
        guard acceptsInput, sceneIsActive, typingPreview == nil else { return }
        let last = lastModifierTap.removeValue(forKey: key)
        if keyboardModifiers.contains(key) {
            if let last, now - last <= 0.3 { lockedModifiers.insert(key) }
            else {
                keyboardModifiers.remove(key)
                lockedModifiers.remove(key)
            }
        } else {
            pressedModifiers.insert(key)
            keyboardModifiers.insert(key)
        }
        syncModifiers()
    }

    func endModifier(_ key: RemoteModifiers, at now: TimeInterval, tap: Bool) {
        guard pressedModifiers.remove(key) != nil else { return }
        if usedWhilePressed.remove(key) == nil && tap { lastModifierTap[key] = now }
        else { keyboardModifiers.remove(key); syncModifiers() }
    }

    public func toggleStickyModifier(_ modifier: RemoteModifiers) {
        let now = ProcessInfo.processInfo.systemUptime
        beginModifier(modifier, at: now)
        endModifier(modifier, at: now, tap: true)
    }

    private func consumeModifiers() {
        guard !keyboardModifiers.isEmpty else { return }
        usedWhilePressed.formUnion(pressedModifiers)
        keyboardModifiers.formIntersection(lockedModifiers.union(pressedModifiers))
        lastModifierTap.removeAll()
        syncModifiers()
    }

    public func clearStickyModifiers() {
        keyboardModifiers = []
        pressedModifiers = []
        usedWhilePressed = []
        lockedModifiers = []
        physicalModifiers = []
        lastModifierTap.removeAll()
        didScrollWithModifier = false
        syncModifiers()
    }

    public func setKeyboardActive(_ active: Bool) {
        isKeyboardActive = active
        if active {
            isKeyboardActive = true
        }
    }

    public func toggleKeyboard() {
        isKeyboardActive.toggle()
    }

    // MARK: - Clipboard

    private var canTypePreview: Bool {
        sceneIsActive && acceptsInput && !isStopping && inputQueue != nil
    }

    func previewKeyboardTyping() {
        guard !profile.usesSpice else { return }
        guard canTypePreview, typingPreview == nil else { return }
        isKeyboardActive = false
        clearStickyModifiers()
        let text = readClipboard() ?? ""
        guard canTypePreview else { return }
        typingPreview = KeyboardTypingPreview(text: text)
    }

    func cancelKeyboardTyping() {
        typingPreview = nil
        isTypingPreview = false
    }

    func confirmKeyboardTyping(id: UUID, text: String) {
        guard canTypePreview, typingPreview?.id == id, !isTypingPreview, let inputQueue,
              let plan = try? KeyboardTypingPlan(text) else { return }
        clearStickyModifiers()
        verifyAfterInput()
        isTypingPreview = true
        let batch = RemoteTypingBatch(plan: plan, isCurrent: { [weak self] in
            guard let self else { return false }
            return self.canTypePreview && self.typingPreview?.id == id && self.isTypingPreview
        }, finish: { [weak self] sent in
            guard let self, self.typingPreview?.id == id else { return }
            self.cancelKeyboardTyping()
            if !sent { self.showMessage(NSLocalizedString("Keyboard input stopped.", comment: "Typing failed")) }
        })
        guard case .enqueued = inputQueue.events.yield(.typing(batch)) else {
            batch.finish(false)
            return
        }
    }

    private func cancelClipboardFetch() {
        fetchTask?.cancel()
        fetchTask = nil
    }

    private func resetClipboard() {
        clipboardGeneration &+= 1
        cancelKeyboardTyping()
        cancelClipboardFetch()
        latestRemoteText = nil
        clipboardChangeCount = nil
    }

    public func setClipboardSharing(_ enabled: Bool) {
        guard canShareClipboard else { return }
        clipboardGeneration &+= 1
        let generation = clipboardGeneration
        sharedClipboard = enabled
        clipboardChangeCount = enabled ? readClipboardChangeCount() : nil
        guard let session else { return }
        Task {
            // Losing agent capabilities cancels queued text, but a pending
            // preference change must still reach this transport on reattach.
            guard sharedClipboard == enabled else { return }
            do {
                try await session.setClipboardSharing(enabled)
            } catch {
                guard generation == clipboardGeneration else { return }
                if profile.usesSpice { sharedClipboard = false }
                showMessage(NSLocalizedString("Could not update clipboard sharing.", comment: "Clipboard toast"))
            }
        }
    }

    private func shareLocalClipboardIfNeeded() {
        guard shouldWatchClipboard, sceneIsActive, let session,
              let text = readClipboard(), !text.isEmpty else { return }
        let generation = clipboardGeneration
        Task {
            guard generation == clipboardGeneration, shouldWatchClipboard, sceneIsActive else { return }
            try? await session.sendClipboard(text, automatic: true)
        }
    }

    /// Poll the change counter only while the session scene is active. Starting
    /// a new session skips existing text. Resuming detects changes since it was active.
    func watchLocalClipboard() async {
        while !Task.isCancelled, shouldWatchClipboard, sceneIsActive {
            let current = readClipboardChangeCount()
            if let previous = clipboardChangeCount, current != previous {
                shareLocalClipboardIfNeeded()
            }
            clipboardChangeCount = current
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
        }
    }

    public func sendLocalClipboard() {
        guard clipboardAvailable, sceneIsActive, state.isConnected, !isObserving, let session else { return }
        guard let text = readClipboard(), !text.isEmpty else {
            showMessage(NSLocalizedString("The local clipboard has no readable text, or clipboard access is unavailable.", comment: "Clipboard toast"))
            return
        }
        let generation = clipboardGeneration
        Task {
            guard generation == clipboardGeneration, clipboardAvailable, sceneIsActive, !isObserving else { return }
            do {
                try await session.sendClipboard(text, automatic: false)
            } catch let error as RemoteSessionFailure where error.kind == .invalidInput {
                let message = profile.usesSpice
                    ? NSLocalizedString("The SPICE guest agent rejected the text. Check its size and encoding.", comment: "Clipboard text rejected")
                    : NSLocalizedString("Check the text size and encoding. Classic VNC clipboards only support Latin-1.", comment: "Clipboard text rejected")
                showMessage(message)
            } catch {
                showMessage(NSLocalizedString("Could not send clipboard text.", comment: "Clipboard toast"))
            }
        }
    }

    public func fetchRemoteClipboard() {
        guard clipboardAvailable, sceneIsActive, state.isConnected, let session else { return }
        if nativeCanvas != nil {
            // The native clipboard validates its foreground generation and writes the reply.
            Task { _ = try? await session.requestClipboard() }
            return
        }
        fetchTask?.cancel()
        fetchTask = Task {
            defer { if !Task.isCancelled { fetchTask = nil } }
            do {
                try Task.checkCancellation()
                let requested = try await session.requestClipboard()
                try Task.checkCancellation()
                if requested {
                    // The clipboard event cancels this timeout, including a reply
                    // that arrived while the native call was still returning.
                    try await Task.sleep(for: .seconds(5))
                    showMessage(NSLocalizedString("No clipboard text received.", comment: "Clipboard toast"))
                } else if let latestRemoteText {
                    writeClipboard(latestRemoteText)
                } else {
                    showMessage(NSLocalizedString("Copy text on the remote computer first.", comment: "Clipboard toast"))
                }
            } catch {
                guard !Task.isCancelled else { return }
                showMessage(NSLocalizedString("Could not request remote clipboard.", comment: "Clipboard toast"))
            }
        }
    }

    // MARK: - SPICE playback and guest-agent upload

    func setSpiceAudio(_ enabled: Bool) {
        guard state.isConnected, supportsSpiceAudio, !changingSpiceAudio,
              spiceAudioEnabled != enabled, let session else { return }
        changingSpiceAudio = true
        spiceAudioTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await session.setSpiceAudio(enabled)
            } catch {
                guard !Task.isCancelled, let self else { return }
                spiceAudioEnabled = false
                showMessage(NSLocalizedString("Could not change SPICE audio playback.", comment: "Playback failure"))
            }
            guard !Task.isCancelled, let self else { return }
            changingSpiceAudio = false
            spiceAudioTask = nil
        }
    }

    func sendSelectedSpiceFile(_ urls: [URL], context: UUID?) {
        guard profile.usesSpice, context == spiceUploadContext, urls.count == 1, let file = urls.first,
              file.isFileURL, state.isConnected, supportsFileUpload, !isObserving,
              !sendingSpiceFile, let session else { return }
        let name = file.lastPathComponent
        uploadFileName = name
        uploadFraction = nil
        activeUploads = 1
        spiceUploadTask = Task { [weak self] in
            let accepted: Bool
            do {
                try Task.checkCancellation()
                try await session.sendSpiceFile(file)
                accepted = true
            } catch {
                accepted = false
            }
            guard let self, context == self.spiceUploadContext else { return }
            defer { pauseBackgroundStream() }
            spiceUploadTask = nil
            activeUploads = 0
            clearUploadState()
            if Task.isCancelled {
                showMessage(NSLocalizedString("Upload canceled.", comment: "SPICE file transfer"))
            } else if accepted {
                sentFiles.insert(SessionTransferItem(
                    name: name, folder: NSLocalizedString("SPICE guest", comment: "Transfer destination")
                ), at: 0)
                showMessage(NSLocalizedString("File sent to the SPICE guest.", comment: "SPICE file transfer"))
            } else {
                showMessage(NSLocalizedString("The SPICE upload failed. Choose a regular file and check the guest agent.", comment: "SPICE file transfer"))
            }
        }
    }

    func cancelSpiceUpload() {
        spiceUploadTask?.cancel()
    }

    private func invalidateSpiceUpload() {
        guard profile.usesSpice else { return }
        spiceUploadContext = UUID()
        cancelSpiceUpload()
        spiceUploadTask = nil
        activeUploads = 0
        clearUploadState()
    }

    // MARK: - File transfer

    /// Sends files dropped onto the remote screen. The transport announces the
    /// drag first and uploads once the server answers with a destination.
    public func uploadFiles(_ urls: [URL]) {
        guard !profile.usesSpice, state.isConnected, supportsFileUpload, !isObserving, !urls.isEmpty, let session else { return }
        if urls.count == 1 {
            let name = urls[0].lastPathComponent
            uploadFileName = name.isEmpty
                ? NSLocalizedString("file", comment: "Fallback file name")
                : name
        } else {
            uploadFileName = String(
                format: NSLocalizedString("%lld files", comment: "Upload label for several files"),
                urls.count
            )
        }
        activeUploads += 1
        uploadFraction = nil
        Task { await session.uploadFiles(urls) }
    }

    private func clearUploadState() {
        uploadFileName = nil
        uploadFraction = nil
    }

    /// Downloads one remote POSIX path into the local Downloads folder. The
    /// transport reports progress and completion as events.
    public func download(remotePath: String) {
        guard state.isConnected, supportsFileDownload, let session else { return }
        let path = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        downloadFileName = Self.fileName(inRemotePath: path)
        downloadFraction = nil
        activeDownloads += 1
        Task { await session.download(remotePath: path) }
    }

    private static func fileName(inRemotePath path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let name = (trimmed as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    private func clearDownloadProgressIfIdle() {
        guard activeDownloads == 0, promiseDownloads.isEmpty else { return }
        downloadFileName = nil
        downloadFraction = nil
    }

    private func resetTransferProgress() {
        lastTransferProgressAt = nil
        lastDownloadProgressBytes = 0
        activeUploads = 0
        activeDownloads = 0
        promiseDownloads.removeAll()
        clearUploadState()
        clearDownloadProgressIfIdle()
    }

    func recordReceivedFiles(_ urls: [URL]) {
        receivedFiles.insert(contentsOf: urls.map {
            SessionTransferItem(name: $0.lastPathComponent, folder: $0.deletingLastPathComponent().path, url: $0)
        }, at: 0)
        showMessage(NSLocalizedString("Download complete. Open File Transfers to view saved items.", comment: "Transfer toast"))
    }

    // MARK: - Drag out

    /// Asks the remote server for the files on its drag pasteboard. The caller
    /// (macOS drag source) turns them into file promises.
    public func beginDragOut() async -> [RemoteFile] {
        guard state.isConnected, supportsFileDownload, let session else { return [] }
        return await session.beginDragOut()
    }

    /// Materialises one remote drag item in `directory` for a file promise.
    /// The transfer reports progress through the normal download status.
    public func downloadRemoteFile(
        _ file: RemoteFile,
        toDirectory directory: URL
    ) async throws -> URL {
        guard state.isConnected, let session else {
            throw RemoteTransferError.notConnected
        }
        guard supportsFileDownload else { throw RemoteTransferError.unsupported }
        downloadFileName = file.name
        downloadFraction = nil
        let id = UUID()
        promiseDownloads.insert(id)
        defer {
            promiseDownloads.remove(id)
            clearDownloadProgressIfIdle()
            pauseBackgroundStream()
        }
        return try await session.download(remotePath: file.path, toDirectory: directory)
    }

    // MARK: - Session controls

    public func toggleObserveMode() {
        guard canToggleObserveMode else { return }
        cancelDisconnectConfirmation()
        if !isObserving {
            releasePointerInput()
            clearStickyModifiers()
        }
        isObserving.toggle()
        store?.rememberObserveMode(isObserving, for: profile.id)
        if profile.usesSpice {
            resetClipboard()
            invalidateSpiceUpload()
        }
        if isObserving {
            stopRecentering()
        } else {
            recenterTrackpad(in: canvasSize)
        }
        inputQueue?.events.yield(.observe(isObserving))
        if profile.usesSunshine { gamepads.update(self) }
    }

    public func setCursorMode(_ mode: CursorMode) {
        stopRecentering()
        cursorMode = mode
        store?.setCursorMode(mode, for: profile)
        dragAnchor = nil
        if canvasSize.width > 0, canvasSize.height > 0 {
            if isCenteredTrackpad {
                recenterTrackpad(in: canvasSize)
            } else {
                pan = canPanZoom(in: canvasSize) ? clampedPan(pan, in: canvasSize) : .zero
            }
            scheduleCurrentViewport()
        }
    }

    func setFrameUpdatePolicy(_ policy: FrameUpdatePolicy) {
        guard state.isConnected, frameUpdateMode != nil, frameUpdatePolicy != policy,
              let session, !changingFrameUpdatePolicy else { return }
        changingFrameUpdatePolicy = true
        Task {
            defer { changingFrameUpdatePolicy = false }
            do {
                let mode = try await session.setFrameUpdatePolicy(policy)
                guard state.isConnected else { return }
                if isAppleRemote { frameUpdateMode = mode }
                frameUpdatePolicyOverride = policy
                store?.setFrameUpdatePolicy(policy, for: profile.id)
            } catch {
                showMessage(NSLocalizedString("Could not change frame update mode.", comment: "Frame update mode"))
            }
        }
    }

    private func updateSpiceResizeSupport() {
        supportsDesktopResize = spiceResize && spiceLayoutAllowsResize
        if !supportsDesktopResize { cancelDesktopResize() }
    }

    private func invalidateResizeRequest() {
        resizeTask?.cancel()
        resizeTask = nil
        resizingDesktop = false
        pendingWindowSize = nil
    }

    private func cancelDesktopResize() {
        showResolutionInput = false
        followsWindowSize = false
        invalidateResizeRequest()
    }

    func keepDesktopSize() {
        // VNC must drain an outstanding SetDesktopSize reply. SPICE can cancel
        // its waiter, independently of any already sent guest configuration.
        if !profile.usesSpice && resizingDesktop {
            showResolutionInput = false
            followsWindowSize = false
            pendingWindowSize = nil
            return
        }
        cancelDesktopResize()
    }

    func followWindowSize() {
        guard state.isConnected, !isObserving, supportsDesktopResize, !resizingDesktop else { return }
        followsWindowSize = true
        scheduleDesktopResize(canvasSize)
    }

    private func scheduleDesktopResize(_ size: CGSize) {
        if !resizingDesktop {
            resizeTask?.cancel()
            resizeTask = nil
        }
        guard (!profile.usesSpice || sceneIsActive), size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else {
            pendingWindowSize = nil
            return
        }
        // Use logical points, independent of local pinch zoom and screen pixel density.
        pendingWindowSize = CGSize(width: min(4096, max(320, size.width.rounded())),
                                   height: min(4096, max(200, size.height.rounded())))
        guard !resizingDesktop else { return }
        resizeTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            guard let self, !Task.isCancelled, self.followsWindowSize, let target = self.pendingWindowSize else { return }
            pendingWindowSize = nil
            resizeDesktop(width: Int(target.width), height: Int(target.height), automatic: true)
        }
    }

    func resizeDesktop(width: Int, height: Int, automatic: Bool = false) {
        guard state.isConnected, !isObserving, supportsDesktopResize, !resizingDesktop,
              !profile.usesSpice || sceneIsActive,
              let session, DesktopResolution.valid(width, height) else { return }
        if !automatic { keepDesktopSize() }
        guard serverSize != CGSize(width: width, height: height) else { return }
        resizingDesktop = true
        resizeTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let accepted = try? await session.setDesktopSize(width: UInt16(width), height: UInt16(height))
            guard !Task.isCancelled, let self else { return }
            self.resizingDesktop = false
            resizeTask = nil
            let target = pendingWindowSize
            pendingWindowSize = nil
            if accepted != true {
                keepDesktopSize()
                showMessage(NSLocalizedString("The server did not confirm the requested resolution.", comment: "VNC"))
            } else if followsWindowSize, let target, target != CGSize(width: width, height: height) {
                scheduleDesktopResize(target)
            }
        }
    }

    func setQuality(_ quality: ConnectionQuality) {
        guard !profile.usesSpice else { return }
        guard state.isConnected, let session, self.quality != quality, !changingQuality else { return }
        changingQuality = true
        Task {
            defer { changingQuality = false }
            do {
                try await session.setQuality(quality)
                qualityOverride = quality
                store?.setQuality(quality, for: profile.id)
            } catch {
                showMessage(NSLocalizedString("Could not change picture quality.", comment: "Picture quality"))
            }
        }
    }

    public func setScaling(_ mode: RemoteContentMode) {
        #if os(macOS)
        desktopSubfitZoom = nil
        #endif
        scaling = mode
        setViewZoom(1)
    }

    func requestCurtainMode(_ enabled: Bool) {
        guard state.isConnected, !isObserving, supportsCurtainMode, let session else { return }
        Task { await session.requestCurtainMode(enabled) }
    }

    public func selectDisplay(_ id: Int?) {
        guard id == nil || displays.contains(where: { $0.id == id }) else { return }
        switchDisplay(to: id, userInitiated: true)
    }

    private func resetDisplaySelection() {
        displaySelectionTask?.cancel()
        displaySelectionTask = nil
        pendingDisplayRestore = nil
        selectedDisplayID = nil
        displays = []
        spiceLayoutAllowsResize = true
    }

    private func reconcileDisplaySelection() {
        guard state.isConnected, !isSwitchingDisplay else { return }
        if let selectedDisplayID, !displays.contains(where: { $0.id == selectedDisplayID }) {
            self.selectedDisplayID = nil
            switchDisplay(to: nil, userInitiated: false)
        } else if let id = pendingDisplayRestore, displays.contains(where: { $0.id == id }) {
            pendingDisplayRestore = nil
            switchDisplay(to: id, userInitiated: false)
        }
    }

    private func switchDisplay(to id: Int?, userInitiated: Bool) {
        guard let session, state.isConnected, !isSwitchingDisplay else { return }
        if userInitiated {
            pendingDisplayRestore = nil
            if id == selectedDisplayID {
                store?.setPreferredDisplay(id, for: profile.id)
                return
            }
        }
        previewRecorder.flush()
        previewRecorder.reset()
        displaySelectionTask = Task { [weak self] in
            do {
                try await session.selectDisplay(id)
                guard let self, !Task.isCancelled else { return }
                selectedDisplayID = id
                lastViewportRect = nil
                scheduleCurrentViewport()
                if userInitiated {
                    store?.setPreferredDisplay(id, for: profile.id)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                if userInitiated {
                    showMessage(String(
                        format: NSLocalizedString("Could not switch display: %@", comment: "Display switch error"),
                        error.localizedDescription
                    ))
                }
            }
            guard let self, !Task.isCancelled else { return }
            displaySelectionTask = nil
            reconcileDisplaySelection()
        }
    }

    public func toggleChrome() {
        showsChrome.toggle()
    }

    public func grabScreenshot() {
        guard state.isConnected, let image = renderer.snapshot() else {
            showMessage(NSLocalizedString("No remote frame to capture.", comment: "Screenshot toast"))
            return
        }
        PlatformScreenshot.save(image) { [weak self] saved in
            guard let self else { return }
            if !saved {
                PlatformClipboard.setImage(image)
            }
            #if os(iOS)
            let message = saved
                ? "Screenshot saved to Photos."
                : "Screenshot copied to clipboard."
            #else
            let message = "Screenshot copied to clipboard."
            #endif
            self.showMessage(NSLocalizedString(message, comment: "Screenshot toast"))
        }
    }

    #if os(macOS)
    public func saveScreenshotAs() {
        guard state.isConnected, let image = renderer.snapshot() else {
            showMessage(NSLocalizedString("No remote frame to capture.", comment: "Screenshot toast"))
            return
        }
        Task {
            do {
                if let url = try await PlatformScreenshot.saveAsPNG(image) {
                    showMessage(String(
                        format: NSLocalizedString("Screenshot saved to %@.", comment: "Screenshot toast"),
                        url.path
                    ))
                }
            } catch {
                showMessage(String(
                    format: NSLocalizedString("Could not save screenshot: %@", comment: "Screenshot error"),
                    error.localizedDescription
                ))
            }
        }
    }
    #endif

    public func clearMessages() {
        clipboardMessage = nil
        messageTask?.cancel()
        messageTask = nil
    }

    private func showMessage(_ text: String) {
        clipboardMessage = text
        messageTask?.cancel()
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.clipboardMessage = nil
        }
    }
}

extension SessionViewModel {
    var trafficSession: (any RemoteSessionProtocol)? { profile.usesSunshine ? nil : session }
    var diagnosticsSession: (any RemoteSessionProtocol)? { profile.usesVNC ? session : nil }
}
