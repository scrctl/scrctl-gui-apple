import ScrctlGuiCanvas
import SwiftUI

/// Floating/docked session controls.
struct SessionToolbar: View {
    @Environment(\.externalDisplayMirroring) private var externalDisplayMirroring

    #if os(iOS)
    @State private var showingDisplaySettings = false
    @State private var displayContentHeight: CGFloat = 320
    #endif

    let model: SessionViewModel
    let orientation: FloatingBarOrientation
    let items: [SessionToolbarItem]
    let availableLength: CGFloat
    let onUpload: () -> Void
    let onDownload: () -> Void
    let onDisconnect: () -> Void
    var showsDragHandle = false
    var isFullscreen = false
    var onToggleFullscreen: () -> Void = {}
    var showsDiagnostics = false
    var onToggleDiagnostics: () -> Void = {}
    @Binding var detailedDiagnostics: Bool
    @Binding var diagnosticsPosition: DiagnosticsPanelLayout.Position

    #if os(iOS)
    private let buttonSize: CGFloat = 44
    #else
    private let buttonSize: CGFloat = 40
    #endif

    static func availableItems(for model: SessionViewModel) -> [SessionToolbarItem] {
        SessionToolbarItem.allCases.filter { item in
            switch item {
            case .clipboard:
                model.clipboardAvailable
            case .observe:
                model.canToggleObserveMode
            case .displays:
                model.displays.count > 1 || model.selectedDisplayID != nil
            case .hotCorners:
                (model.profile.usesVNC || model.profile.usesMacHighPerformance)
                    && !model.isObserving && (model.isAppleRemote || model.profile.platform == .macos)
            case .download:
                model.supportsFileTransfer
            case .commands:
                !model.isObserving && !model.inputSuspended
            case .hide:
                #if os(iOS)
                false
                #else
                true
                #endif
            case .pointer, .keyboard:
                #if os(macOS)
                false
                #else
                !model.isObserving && !model.inputSuspended
                #endif
            default:
                true
            }
        }
    }

    private var fixedLength: CGFloat {
        #if os(iOS)
        2 * (buttonSize + 2)
        #else
        0
        #endif
    }

    var body: some View {
        let layout = SessionToolbarLayout(pinned: items, available: Self.availableItems(for: model))
        let inlineCount = layout.inlineCount(
            availableLength: availableLength - fixedLength,
            buttonSize: buttonSize,
            leadingLength: showsDragHandle ? 12 : 0,
            requiresMore: externalDisplayMirroring != nil
        )
        bar(layout: layout, inlineCount: inlineCount)
            #if os(iOS)
            .popover(isPresented: $showingDisplaySettings) {
                mobileDisplaySettings
                    .presentationCompactAdaptation(.popover)
            }
            #endif
    }

