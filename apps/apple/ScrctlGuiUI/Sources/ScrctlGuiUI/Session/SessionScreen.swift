import ScrctlGuiCanvas
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Service for a transport that presents directly to the shared canvas.
@MainActor
public protocol NativeCanvasSessionService: RemoteSessionService {
    var canRemember: Bool { get }
    var tunnelRevision: UUID? { get }
}

@MainActor
public protocol HPPictureTarget: AnyObject {
    func refreshPicture() -> Bool
}

@MainActor
public protocol HPTextTarget: AnyObject {
    var localIME: Bool { get set }
    func pasteCommit(_ text: String) -> Bool
}

public enum HPTextRecord {
    public static func encode(_ text: String) -> Data? {
        let bytes = text.utf8
        guard (1...4088).contains(bytes.count), !bytes.contains(0) else { return nil }
        return Data([6, 0, 0, 0, 0, 0, UInt8(bytes.count >> 8), UInt8(truncatingIfNeeded: bytes.count)]) + Data(bytes)
    }
}

/// A transport that renders directly into the session's Metal canvas.
@MainActor
public protocol NativeCanvasSession: AnyObject, RemoteSessionProtocol {
    func bind(_ renderer: RemoteCanvasRenderer, synchronize: @escaping @MainActor (Bool, Bool) -> Void)
}

#if os(macOS)
@MainActor
public protocol DesktopNativeCanvasSession: NativeCanvasSession {
    func inputOverlay(imageRect: CGRect) -> AnyView
    func canvasResized(_ size: CGSize)
}
#endif

extension SessionScreen {
    private var hasDesktopOverlay: Bool {
        #if os(macOS)
        model.nativeCanvas is any DesktopNativeCanvasSession
        #else
        false
        #endif
    }
}