    private func bar(layout: SessionToolbarLayout, inlineCount: Int) -> some View {
        let overflow = layout.overflow(after: inlineCount)
        return FloatingBar(orientation: orientation) {
            if showsDragHandle {
                ToolbarDragHandle(orientation: orientation)
            }

            #if os(iOS)
            FloatingIconButton(systemImage: isFullscreen ? "plus.magnifyingglass" : "arrow.down.right.and.arrow.up.left",
                               title: isFullscreen ? "Zoom Mode (2×)" : "Full Screen Mode",
                               size: buttonSize, action: onToggleFullscreen)
            #endif
            ForEach(layout.pinned.prefix(inlineCount)) { item in
                control(item, inMenu: false)
            }

            if !overflow.isEmpty || externalDisplayMirroring != nil {
                Menu {
                    ForEach(overflow) { item in
                        control(item, inMenu: true)
                    }
                    if let externalDisplayMirroring {
                        Toggle("Mirror to External Display", systemImage: "airplayvideo", isOn: externalDisplayMirroring)
                    }
                } label: {
                    Label("More", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Rectangle())
                }
                .menuOrder(.fixed)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .accessibilityLabel("More")
            }
            #if os(iOS)
            Button { model.toggleChrome() } label: {
                Image(systemName: "chevron.down").font(.system(size: 13, weight: .medium))
                    .frame(width: buttonSize, height: buttonSize).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Hide Toolbar")
            #endif
        }
        .fixedSize()
    }

    private func control(_ item: SessionToolbarItem, inMenu: Bool) -> some View {
        #if os(iOS)
        SessionToolbarControl(model: model, item: item, buttonSize: buttonSize, inMenu: inMenu,
                              onUpload: onUpload, onDownload: onDownload, onDisconnect: onDisconnect,
                              onDisplaySettings: { showingDisplaySettings = true })
        #else
        SessionToolbarControl(model: model, item: item, buttonSize: buttonSize, inMenu: inMenu,
                              onUpload: onUpload, onDownload: onDownload, onDisconnect: onDisconnect,
                              diagnosticsEnabled: Binding(
                                  get: { showsDiagnostics },
                                  set: { if $0 != showsDiagnostics { onToggleDiagnostics() } }
                              ))
        #endif
    }

    #if os(iOS)
    private var mobileDisplaySettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if model.state.isConnected && !model.isObserving && model.supportsCurtainMode {
                    displayHeading("Curtain Mode")
                    displayRow("Enable Curtain Mode") { model.requestCurtainMode(true) }
                    displayRow("Disable Curtain Mode") { model.requestCurtainMode(false) }
                    Divider().padding(.vertical, 6)
                }
                if model.state.isConnected {
                    if model.profile.usesMacHighPerformance {
                        displayRow("Refresh picture", icon: "arrow.clockwise") { model.refreshHPPicture() }
                    }
                    if !model.isObserving {
                        DisclosureGroup("Controls") {
                            GestureControls()
                            GestureControls.scope.font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }
                    if model.trafficSession != nil {
                        displayRow("Connection info", selected: model.showsTraffic) { model.showsTraffic.toggle() }
                    }
                }
                if model.diagnosticsSession != nil {
                    displayRow("Debug information", selected: showsDiagnostics, action: onToggleDiagnostics)
                    if showsDiagnostics {
                        Picker("Debug panel detail", selection: $detailedDiagnostics) {
                            Text("Summary").tag(false)
                            Text("Detailed").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityLabel("Debug panel detail")
                        .padding(.vertical, 4)
                        LabeledContent("Panel position") {
                            Picker("Panel position", selection: $diagnosticsPosition) {
                                Text("Automatic").tag(DiagnosticsPanelLayout.Position.automatic)
                                Text("Top Left").tag(DiagnosticsPanelLayout.Position.topLeft)
                                Text("Top Right").tag(DiagnosticsPanelLayout.Position.topRight)
                                Text("Bottom Left").tag(DiagnosticsPanelLayout.Position.bottomLeft)
                                Text("Bottom Right").tag(DiagnosticsPanelLayout.Position.bottomRight)
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .accessibilityLabel("Panel position")
                        }
                        .font(.subheadline)
                        .frame(minHeight: 44)
                    }
                }
                if model.supportsSpiceAudio {
                    SpiceAudioToggle(model: model)
                        .font(.subheadline)
                        .frame(minHeight: 44)
                }
                SessionResolutionControl(model: model)
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                displayHeading("Scaling")
                displayRow("Scale to Fit", icon: "arrow.down.right.and.arrow.up.left") { model.zoomToFit() }
                displayRow("Scale to Fill", icon: "arrow.up.left.and.arrow.down.right") { model.zoomToFill() }
                displayRow("Actual Size (1:1)", icon: "1.magnifyingglass") { model.zoomToActualSize() }

                if model.profile.usesVNC {
                    displayHeading("Picture Quality")
                    ForEach(ConnectionQuality.allCases) { quality in
                        displayRow(LocalizedStringKey(quality.title), selected: quality == model.quality) {
                            model.setQuality(quality)
                        }
                        .disabled(model.changingQuality)
                    }
                }
                if let mode = model.frameUpdateMode {
                    displayHeading("Frame Update Mode")
                    ForEach(FrameUpdatePolicy.allCases) { policy in
                        let selected = policy == model.frameUpdatePolicy
                        let status: LocalizedStringKey? = selected && policy == .automatic
                            ? (mode == .onDemand ? " (currently on demand)" : " (currently live)") : nil
                        let unavailable = policy == .live && !model.liveUpdatesAvailable
                        displayRow(
                            unavailable ? "Live Streaming (Unavailable)" : LocalizedStringKey(policy.title),
                            selected: selected,
                            status: status
                        ) {
                            model.setFrameUpdatePolicy(policy)
                        }
                        .disabled(model.changingFrameUpdatePolicy || unavailable)
                    }
                }
            }
            .padding(14)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                if height > 0 { displayContentHeight = ceil(height) }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .modifier(DesktopResolutionPrompt(model: model))
        .frame(width: 246)
        .frame(idealHeight: displayMenuHeight, maxHeight: displayMenuHeight)
    }

    private var displayMenuHeight: CGFloat {
        let limit: CGFloat = orientation == .vertical ? max(120, availableLength - 48) : 550
        return min(displayContentHeight, limit)
    }

    private func displayHeading(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 8)
            .padding(.bottom, 3)
    }

    private func displayRow(
        _ title: LocalizedStringKey,
        icon: String? = nil,
        selected: Bool = false,
        status: LocalizedStringKey? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            showingDisplaySettings = false
            action()
        } label: {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .frame(width: 17)
                        .accessibilityHidden(true)
                }
                Text(title)
                if let status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark").accessibilityHidden(true)
                }
            }
            .font(.subheadline)
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    #endif

    /// Grab area for moving the floating toolbar between screen edges.
    private struct ToolbarDragHandle: View {
        let orientation: FloatingBarOrientation

        var body: some View {
            Group {
                if orientation == .horizontal {
                    VStack(spacing: 3) { dot; dot; dot }
                        .frame(width: 10, height: 30)
                } else {
                    HStack(spacing: 3) { dot; dot; dot }
                        .frame(width: 30, height: 10)
                }
            }
            .accessibilityHidden(true)
        }

        private var dot: some View {
            Circle()
                .fill(.secondary.opacity(0.7))
                .frame(width: 3, height: 3)
        }
    }
}