public struct SessionScreen: View {
    @Environment(ConnectionStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(AppLock.self) private var appLock: AppLock?
    #endif

    private var sessionPhase: ScenePhase {
        #if os(iOS)
        // Face ID can keep a foreground scene covered after it becomes active.
        if scenePhase == .active && appLock?.isLocked == true { return .inactive }
        #endif
        return scenePhase
    }
    @Environment(\.displayScale) private var displayScale
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private let model: SessionViewModel
    private let onClose: () -> Void
    private let toolbarBottomSpacing: CGFloat = 8

    @State private var presentedChallenge: RemoteFailureKind?
    @State private var isDropTargeted = false
    @State private var showingUploadPicker = false
    @State private var spiceUploadContext: UUID?
    @State private var showingDownloadDialog = false
    @State private var downloadPath = ""
    @State private var appliedChromeDefault = false
    @State private var pinchStart: (zoom: CGFloat, pan: CGSize, focal: CGPoint)?
    @State private var pressIndicator: PressIndicator?
    @AppStorage("session.restore.x") private var restoreX = 1.0
    @AppStorage("session.restore.y") private var restoreY = 1.0
    @GestureState private var restoreDrag: CGSize = .zero
    @State private var toolbarDrag: CGPoint?
    @State private var previewDock: ToolbarDock?
    @GestureState private var draggingToolbar = false
    @State private var toolbarSize: CGSize = .zero
    @State private var showsDiagnostics = false
    @State private var detailedDiagnostics = false
    @State private var diagnosticsPosition: DiagnosticsPanelLayout.Position = .automatic

    #if os(macOS)
    @FocusState private var keyboardFocused: Bool
    #elseif os(iOS)
    @State private var softwareKeyboardVisible = false
    @State private var unobscuredSize = CGSize.zero
    @State private var fitInsets = EdgeInsets()
    @State private var orientationRevision = 0
    #endif

    public init(
        model: SessionViewModel,
        onClose: @escaping () -> Void = {}
    ) {
        self.model = model
        self.onClose = onClose
    }

    public var body: some View {
        @Bindable var model = model
        sessionLayers
        .background(Theme.Colors.canvas)
        .overlay(alignment: .topLeading) {
            if model.state.isConnected, (model.showsTraffic || showsDiagnostics), let session = model.trafficSession {
                #if os(iOS)
                GeometryReader { proxy in
                    DiagnosticsPanelLayout(
                        image: model.displayedImageRect(in: proxy.size), position: diagnosticsPosition
                    ) {
                        infoPanels(session)
                        .padding(8)
                    }
                }
                .padding(toolbarInsets)
                .animation(.easeInOut(duration: 0.2), value: atFit)
                .allowsHitTesting(false)
                #else
                infoPanels(session)
                    .padding(8)
                    .allowsHitTesting(false)
                #endif
            }
        }
        #if os(iOS)
        .statusBarHidden(!atFit && model.state.isConnected)
        .persistentSystemOverlays(!atFit && model.state.isConnected ? .hidden : .automatic)
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { _ in
            fitInsets = PhoneCanvasArea.fittedInsets(direction: layoutDirection)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            orientationRevision &+= 1
        }
        .task(id: orientationRevision) {
            // A 180 degree flip changes the notch side without changing the size.
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            fitInsets = PhoneCanvasArea.fittedInsets(direction: layoutDirection)
        }
        .modifier(SessionExternalDisplay(model: model))
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            if model.isKeyboardActive { softwareKeyboardVisible = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            guard softwareKeyboardVisible else { return }
            softwareKeyboardVisible = false
            model.setKeyboardActive(false)
        }
        #endif
        #if os(macOS)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        #else
        .dropDestination(for: URL.self) { urls, _ in
            handleDrop(urls: urls)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        #endif
        .task(id: sessionPhase == .active && model.shouldWatchClipboard) {
            if sessionPhase == .active { await model.watchLocalClipboard() }
        }
        .onAppear {
            if !appliedChromeDefault {
                appliedChromeDefault = true
                model.showsChrome = settings.settings.showToolbarOnLaunch
            }
            model.handleScenePhase(sessionPhase)
            model.start(store: store)
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model.flushSessionPreview()
        }
        #endif
        .onDisappear {
            model.stop()
        }
        .onChange(of: sessionPhase) { _, phase in
            model.handleScenePhase(phase)
        }
        .onChange(of: model.acceptsGamepads, initial: true) { _, _ in
            if model.profile.usesSunshine { model.gamepads.update(model) }
        }
        .onChange(of: model.state, initial: true) { _, state in
            if let challenge = model.credentialChallenge {
                presentedChallenge = challenge
            } else if state.isConnected || state.isTerminal {
                presentedChallenge = nil
            }
        }
        .sheet(isPresented: Binding(
            get: { presentedChallenge != nil },
            set: { if !$0 { presentedChallenge = nil } }
        )) {
            authenticationSheet
        }
        .alert(
            "Disconnect from “\(model.profile.name)”?",
            isPresented: $model.showingDisconnectRequest,
            presenting: model.disconnectRequest
        ) { request in
            Button("Disconnect", role: .destructive) {
                if model.confirmDisconnect(request) { onClose() }
            }
            Button("Cancel", role: .cancel) { model.cancelDisconnectConfirmation() }
        } message: { request in
            Text(request.message)
        }
        .sheet(item: Binding(
            get: { model.typingPreview },
            set: { if $0 == nil { model.cancelKeyboardTyping() } }
        )) { preview in
            KeyboardTypingSheet(model: model, preview: preview)
        }
        #if os(macOS)
        .modifier(DesktopResolutionPrompt(model: model))
        #endif
        .sheet(isPresented: $model.showsFileTransfers) {
            SessionFileTransfers(model: model)
        }
        .fileImporter(isPresented: $showingUploadPicker, allowedContentTypes: [.item],
                      allowsMultipleSelection: !model.profile.usesSpice) { result in
            defer { spiceUploadContext = nil }
            guard case .success(let urls) = result else { return }
            if model.profile.usesSpice {
                model.sendSelectedSpiceFile(urls, context: spiceUploadContext)
            } else {
                model.uploadFiles(urls)
            }
        }
        .alert("Download Remote File", isPresented: $showingDownloadDialog) {
            TextField("/path/on/remote/computer", text: $downloadPath)
            Button("Download") {
                let path = downloadPath.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !path.isEmpty else { return }
                model.download(remotePath: path)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enter the POSIX path of a file on the remote computer. You can find its save location in File Transfers.")
        }
    }

    @ViewBuilder
    private var authenticationSheet: some View {
        if let challenge = presentedChallenge {
            CredentialPrompt(
                endpoint: model.profile.endpoint, challenge: challenge, isSpice: model.profile.usesSpice,
                isProxmox: model.profile.usesProxmox, isConnecting: model.credentialChallenge == nil,
                isAwaitingMacPermission: model.isAwaitingMacPermission,
                username: model.loginUsername, remember: model.rememberLogin,
                onConnect: model.submitCredentials,
                onRequestPermission: model.requestMacGuestAccess,
                onCancel: {
                    presentedChallenge = nil
                    closeSession()
                },
                isHighPerformance: model.profile.usesMacHighPerformance,
                hpCanRemember: model.nativeService?.canRemember == true,
                savedAccounts: store.connections, host: model.profile.trimmedHost
            )
            .interactiveDismissDisabled()
        }
    }

    private func infoPanels(_ session: any RemoteSessionProtocol) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.showsTraffic {
                TrafficPanel(reported: { await session.hpReportedKbps() }) { await session.trafficBytes() }
            }
            if showsDiagnostics, model.diagnosticsSession != nil {
                #if os(iOS)
                SessionDiagnosticsPanel(session: session, renderer: model.renderer, mode: model.frameUpdateMode, detailed: detailedDiagnostics)
                #else
                SessionDiagnosticsPanel(session: session, renderer: model.renderer, mode: model.frameUpdateMode)
                #endif
            }
        }
    }

    @ViewBuilder
    private var sessionInput: some View {
        #if os(macOS)
        if let native = model.nativeCanvas as? any DesktopNativeCanvasSession {
            GeometryReader { proxy in
                if model.state.isConnected, let rect = model.displayedImageRect(in: proxy.size) {
                    native.inputOverlay(imageRect: rect)
                        .onChange(of: proxy.size, initial: true) { _, size in native.canvasResized(size) }
                }
            }
            .clipped()
        } else {
            sharedInput
        }
        #else
        sharedInput
        #endif
    }

    private var sharedInput: some View {
        pointerSurface
            .id(model.inputGeneration)
            .allowsHitTesting(model.state.isConnected && model.frameSize != nil && !model.inputSuspended)
    }

    private var sessionLayers: some View {
        ZStack {
            Theme.Colors.canvas
                .ignoresSafeArea()

            #if os(iOS)
            // Measure the same container without the IME, including after rotation.
            Color.clear
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { unobscuredSize = $0 }
                .ignoresSafeArea(.keyboard)
                .allowsHitTesting(false)
            CanvasTransition(clearance: atFit ? 0 : 1) { fraction in
                let inset = chromeInsets
                let fit = visibleFitInsets
                return remoteCanvas(insets: EdgeInsets(
                    top: 0, leading: fit.leading + (inset.leading - fit.leading) * fraction,
                    bottom: fit.bottom + (inset.bottom - fit.bottom) * fraction,
                    trailing: fit.trailing + (inset.trailing - fit.trailing) * fraction
                ))
            }
                .animation(.easeInOut(duration: 0.2), value: atFit)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            #endif

            ZStack {
                #if os(macOS)
                remoteCanvas().accessibilityHidden(true)
                #endif
                cursorOverlay
                sessionInput
                if let indicator = pressIndicator {
                    GeometryReader { geometry in
                        let size = geometry.size
                        Circle()
                            .fill(indicator.color.opacity(0.9))
                            .frame(width: 22, height: 22)
                            .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 2))
                            .shadow(color: indicator.color.opacity(0.55), radius: 8)
                            .position(pressIndicatorPoint(finger: indicator.point, in: size))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            #if os(iOS)
            .clipped()
            .padding(toolbarInsets)
            .animation(.easeInOut(duration: 0.2), value: atFit)
            #endif
            #if os(macOS)
            if model.state.isConnected && model.supportsFileDownload {
                RemoteDragOutHandle(model: model)
                    .frame(width: 112, height: 38)
                    .padding(.leading, 14)
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            #endif
            #if os(macOS)
            if model.state.isConnected && !hasDesktopOverlay && !model.profile.usesSunshine { hardwareKeyboardLayer }
            #else
            if model.state.isConnected { hardwareKeyboardLayer }
            #endif

            if model.state.isTerminal && model.credentialChallenge == nil {
                connectionClosedOverlay
            } else if !model.state.isConnected, let browser = model.sunshineBrowser {
                SunshineBrowserView(browser: browser, profile: model.profile, perform: { action in
                    model.performSunshineAction(action)
                }, close: closeSession)
            } else if (!model.state.isConnected || model.frameSize == nil) && presentedChallenge == nil && model.credentialChallenge == nil {
                connectingOverlay
            }

            if model.state.isConnected && model.frameSize != nil {
                #if os(iOS)
                if !softwareKeyboardVisible { chrome }
                #else
                chrome
                #endif
                toast
                transferStatus
            }

            if isDropTargeted {
                dropTargetOverlay
            }
        }
    }

    @ViewBuilder
    private func remoteCanvas(insets: EdgeInsets = EdgeInsets()) -> some View {
        #if os(iOS)
        GeometryReader { safe in
            GeometryReader { render in
                let safeFrame = safe.frame(in: .global)
                let left = layoutDirection == .leftToRight ? insets.leading : insets.trailing
                let controlSize = CGSize(
                    width: max(0, safe.size.width - insets.leading - insets.trailing),
                    height: max(0, safe.size.height - insets.top - insets.bottom)
                )
                let renderFrame = render.frame(in: .global)
                let bounds = renderFrame.offsetBy(
                    dx: -(safeFrame.minX + left), dy: -(safeFrame.minY + insets.top)
                )
                RemoteCanvasView(
                    renderer: model.renderer,
                    contentMode: model.scaling == .stretch ? .stretch : .fit,
                    imageRect: model.displayedImageRect(in: controlSize)?
                        .offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                    containerSize: render.size
                )
                .frame(width: render.size.width, height: render.size.height)
                .onChange(of: [bounds, CGRect(origin: .zero, size: controlSize),
                               CGRect(origin: .zero, size: keyboardReference ?? .zero)], initial: true) {
                    model.scheduleViewportUpdate(
                        in: controlSize,
                        screenPixelWidth: render.size.width * displayScale,
                        renderBounds: bounds, keyboardReference: keyboardReference
                    )
                }
            }
            .ignoresSafeArea(.container)
        }
        #else
        GeometryReader { geometry in
            let size = geometry.size
            let pixelWidth = size.width * displayScale
            RemoteCanvasView(
                renderer: model.renderer,
                contentMode: model.scaling,
                imageRect: model.displayedImageRect(in: size),
                containerSize: size
            )
            .onChange(of: [size, CGSize(width: pixelWidth, height: 0)], initial: true) {
                model.scheduleViewportUpdate(in: size, screenPixelWidth: pixelWidth)
            }
        }
        #endif
    }

    // MARK: - Layers

    private var cursorOverlay: some View {
        SessionCursorOverlay(model: model, imageRect: model.displayedImageRect(in:))
    }

    private var pointerSurface: some View {
        GeometryReader { proxy in
            #if os(macOS)
            RemoteMouseSurface(model: model, size: proxy.size, focusKeyboard: focusHardwareKeyboard)
                .overlay(alignment: .top) {
                    if model.usesRelativeMouse {
                        Text(verbatim: model.mouseReleaseHint ?? NSLocalizedString("Click to capture the mouse", comment: "Mouse capture"))
                            .font(.callout)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.top, 10)
                            .allowsHitTesting(false)
                    }
                }
            #else
            RemoteTouchSurface(
                sunshineModel: model.profile.usesSunshine ? model : nil,
                onTap: { model.tap(at: $0, in: proxy.size) },
                onDrag: { model.drag(to: $0, in: proxy.size) },
                onDragEnd: {
                    model.endDrag()
                    focusHardwareKeyboard()
                },
                onRightClick: { model.rightClick(at: $0, in: proxy.size) },
                onMiddleClick: { model.middleClick(in: proxy.size) },
                onToggleChrome: {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        model.showsChrome.toggle()
                    }
                },
                onScroll: { model.scrollGesture($0, began: $1) },
                onScrollEnded: { model.endScrollGesture() },
                onDragZoomed: {
                    model.panZoom(by: $0, in: proxy.size)
                    model.scheduleCurrentViewport()
                },
                isZoomed: { model.canPanZoom(in: proxy.size) && !model.isCenteredTrackpad },
                isCenteredTrackpad: { model.isCenteredTrackpad },
                onPinchBegan: { focal in
                    guard model.zoomEnabled else { return }
                    pinchStart = (model.zoom, model.pan, focal)
                },
                onPinchChanged: { scale, focal in
                    guard model.zoomEnabled, let start = pinchStart else { return }
                    model.applyPinch(
                        scale: scale,
                        startZoom: start.zoom,
                        startPan: start.pan,
                        startFocal: start.focal,
                        currentFocal: focal,
                        in: proxy.size
                    )
                    model.scheduleCurrentViewport()
                },
                onPinchEnded: {
                    guard pinchStart != nil else { return }
                    pinchStart = nil
                    model.recenterTrackpad(in: proxy.size)
                },
                onPressBegan: { button, point in
                    model.beginPress(button: button, at: point, in: proxy.size)
                    pressIndicator = PressIndicator(
                        color: Self.indicatorColor(for: button),
                        point: pressIndicatorPoint(finger: point, in: proxy.size)
                    )
                },
                onPressMoved: { point in
                    model.movePress(to: point, in: proxy.size)
                    pressIndicator?.point = pressIndicatorPoint(finger: point, in: proxy.size)
                },
                onHeldDragMoved: { delta in
                    model.moveHeldDrag(by: delta, in: proxy.size)
                    updateHeldDragIndicator(in: proxy.size)
                },
                onHeldTransformBegan: { focal in
                    pinchStart = (model.zoom, model.pan, focal)
                },
                onHeldTransformChanged: { scale, focal in
                    guard model.zoomEnabled, let start = pinchStart else { return }
                    model.applyPinch(
                        scale: scale,
                        startZoom: start.zoom,
                        startPan: start.pan,
                        startFocal: start.focal,
                        currentFocal: focal,
                        in: proxy.size
                    )
                    model.scheduleCurrentViewport()
                    updateHeldDragIndicator(in: proxy.size)
                },
                onPressEnded: {
                    model.endPress()
                    pressIndicator = nil
                },
                onThreeFingerSwipe: { direction in
                    let key: RemoteKey = switch direction {
                    case .up: .arrowUp
                    case .down: .arrowDown
                    case .left: .arrowLeft
                    default: .arrowRight
                    }
                    model.sendKey(key, extraModifiers: [.control])
                }
            )
            #endif
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Remote screen for \(model.profile.name)")
        .accessibilityValue(accessibilityStatus)
        #if os(macOS)
        .accessibilityHint("Click and drag to control the remote desktop")
        #else
        .accessibilityHint("Tap to click, drag to move the pointer")
        #endif
        .accessibilityAction(named: "Disconnect") {
            requestClose()
        }
        .accessibilityActions {
            if model.canToggleObserveMode {
                Button("Toggle Observe Mode") { model.toggleObserveMode() }
            }
        }
    }

    private func updateHeldDragIndicator(in size: CGSize) {
        guard let rect = model.displayedImageRect(in: size) else { return }
        pressIndicator?.point = CGPoint(
            x: rect.minX + model.remoteCursor.x * rect.width,
            y: rect.minY + model.remoteCursor.y * rect.height
        )
    }

    private func pressIndicatorPoint(finger: CGPoint, in size: CGSize) -> CGPoint {
        guard model.isCenteredTrackpad, let rect = model.displayedImageRect(in: size) else { return finger }
        return CGPoint(
            x: rect.minX + model.remoteCursor.x * rect.width,
            y: rect.minY + model.remoteCursor.y * rect.height
        )
    }

    private static func indicatorColor(for button: PointerButton) -> Color {
        switch button {
        case .left: Color(red: 0.29, green: 0.56, blue: 1)
        case .right: Color(red: 1, green: 0.35, blue: 0.32)
        case .middle: Color(red: 0.20, green: 0.78, blue: 0.35)
        }
    }

    @ViewBuilder
    private var hardwareKeyboardLayer: some View {
        #if os(macOS)
        Color.clear
            .frame(width: 1, height: 1)
            .focusable()
            .focused($keyboardFocused)
            .focusEffectDisabled()
            .onKeyPress(phases: .down) { press in
                handleKeyPress(press)
            }
            .onAppear {
                DispatchQueue.main.async {
                    keyboardFocused = true
                }
            }
            .accessibilityHidden(true)
        #else
        SessionKeyboardProxy(model: model)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        #endif
    }

    @ViewBuilder
    private var chrome: some View {
        if model.showsChrome {
            toolbarChrome
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, toolbarBottomSpacing)
                .transition(.opacity)
        } else {
            GeometryReader { proxy in
                let travel = CGSize(width: max(0, proxy.size.width - 48), height: max(0, proxy.size.height - 48))
                let x = travel.width * restoreX
                let y = travel.height * restoreY
                showToolbarButton
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
                    .highPriorityGesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
                        .updating($restoreDrag) { event, state, _ in state = event.translation }
                        .onEnded { event in
                            let end = CGPoint(x: x + event.translation.width, y: y + event.translation.height)
                            let anchor = ToolbarDock.restoreAnchor(end, in: travel)
                            withAnimation(.snappy(duration: 0.22)) {
                                restoreX = anchor.x
                                restoreY = anchor.y
                            }
                        })
                    .position(x: 24 + min(travel.width, max(0, x + restoreDrag.width)),
                              y: 24 + min(travel.height, max(0, y + restoreDrag.height)))
            }
            .padding(12)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private var showToolbarButton: some View {
        let button = Button("Show Toolbar", systemImage: "chevron.up") { model.toggleChrome() }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            .controlSize(.large)

        #if compiler(>=6.2)
        if #available(iOS 26, macOS 26, *) {
            button.buttonStyle(.glass)
        } else {
            button.buttonStyle(.borderedProminent)
        }
        #else
        button.buttonStyle(.borderedProminent)
        #endif
    }

    #if os(iOS)
    // Freeze the layout during a pinch, then ease into the new gesture bounds.
    private var atFit: Bool {
        model.isFitted(zoom: pinchStart?.zoom ?? model.zoom)
    }

    private var toolbarInsets: EdgeInsets {
        atFit ? visibleFitInsets : chromeInsets
    }

    private var visibleFitInsets: EdgeInsets {
        var result = fitInsets
        if softwareKeyboardVisible { result.bottom = 0 }
        return result
    }

    private var keyboardReference: CGSize? {
        guard softwareKeyboardVisible, unobscuredSize.width > 0, unobscuredSize.height > 0 else { return nil }
        let inset = atFit ? fitInsets : toolbarClearance
        return CGSize(width: max(1, unobscuredSize.width - inset.leading - inset.trailing),
                      height: max(1, unobscuredSize.height - inset.top - inset.bottom))
    }

    private var chromeInsets: EdgeInsets {
        softwareKeyboardVisible ? EdgeInsets() : toolbarClearance
    }

    private var toolbarClearance: EdgeInsets {
        guard model.state.isConnected, model.showsChrome, toolbarSize != .zero else { return EdgeInsets() }
        let dock = settings.settings.toolbarDock
        switch dock {
        case .top:
            return EdgeInsets(top: min(toolbarSize.width, toolbarSize.height) + 10, leading: 0, bottom: 0, trailing: 0)
        case .bottom:
            return EdgeInsets(top: 0, leading: 0, bottom: min(toolbarSize.width, toolbarSize.height) + toolbarBottomSpacing, trailing: 0)
        case .left:
            return EdgeInsets(top: 0, leading: min(toolbarSize.width, toolbarSize.height) + 16, bottom: 0, trailing: 0)
        case .right:
            return EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: min(toolbarSize.width, toolbarSize.height) + 16)
        }
    }
    #endif