private struct SessionResolutionControl: View {
    let model: SessionViewModel

    var body: some View {
        if model.profile.usesSunshine {
            // GameStream's mode is negotiated once, before the stream starts.
            if let size = model.serverSize {
                let resolution = "\(Int(size.width)) × \(Int(size.height))"
                #if os(iOS)
                LabeledContent("Remote Resolution", value: resolution)
                #else
                Text(NSLocalizedString("Remote Resolution", comment: "") + " · " + resolution)
                #endif
            }
        } else {
            DesktopResolutionMenu(model: model)
        }
    }
}

private struct SpiceAudioToggle: View {
    let model: SessionViewModel

    var body: some View {
        Toggle("Play Guest Audio", isOn: Binding(
            get: { model.spiceAudioEnabled },
            set: { model.setSpiceAudio($0) }
        ))
        .disabled(!model.state.isConnected || model.changingSpiceAudio)
    }
}

private struct SessionToolbarControl: View {
    let model: SessionViewModel
    let item: SessionToolbarItem
    let buttonSize: CGFloat
    let inMenu: Bool
    let onUpload: () -> Void
    let onDownload: () -> Void
    let onDisconnect: () -> Void
    #if os(iOS)
    let onDisplaySettings: () -> Void
    #else
    let diagnosticsEnabled: Binding<Bool>
    #endif

    @ViewBuilder
    var body: some View {
        switch item {
        case .pointer:
            #if os(iOS)
            cursorMenu
            #endif
        case .displays:
            displayPickerMenu
        case .keyboard:
            #if os(iOS)
            if inMenu {
                keyboardButton
            } else {
                keyboardButton.contextMenu { RemoteCommandMenu(model: model) }
            }
            #endif
        case .clipboard:
            clipboardMenu
        case .download:
            Menu {
                if model.sendingSpiceFile {
                    Button("Cancel Upload", systemImage: "xmark.circle", role: .destructive) {
                        model.cancelSpiceUpload()
                    }
                } else if model.supportsFileUpload {
                    if model.profile.usesSpice {
                        Button("Send File to Guest…", systemImage: "arrow.up.doc", action: onUpload)
                            .disabled(model.isObserving)
                    } else {
                        Button("Send Files…", systemImage: "arrow.up.doc", action: onUpload)
                            .disabled(model.isObserving)
                    }
                }
                if model.supportsFileDownload {
                    Button("Download Remote File", systemImage: "arrow.down.doc", action: onDownload)
                }
                Button("File Transfers", systemImage: "arrow.up.arrow.down") {
                    model.showsFileTransfers = true
                }
            } label: {
                menuIcon("arrow.up.arrow.down", title: "File Transfers")
            }
            .menuOrder(.fixed)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .accessibilityLabel("File Transfers")
        case .display:
            #if os(iOS)
            Button(action: onDisplaySettings) {
                menuIcon("display", title: "Display Settings")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Display Settings")
            #else
            displayMenu
            #endif
        case .hotCorners:
            hotCornersMenu
        case .commands:
            if inMenu {
                RemoteCommandMenu(model: model)
            } else {
                RemoteCommandMenu(model: model, buttonSize: buttonSize)
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
            }
        case .hide:
            actionButton(systemImage: item.systemImage, title: "Hide Toolbar") { model.toggleChrome() }
        case .disconnect:
            if inMenu {
                Button("Disconnect", systemImage: item.systemImage, role: .destructive, action: onDisconnect)
            } else {
                actionButton(systemImage: item.systemImage, title: "Disconnect", action: onDisconnect)
            }
        case .observe:
            actionButton(
                systemImage: model.isObserving ? "eye.fill" : "eye",
                title: model.isObserving ? "Observe Mode On" : "Observe Mode Off",
                isSelected: model.isObserving
            ) {
                model.toggleObserveMode()
            }
        case .screenshot:
            #if os(macOS)
            Menu {
                Button("Copy Screenshot") { model.grabScreenshot() }
                Button("Save Screenshot As…") { model.saveScreenshotAs() }
            } label: {
                menuIcon("camera", title: "Screenshot")
            }
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .accessibilityLabel("Screenshot")
            #else
            actionButton(
                systemImage: "camera",
                title: "Screenshot"
            ) {
                model.grabScreenshot()
            }
            #endif
        }
    }

    #if os(iOS)
    private var keyboardButton: some View {
        actionButton(systemImage: "keyboard",
                     title: model.isKeyboardActive ? "Hide Keyboard" : "Show Keyboard",
                     isSelected: model.isKeyboardActive) {
            model.toggleKeyboard()
        }
    }
    #endif

    @ViewBuilder
    private func actionButton(systemImage: String, title: String, isSelected: Bool = false,
                              action: @escaping () -> Void) -> some View {
        if inMenu {
            Button(NSLocalizedString(title, comment: "Session control"), systemImage: systemImage, action: action)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
        } else {
            FloatingIconButton(systemImage: systemImage, title: title, isSelected: isSelected,
                               size: buttonSize, action: action)
        }
    }

    #if os(iOS)
    private var cursorMenu: some View {
        Menu {
            Picker("Cursor Mode", selection: cursorModeBinding) {
                ForEach(CursorMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.systemImage).tag(mode)
                }
            }
        } label: {
            menuIcon(model.cursorMode.systemImage, title: "Cursor mode")
        }
        .menuOrder(.fixed)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel("Cursor mode")
        .accessibilityValue(model.cursorMode.title)
    }

    #endif

    /// Chooses between the host's displays. Only offered when the host reports
    /// more than one screen.
    private var displayPickerMenu: some View {
        Menu {
            displayMenuItem(NSLocalizedString("All Displays", comment: "Display picker"), id: nil)
            ForEach(model.displays) { display in
                displayMenuItem("\(display.name) — \(display.resolutionLabel)", id: display.id)
            }
        } label: {
            menuIcon("rectangle.on.rectangle", title: "Select display")
        }
        .menuOrder(.fixed)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel("Select display")
        .accessibilityValue(selectedDisplayLabel)
        .disabled(model.isSwitchingDisplay)
    }