    @ViewBuilder
    private var toolbarChrome: some View {
        GeometryReader { proxy in
            let dock = previewDock ?? settings.settings.toolbarDock
            let available = dock.orientation == .horizontal ? proxy.size.width : proxy.size.height
            sessionToolbar(orientation: dock.orientation, availableLength: available)
                .contentShape(Capsule(style: .continuous))
                .animation(.snappy(duration: 0.18), value: dock.orientation)
                .highPriorityGesture(toolbarDragGesture(in: proxy.size))
                .position(toolbarCenter(dock, in: proxy.size))
                .onChange(of: draggingToolbar) { _, active in
                    if !active { finishToolbarDrag() }
                }
        }
        .coordinateSpace(name: "session.toolbar")
    }

    private func toolbarCenter(_ dock: ToolbarDock, in size: CGSize) -> CGPoint {
        let half = min(toolbarSize.width, toolbarSize.height) / 2
        if let point = toolbarDrag {
            let length = max(toolbarSize.width, toolbarSize.height) / 2
            let x = dock.orientation == .horizontal ? min(size.width / 2, length) : half
            let y = dock.orientation == .vertical ? min(size.height / 2, length) : half
            return CGPoint(x: max(x, min(size.width - x, point.x)), y: max(y, min(size.height - y, point.y)))
        }
        switch dock {
        case .top: return CGPoint(x: size.width / 2, y: half)
        case .bottom: return CGPoint(x: size.width / 2, y: size.height - half)
        case .left: return CGPoint(x: 4 + half, y: size.height / 2)
        case .right: return CGPoint(x: size.width - 4 - half, y: size.height / 2)
        }
    }