    private func displayMenuItem(_ title: String, id: Int?) -> some View {
        Button {
            model.selectDisplay(id)
        } label: {
            if model.selectedDisplayID == id {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
        .accessibilityAddTraits(model.selectedDisplayID == id ? .isSelected : [])
    }

    private var selectedDisplayLabel: String {
        guard let id = model.selectedDisplayID,
              let display = model.displays.first(where: { $0.id == id })
        else { return NSLocalizedString("All Displays", comment: "Display picker") }
        return display.name
    }

    private var clipboardMenu: some View {
        Menu {
            Button {
                model.sendLocalClipboard()
            } label: {
                Label("Send Local Clipboard", systemImage: "arrow.up.doc")
            }
            .disabled(model.isObserving || (model.profile.usesMacHighPerformance && model.canShareClipboard && !model.sharedClipboard))

            if model.profile.usesVNC {
                Button {
                    model.previewKeyboardTyping()
                } label: {
                    Label("Simulate Keyboard Input", systemImage: "keyboard")
                }
                .disabled(model.isObserving || model.typingPreview != nil)
            }

            Button {
                model.fetchRemoteClipboard()
            } label: {
                Label("Copy Remote Clipboard", systemImage: "arrow.down.doc")
            }
            .disabled(model.profile.usesMacHighPerformance && model.canShareClipboard && !model.sharedClipboard)
            if model.canShareClipboard {
                Divider()
                Toggle("Use Shared Clipboard", isOn: Binding(
                    get: { model.sharedClipboard },
                    set: { model.setClipboardSharing($0) }
                ))
            }
        } label: {
            menuIcon("doc.on.clipboard", title: "Clipboard")
        }
        .menuOrder(.fixed)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .disabled(!model.state.isConnected)
        .accessibilityLabel("Clipboard")
        .accessibilityHint(model.profile.usesSpice || model.profile.usesMacHighPerformance
            ? Text("Send or fetch clipboard text")
            : Text("Send, type or fetch clipboard text"))
    }

    /// Parks the remote pointer on a screen edge, so the host's hot corners
    /// fire and an auto-hidden Dock appears without pixel-hunting.
    private var hotCornersMenu: some View {
        Menu {
            ForEach(RemoteHotCorner.corners) { corner in
                Button {
                    model.jumpPointer(to: corner.normalizedPoint)
                } label: {
                    Label(corner.title, systemImage: corner.systemImage)
                }
            }

            Divider()

            Button {
                model.jumpPointer(to: RemoteHotCorner.dock.normalizedPoint)
            } label: {
                Label(
                    RemoteHotCorner.dock.title,
                    systemImage: RemoteHotCorner.dock.systemImage
                )
            }
        } label: {
            menuIcon("square.grid.3x3", title: "Hot Corners")
        }
        .menuOrder(.fixed)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel("Hot Corners")
    }

    #if os(macOS)
    private var displayMenu: some View {
        Menu {
            if let absolute = model.spiceMouseAbsolute, model.state.isConnected, !model.isObserving {
                Section(LocalizedStringKey(model.profile.usesSunshine ? "Mouse" : "SPICE Mouse")) {
                    Toggle("Absolute Position", isOn: Binding(
                        get: { absolute },
                        set: { if $0 { model.requestMouseMode(absolute: true) } }
                    )).disabled(!model.canUseSpiceAbsolute)
                    Toggle("Relative Motion", isOn: Binding(
                        get: { !absolute },
                        set: { if $0 { model.requestMouseMode(absolute: false) } }
                    )).disabled(!model.canUseSpiceRelative)
                }
            }
            if model.state.isConnected && !model.isObserving && model.supportsCurtainMode {
                Section("Curtain Mode") {
                    Button("Enable Curtain Mode") { model.requestCurtainMode(true) }
                    Button("Disable Curtain Mode") { model.requestCurtainMode(false) }
                }
            }
            if model.state.isConnected {
                Section {
                    if model.profile.usesMacHighPerformance {
                        Button("Refresh picture", systemImage: "arrow.clockwise") { model.refreshHPPicture() }
                    }
                    if !model.isObserving {
                        Menu("Controls") {
                            GestureControls().pickerStyle(.menu)
                            Divider()
                            GestureControls.scope
                        }
                    }
                    if model.trafficSession != nil {
                        Toggle("Connection info", isOn: Binding(
                            get: { model.showsTraffic }, set: { model.showsTraffic = $0 }
                        ))
                    }
                    if model.diagnosticsSession != nil {
                        Toggle("Debug information", isOn: diagnosticsEnabled)
                    }
                }
            }
            if model.supportsSpiceAudio { SpiceAudioToggle(model: model) }
            SessionResolutionControl(model: model)
            Section("Scaling") {
                Button("Scale to Fit", systemImage: "arrow.down.right.and.arrow.up.left") { model.setScaling(.fit) }
                Button("Scale to Fill", systemImage: "arrow.up.left.and.arrow.down.right") { model.setScaling(.fill) }
                Button("Actual Size (1:1)", systemImage: "1.magnifyingglass") { model.zoomToActualSize() }
            }
            if model.profile.usesVNC {
                Section("Picture Quality") {
                    ForEach(ConnectionQuality.allCases) { quality in
                        Toggle(quality.title, isOn: Binding(
                            get: { model.quality == quality },
                            set: { if $0 { model.setQuality(quality) } }
                        ))
                        .disabled(model.changingQuality)
                    }
                }
            }
            if let mode = model.frameUpdateMode, model.state.isConnected {
                Section("Frame Update Mode") {
                    Text(LocalizedStringKey(mode == .live ? "Currently Live Streaming" : "Currently On Demand"))
                    ForEach(FrameUpdatePolicy.allCases) { policy in
                        let available = policy != .live || model.liveUpdatesAvailable
                        let title = available ? policy.title : NSLocalizedString(
                            "Live Streaming (Unavailable)", comment: "Unsupported frame update policy"
                        )
                        Toggle(title, isOn: Binding(
                            get: { model.frameUpdatePolicy == policy },
                            set: { if $0 { model.setFrameUpdatePolicy(policy) } }
                        ))
                        .disabled(!available || model.changingFrameUpdatePolicy)
                    }
                }
            }
        } label: {
            menuIcon("display", title: "Display Settings")
        }
        .menuOrder(.fixed)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel("Display Settings")
        .help("Display Settings")
    }

    #endif

    #if os(iOS)
    private var cursorModeBinding: Binding<CursorMode> {
        Binding(
            get: { model.cursorMode },
            set: { model.setCursorMode($0) }
        )
    }

    #endif

    @ViewBuilder
    private func menuIcon(_ systemImage: String, title: String) -> some View {
        if inMenu {
            Label(NSLocalizedString(title, comment: "Session control"), systemImage: systemImage)
        } else {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: buttonSize, height: buttonSize)
                .contentShape(Rectangle())
        }
    }
}

struct SessionToolbarLayout {
    let pinned: [SessionToolbarItem]
    private let unpinned: [SessionToolbarItem]

    init(pinned order: [SessionToolbarItem], available: [SessionToolbarItem]) {
        let availableSet = Set(available)
        var seen = Set<SessionToolbarItem>()
        pinned = order.filter { availableSet.contains($0) && seen.insert($0).inserted }
        unpinned = available.filter { !seen.contains($0) }
    }

    func inlineCount(
        availableLength: CGFloat,
        buttonSize: CGFloat,
        leadingLength: CGFloat = 0,
        requiresMore: Bool = false
    ) -> Int {
        // FloatingBar uses 6 points of padding on each side and 2 between controls.
        let slots = max(0, Int((availableLength - 12 - leadingLength + 2) / (buttonSize + 2)))
        if !requiresMore, unpinned.isEmpty, pinned.count <= slots {
            return pinned.count
        }
        return min(pinned.count, max(0, slots - 1))
    }

    func overflow(after inlineCount: Int) -> [SessionToolbarItem] {
        Array(pinned.dropFirst(inlineCount)) + unpinned
    }
}