    private func finishToolbarDrag(_ dock: ToolbarDock? = nil) {
        withAnimation(.snappy(duration: 0.23)) {
            toolbarDrag = nil
            previewDock = nil
            if let dock { settings.settings.toolbarDock = dock }
        }
    }

    private func toolbarDragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named("session.toolbar"))
            .updating($draggingToolbar) { _, active, _ in active = true }
            .onChanged { value in
                toolbarDrag = value.location
                let current = previewDock ?? settings.settings.toolbarDock
                previewDock = current.preview(at: value.location, in: size)
            }
            .onEnded { value in
                let current = previewDock ?? settings.settings.toolbarDock
                let p = value.location
                let nearEdge = min(p.x, p.y, size.width - p.x, size.height - p.y) <= 88
                finishToolbarDrag(nearEdge ? current.preview(at: p, in: size) : ToolbarDock.nearest(p, in: size))
            }
    }

    private func sessionToolbar(orientation: FloatingBarOrientation, availableLength: CGFloat) -> some View {
        SessionToolbar(
            model: model,
            orientation: orientation,
            items: settings.settings.toolbarItems,
            availableLength: availableLength,
            onUpload: {
                spiceUploadContext = model.spiceUploadContext
                showingUploadPicker = true
            },
            onDownload: {
                downloadPath = ""
                showingDownloadDialog = true
            },
            onDisconnect: requestClose,
            showsDragHandle: true,
            isFullscreen: model.isFitted(zoom: model.zoom),
            onToggleFullscreen: { model.toggleMobileZoom() },
            showsDiagnostics: showsDiagnostics,
            onToggleDiagnostics: { showsDiagnostics.toggle() },
            detailedDiagnostics: $detailedDiagnostics,
            diagnosticsPosition: $diagnosticsPosition
        )
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
            guard toolbarSize != size else { return }
            toolbarSize = size
        }
    }

    private var connectingOverlay: some View {
        ZStack {
            Theme.Colors.canvas.opacity(0.55)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)

                Group {
                    if model.isAwaitingMacPermission {
                        Text("Requesting Permission…")
                    } else if model.state.isConnected {
                        Text("Waiting for the remote screen")
                    } else {
                        Text(model.state.label)
                    }
                }
                .font(.headline)
                .multilineTextAlignment(.center)

                Text(model.profile.endpoint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if model.isAwaitingMacPermission {
                    Text("Approve the screen sharing request on the Mac.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button("Cancel", action: closeSession)
                    .buttonStyle(.bordered)
                    .padding(.top, 4)
            }
            .padding(28)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous)
                    .strokeBorder(Theme.Colors.hairline, lineWidth: 1)
            }
            .frame(maxWidth: 320)
            .padding(24)
        }
        .transition(.opacity)
    }

    private var connectionClosedOverlay: some View {
        ZStack {
            Theme.Colors.canvas.opacity(0.5)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                Image(systemName: "bolt.horizontal.circle")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.secondary)

                Text(model.needsMacSessionChoice ? "Choose a Mac Session" : "Connection Closed")
                    .font(.headline)

                if let failure = model.failureMessage, !failure.isEmpty {
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else {
                    Text("The remote computer ended the session.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if model.needsMacSessionChoice {
                    Button("Open My Desktop") { model.chooseMacSession(.personal) }
                        .buttonStyle(.borderedProminent)
                    Button("Join the Current Desktop") { model.chooseMacSession(.share) }
                        .buttonStyle(.bordered)
                }
                HStack(spacing: 10) {
                    if model.canReconnect {
                        Button("Reconnect") { model.reconnect() }
                            .buttonStyle(.borderedProminent)
                    }

                    Button("Close") {
                        closeSession()
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous)
                    .strokeBorder(Theme.Colors.hairline, lineWidth: 1)
            }
            .padding(24)
        }
        .transition(.opacity)
    }

    @ViewBuilder
    private var toast: some View {
        if let message = model.clipboardMessage {
            VStack {
                Spacer()
                Text(message)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassSurface(in: Capsule())
                    .padding(.bottom, 82)
            }
            .allowsHitTesting(false)
            .transition(.opacity)
            .animation(.snappy, value: model.clipboardMessage)
            .accessibilityAddTraits(.isStaticText)
        }
    }

    /// Upload/download status for file transfers, below the session header.
    @ViewBuilder
    private var transferStatus: some View {
        if let text = transferStatusText {
            VStack {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)

                    Text(text)
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassSurface(in: Capsule())
                .frame(maxWidth: 420)
                .padding(.top, 16)

                Spacer()
            }
            .allowsHitTesting(false)
            .transition(.opacity)
            .animation(.snappy, value: text)
            .accessibilityAddTraits(.isStaticText)
        }
    }

    private var transferStatusText: String? {
        if let name = model.uploadFileName {
            return uploadStatusText(name)
        }
        if let name = model.downloadFileName {
            return downloadStatusText(name)
        }
        return nil
    }

    private func uploadStatusText(_ name: String) -> String {
        if let fraction = model.uploadFraction {
            if model.sendingSpiceFile && fraction >= 1 {
                return NSLocalizedString("Waiting for guest confirmation…", comment: "SPICE file transfer")
            }
            return String(
                format: NSLocalizedString("Sending %@… %lld%%", comment: "Upload progress"),
                name,
                Int((fraction * 100).rounded())
            )
        }
        return String(
            format: NSLocalizedString("Sending %@…", comment: "Upload status"),
            name
        )
    }

    private func downloadStatusText(_ name: String) -> String {
        if let fraction = model.downloadFraction {
            return String(
                format: NSLocalizedString("Downloading %@… %lld%%", comment: "Download progress"),
                name,
                Int((fraction * 100).rounded())
            )
        }
        return String(
            format: NSLocalizedString("Downloading %@…", comment: "Download status"),
            name
        )
    }

    private var dropTargetOverlay: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .strokeBorder(
                Theme.Colors.accent,
                style: StrokeStyle(lineWidth: 3, dash: [10, 6])
            )
            .padding(10)
            .overlay(alignment: .bottom) {
                Label("Drop files to send", systemImage: "arrow.up.doc.fill")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(Theme.Colors.hairline, lineWidth: 1)
                    }
                    .padding(.bottom, 96)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    // MARK: - State helpers

    private var accessibilityStatus: String {
        #if os(macOS)
        model.state.label
        #else
        String(
            format: NSLocalizedString("%@, %@ cursor mode", comment: "Session accessibility value"),
            model.state.label,
            model.cursorMode.title
        )
        #endif
    }

    // MARK: - Drop to send

    #if os(macOS)
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !model.profile.usesSpice, model.state.isConnected, model.supportsFileUpload, !model.isObserving else { return false }
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !fileProviders.isEmpty else { return false }

        Task { @MainActor in
            var urls: [URL] = []
            for provider in fileProviders {
                if let url = await loadFileURL(from: provider) {
                    urls.append(url)
                }
            }
            if !urls.isEmpty {
                model.uploadFiles(urls)
            }
        }
        return true
    }

    private func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(
                forTypeIdentifier: UTType.fileURL.identifier,
                options: nil
            ) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let string = item as? String,
                          let url = URL(string: string) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
    #else
    private func handleDrop(urls: [URL]) -> Bool {
        guard !model.profile.usesSpice, model.state.isConnected, model.supportsFileUpload, !model.isObserving, !urls.isEmpty else { return false }
        model.uploadFiles(urls)
        return true
    }
    #endif

    // MARK: - Actions

    private func requestClose() {
        if !model.requestDisconnectConfirmation(alwaysConfirm: settings.settings.confirmDisconnect) {
            closeSession()
        }
    }

    private func closeSession() {
        onClose()
        model.disconnect()
    }

    private func focusHardwareKeyboard() {
        #if os(macOS)
        DispatchQueue.main.async {
            keyboardFocused = true
        }
        #endif
    }

    // MARK: - Hardware keyboard (macOS)

    #if os(macOS)
    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        let modifiers = RemoteModifiers(eventModifiers: press.modifiers)

        switch press.key.character {
        case "\u{1B}":
            model.sendKey(.escape, extraModifiers: modifiers)
            return .handled
        case "\t":
            model.sendKey(.tab, extraModifiers: modifiers)
            return .handled
        case "\r", "\n":
            model.sendKey(.returnKey, extraModifiers: modifiers)
            return .handled
        case "\u{7F}":
            model.sendKey(.backspace, extraModifiers: modifiers)
            return .handled
        case "\u{F728}":
            model.sendKey(.deleteForward, extraModifiers: modifiers)
            return .handled
        case "\u{F700}":
            model.sendKey(.arrowUp, extraModifiers: modifiers)
            return .handled
        case "\u{F701}":
            model.sendKey(.arrowDown, extraModifiers: modifiers)
            return .handled
        case "\u{F702}":
            model.sendKey(.arrowLeft, extraModifiers: modifiers)
            return .handled
        case "\u{F703}":
            model.sendKey(.arrowRight, extraModifiers: modifiers)
            return .handled
        case "\u{F729}":
            model.sendKey(.home, extraModifiers: modifiers)
            return .handled
        case "\u{F72B}":
            model.sendKey(.end, extraModifiers: modifiers)
            return .handled
        case "\u{F72C}":
            model.sendKey(.pageUp, extraModifiers: modifiers)
            return .handled
        case "\u{F72D}":
            model.sendKey(.pageDown, extraModifiers: modifiers)
            return .handled
        case "\u{F727}":
            model.sendKey(.insert, extraModifiers: modifiers)
            return .handled
        default:
            break
        }

        guard !press.characters.isEmpty else { return .ignored }

        let commandish = modifiers.intersection([.control, .option, .command])
        if commandish.isEmpty {
            model.type(press.characters)
        } else {
            model.sendKey(.text(press.characters), extraModifiers: modifiers)
        }
        return .handled
    }
    #endif
}

private extension RemoteModifiers {
    init(eventModifiers: EventModifiers) {
        var value: RemoteModifiers = []
        if eventModifiers.contains(.control) { value.insert(.control) }
        if eventModifiers.contains(.option) { value.insert(.option) }
        if eventModifiers.contains(.command) { value.insert(.command) }
        if eventModifiers.contains(.shift) { value.insert(.shift) }
        self = value
    }
}

private struct PressIndicator {
    var color: Color
    var point: CGPoint
}

#if os(iOS)
// The Metal view needs interpolated image coordinates on each animation frame.
private struct CanvasTransition<Content: View>: View, @MainActor Animatable {
    var clearance: CGFloat
    let content: (CGFloat) -> Content

    var animatableData: CGFloat {
        get { clearance }
        set { clearance = newValue }
    }

    var body: some View { content(clearance) }
}
#endif
