import ScrctlGuiCanvas
import ScrctlGuiCore
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif

/// How the editor was opened: a fresh custom connection or an existing one.
public enum ConnectionEditorMode: Sendable {
    case create(LibrarySection)
    case edit(ConnectionProfile)
}

/// Connection editor with Connection / Security / Controls / Advanced groups.
/// It uses a section rail on regular widths and a single scrolling form on
/// compact widths.
public struct ConnectionEditorView: View {
    @Environment(ConnectionStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var draft: ConnectionProfile
    @State private var sunshineAddress: String?
    @State private var protocolDrafts: [DesktopProtocol: ConnectionProfile] = [:]
    @State private var declinedHP = false
    @State private var declinedVNC = false
    @State private var loadedSecrets = false
    @State private var password: String = ""
    @State private var removeVNC = false
    @State private var removeTicket = false
    @State private var rememberVNC = false
    @State private var rememberTicket = false
    @State private var hpPassword = ""
    @State private var hpRemember = false
    @State private var hpPasswordChanged = false
    @State private var hpLoaded = false
    @State private var spiceTicket = ""
    @State private var proxmox = ProxmoxLookup()
    @State private var newTunnel: NamedTunnel?
    @State private var legacySource: ConnectionProfile?
    @State private var selectedSection: EditorSection = .connection
    @State private var appliedSettingsDefaults = false
    @State private var saveError: String?
    @State private var storedNewVNCPassword = false

    private let allowsMacHighPerformance: Bool
    private let mode: ConnectionEditorMode
    private let defaultGroupID: UUID?
    private let onSaved: ((ConnectionProfile) -> Void)?

    public init(
        mode: ConnectionEditorMode,
        defaultGroupID: UUID? = nil,
        allowsMacHighPerformance: Bool = false,
        onSaved: ((ConnectionProfile) -> Void)? = nil
    ) {
        self.allowsMacHighPerformance = allowsMacHighPerformance
        self.mode = mode
        self.defaultGroupID = defaultGroupID
        self.onSaved = onSaved
        switch mode {
        case .create(let section):
            var draft = ConnectionProfile.draft(section: section)
            draft.groupID = defaultGroupID
            _draft = State(initialValue: draft)
        case .edit(let profile):
            _draft = State(initialValue: profile)
        }
    }

    public var body: some View {
        Group {
            if horizontalSizeClass == .compact {
                compactLayout
            } else {
                regularLayout
            }
        }
        .onAppear {
            applySettingsDefaults()
            guard !loadedSecrets else { return }
            loadedSecrets = true
            if !isCreating && draft.usesProxmox {
                proxmox.restore(draft)
            } else if draft.usesMacHighPerformance {
                if !isCreating && !hpLoaded {
                    hpLoaded = true
                    hpPassword = store.hpPassword(for: draft) ?? ""
                    hpRemember = !hpPassword.isEmpty
                }
            } else if !isCreating && !draft.usesSunshine {
                if draft.usesSpice {
                    spiceTicket = OpenScreensCredentials.secret(kind: OpenScreensCredentials.spiceTicketKind, for: draft.id) ?? ""
                    rememberTicket = !spiceTicket.isEmpty
                } else {
                    password = OpenScreensCredentials.password(for: draft.id) ?? ""
                    rememberVNC = !password.isEmpty
                }
            }
        }
        .onChange(of: draft.trimmedHost) { _, _ in invalidateRoute() }
        .onChange(of: routeChoice) { _, _ in invalidateRoute() }
        .onChange(of: store.hpTunnelRevision(draft.tunnelID)) { _, _ in invalidateRoute() }
        .onChange(of: draft.port) { _, _ in
            password = ""
            rememberVNC = false
            removeVNC = true
        }
        .onChange(of: draft.spiceTLSPort) { _, _ in
            spiceTicket = ""
            rememberTicket = false
            removeTicket = true
        }
        .sheet(item: $newTunnel) { tunnel in
            TunnelEditor(tunnel: tunnel, legacy: legacySource,
                         allowedKinds: (draft.protocolKind ?? .vnc).availableTunnelKinds) { saved in
                selectTunnel(.named(saved.id))
            }
        }
        .onDisappear { proxmox.clear() }
        .alert(
            "Cannot Save Connection",
            isPresented: Binding(
                get: { saveError != nil },
                set: { presented in if !presented { saveError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    // MARK: - Layouts

    private var regularLayout: some View {
        HStack(spacing: 0) {
            sectionRail
                .frame(width: 196)

            Divider()

            VStack(spacing: 0) {
                header
                Form {
                    sectionContent
                }
                .modifier(EditorFormStyle())
                Divider()
                actionBar
            }
        }
    }

    private var compactLayout: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .accessibilityLabel("Cancel editing")

                Spacer()

                Text(title)
                    .font(.headline)

                Spacer()

                Button("Save") {
                    save()
                }
                .fontWeight(.semibold)
                .disabled(!canSave)
                .accessibilityLabel("Save connection")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            Form {
                connectionSection
                securitySection
                displaySection
                controlsSection
                librarySection
                if draft.usesVNC {
                    Section {
                        DisclosureGroup("Advanced") { streamingOptions }
                    }
                }
            }
            .modifier(EditorFormStyle())
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.title3.weight(.semibold))
                Text(headerSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 4)
    }

    private var sectionRail: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Settings")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 16)
                .padding(.bottom, 4)

            ForEach(EditorSection.allCases.filter { $0 != .advanced || draft.usesVNC }) { section in
                Button {
                    selectedSection = section
                } label: {
                    Label(section.title, systemImage: section.systemImage)
                        .font(.subheadline.weight(selectedSection == section ? .semibold : .regular))
                        .foregroundStyle(selectedSection == section ? Theme.Colors.accent : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                        .padding(.horizontal, 10)
                        .background {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(selectedSection == section ? Theme.Colors.accent.opacity(0.12) : .clear)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selectedSection == section ? .isSelected : [])
            }

            Spacer()
        }
        .padding(.horizontal, 8)
        .background(Color.primary.opacity(0.025))
    }

    private var actionBar: some View {
        HStack {
            Button("Cancel", role: .cancel) {
                dismiss()
            }
            .controlSize(.large)
            .keyboardShortcut(.cancelAction)

            Spacer()

            Button("Save") {
                save()
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSave)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial)
    }

    // MARK: - Editor sections

    @ViewBuilder
    private var sectionContent: some View {
        switch selectedSection {
        case .connection: connectionSection
        case .security: securitySection
        case .display: displaySection
        case .controls: controlsSection
        case .library: librarySection
        case .advanced: Section { streamingOptions } header: { Text("Advanced") }
        }
    }

    @ViewBuilder
    private var connectionSection: some View {
        Section {
            ConnectionProtocolPicker(selection: Binding(
                get: { draft.protocolKind ?? .vnc },
                // Avoid the isolated method-reference thunk that crashes Swift 6.3.3 in Release.
                set: { kind in selectProtocol(kind) }
            ), allowsHP: allowsMacHighPerformance || draft.usesMacHighPerformance)
            if draft.usesSunshine {
                TextField("Sunshine address", text: Binding(
                    get: { sunshineAddress ?? draft.sunshineEndpoint?.address ?? draft.host },
                    set: { input in
                        sunshineAddress = input
                        let parsed = SunshineEndpoint(input)
                        draft.host = parsed?.host ?? ""
                        draft.port = parsed?.port ?? SunshineEndpoint.defaultPort
                    }
                ), prompt: Text("host:47989"))
                .modifier(HostInputStyle())
            } else {
                TextField("Hostname", text: Binding(
                    get: { draft.host },
                    set: { value in
                        guard value != draft.host else { return }
                        if draft.usesProxmox { resetProxmoxOrigin() }
                        draft.host = value
                    }
                ), prompt: Text("hostname or IP address"))
                    .modifier(HostInputStyle())
            }
            if draft.usesProxmox {
                TextField("HTTPS Port", text: Binding(
                    get: { draft.connectionPort == 0 ? "" : String(draft.connectionPort) },
                    set: { text in
                        let port = Int(text) ?? 0
                        guard port != draft.connectionPort else { return }
                        resetProxmoxOrigin()
                        draft.proxmoxPort = port
                    }
                ))
                .monospacedDigit()
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            } else if draft.usesSpice {
                TextField("TLS Port", value: Binding(
                    get: { draft.connectionPort }, set: { draft.spiceTLSPort = $0 }
                ), format: .number.grouping(.never))
                .monospacedDigit()
            } else if draft.usesVNC {
                TextField("Port", value: $draft.port, format: .number)
                    .monospacedDigit()
            }
            tunnelPicker
            if !draft.usesMacHighPerformance && (!draft.usesProxmox || draft.proxmoxVMID != nil) {
                Picker("System", selection: $draft.platform) {
                    ForEach(RemoteOS.allCases) { platform in
                        Text(platform.title).tag(platform)
                    }
                }
                .onChange(of: draft.platform) { _, _ in
                    if draft.supportedDisconnectAction == .none { draft.disconnectAction = nil }
                }
            }
            if unsupportedTunnel {
                Label("This protocol does not support the selected tunnel.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.Colors.danger)
            }
            if !draft.usesProxmox || draft.proxmoxVMID != nil {
                if !draft.isValid && !unsupportedTunnel {
                    Label(
                        missingFieldsMessage,
                        systemImage: "exclamationmark.circle.fill"
                    )
                    .font(.footnote)
                    .foregroundStyle(Theme.Colors.danger)
                }
            }
        } header: {
            Text("Connection")
        } footer: {
            Text(addressFooter)
            if case .edit(let old) = mode, old.usesSunshine, old.sunshineEndpoint != draft.sunshineEndpoint {
                Text("Saving this change removes the saved Sunshine pairing.")
            } else if case .edit(let old) = mode, (old.protocolKind ?? .vnc) != (draft.protocolKind ?? .vnc) {
                if Self.sameMacAccount(old, draft) &&
                    ((old.usesVNC && draft.usesMacHighPerformance && hpRemember && !hpPassword.isEmpty) ||
                     (old.usesMacHighPerformance && draft.usesVNC && rememberVNC && !password.isEmpty)) {
                    Text("The password will be saved for the selected protocol.")
                } else {
                    Text("Saving a different protocol removes the previous protocol’s saved password or ticket.")
                }
            }
        }

        if draft.usesProxmox && !unsupportedTunnel {
            ProxmoxChooser(draft: $draft, lookup: proxmox)
        }

    }

    private var librarySection: some View {
        Section {
            if !draft.usesProxmox || draft.proxmoxVMID != nil {
                TextField("Name", text: $draft.name, prompt: Text("Studio Mac"))
            }
            if draft.section == .custom, !store.groups.isEmpty {
                Picker("Group", selection: $draft.groupID) {
                    Text("None").tag(UUID?.none)
                    ForEach(store.groups) { group in
                        Text(group.name).tag(UUID?.some(group.id))
                    }
                }
                .pickerStyle(.menu)
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Tile Colour")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TilePalettePicker(selection: $draft.palette)
            }
            .padding(.vertical, 2)

            Toggle("Favorite", isOn: $draft.isFavorite)
        } header: {
            Text("Library")
        } footer: {
            Text("The colour appears only on this connection's library tile.")
        }
    }

    @ViewBuilder
    private var securitySection: some View {
        if draft.usesSunshine {
            Section {
                Label("Pair with a PIN", systemImage: "lock.shield")
                Text("When you connect, enter the PIN shown here in the Sunshine web interface on your host.")
                Text("The pairing is stored in Keychain on this device only.")
            } header: { Text("Authentication") }
        } else if draft.usesMacHighPerformance {
            Section {
                TextField("User Name", text: hpUsername).modifier(PlainInputStyle())
                    .usernameMenu(.macHighPerformance, query: draft.username, saved: store.connections, host: draft.trimmedHost) {
                        hpUsername.wrappedValue = $0
                    }
                ConnectionPasswordField(password: Binding(
                    get: { hpPassword }, set: { hpPassword = $0; hpPasswordChanged = true }
                ), remember: Binding(
                    get: { hpRemember },
                    set: { hpRemember = $0; declinedHP = !$0; hpPasswordChanged = true }
                ))
                if hpRemember {
                    if !ConnectionProfile.validHPPassword(hpPassword) {
                        Text("Use up to 63 UTF-8 bytes without null characters.").foregroundStyle(.red)
                    }
                }
            } header: {
                Text("Authentication")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if hpRemember { Text("Passwords are stored in the system Keychain for this connection.") }
                    Text("Scrctl cannot verify this Mac’s identity. Only connect on a trusted network.")
                }
            }
        } else if draft.usesProxmox {
            Section {
                if let pin = draft.proxmoxFingerprint {
                    Text("Trusted SHA-256 Fingerprint")
                    Text(verbatim: pin)
                        .font(.caption.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Button("Forget Certificate") { resetProxmoxOrigin() }
                }
                if let account = ProxmoxAccount(draft), ProxmoxSessions.shared.signedIn(account) {
                    Button("Sign Out of Proxmox VE") {
                        proxmox.clear(keepingPassword: true)
                        ProxmoxSessions.shared.signOut(account)
                    }
                }
            } header: {
                Text("Security")
            }
        } else if draft.usesSpice {
            Section {
                ConnectionPasswordField(password: $spiceTicket, remember: Binding(
                    get: { rememberTicket }, set: { rememberTicket = $0; removeTicket = !$0 }
                ), ticket: true)
            } header: {
                Text("Authentication")
            } footer: {
                if rememberTicket { Text("The ticket is stored separately from your VNC password in Keychain.") }
            }

            Section {
                TextEditor(text: Binding(
                    get: { draft.spiceCAPEM ?? "" }, set: { draft.spiceCAPEM = $0 }
                ))
                .font(.caption.monospaced())
                .frame(minHeight: 120)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .accessibilityLabel("CA Certificate (PEM)")
                if !draft.spiceCAIsValid {
                    Label("Paste only PEM certificates, up to 256 KiB. Do not include private keys.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Theme.Colors.danger)
                }
            } header: {
                Text("CA Certificate (PEM)")
            } footer: {
                Text("Leave empty for public CAs. For a private or self-signed CA, paste its certificate here.")
            }
        } else {
            vncSecuritySection
        }
    }

    @ViewBuilder
    private var vncSecuritySection: some View {
        Section {
            Picker("Authentication", selection: Binding(
                get: { draft.authentication == .macOSAccountSharing ? .macOSAccount : draft.authentication },
                set: { draft.authentication = $0 }
            )) {
                ForEach(AuthenticationMethod.allCases.filter { $0 != .macOSAccountSharing }) { method in
                    Text(method.title).tag(method)
                }
            }

            if draft.authentication.requiresUsername {
                TextField("User Name", text: $draft.username, prompt: Text("Remote account"))
                    .modifier(PlainInputStyle())
                    .usernameMenu(.vnc, query: draft.username, saved: store.connections, host: draft.trimmedHost) { draft.username = $0 }
                    .onChange(of: draft.username) { _, _ in password = ""; removeVNC = true }
            }

            if draft.authentication != .none {
                ConnectionPasswordField(password: $password, remember: Binding(
                    get: { rememberVNC }, set: { rememberVNC = $0; declinedVNC = !$0; removeVNC = !$0 }
                ))
                if let passwordRequiredError {
                    Label(passwordRequiredError, systemImage: "exclamationmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(Theme.Colors.danger)
                }
            }
        } header: {
            Text("Authentication")
        } footer: {
            if rememberVNC && draft.authentication != .none { Text("Passwords are stored in the system Keychain for this connection.") }
        }

    }

    private enum RouteChoice: Hashable {
        case direct, inline, named(UUID), create
    }

    private var routeChoice: RouteChoice {
        if let id = draft.tunnelID { return .named(id) }
        return draft.hasInlineTunnel ? .inline : .direct
    }

    private func selectTunnel(_ choice: RouteChoice) {
        if choice == .create {
            legacySource = nil
            guard let kind = (draft.protocolKind ?? .vnc).availableTunnelKinds.first else { return }
            newTunnel = NamedTunnel(name: "", kind: kind)
            return
        }
        if draft.usesProxmox && choice != routeChoice { resetProxmoxOrigin() }
        draft.ssh = nil
        draft.wireGuardConfig = nil
        draft.openVpnConfig = nil
        draft.tunnelID = nil
        switch choice {
        case .named(let id): draft.tunnelID = id
        case .inline:
            if case .edit(let old) = mode {
                draft.ssh = old.ssh
                draft.wireGuardConfig = old.wireGuardConfig
                draft.openVpnConfig = old.openVpnConfig
            }
        case .direct, .create: break
        }
    }

    @ViewBuilder
    private var tunnelPicker: some View {
        let transport = draft.protocolKind ?? .vnc
        let available = !transport.availableTunnelKinds.isEmpty
        Picker("Tunnel", selection: Binding(get: { routeChoice }, set: { choice in selectTunnel(choice) })) {
            Text("Direct connection").tag(RouteChoice.direct)
            if case .edit(let old) = mode, old.hasInlineTunnel {
                Text("This connection only").tag(RouteChoice.inline).disabled(!draft.usesVNC)
            }
            ForEach(store.tunnels) { tunnel in
                Text(verbatim: "\(tunnel.name) · \(tunnel.kind.rawValue)")
                    .tag(RouteChoice.named(tunnel.id))
                    .disabled(!transport.accepts(tunnel.kind.capabilities))
            }
            if let id = draft.tunnelID, !store.tunnels.contains(where: { $0.id == id }) {
                Text("Unavailable Tunnel").tag(RouteChoice.named(id)).disabled(true)
            }
            Text("New Tunnel…").tag(RouteChoice.create).disabled(!available)
        }
        .disabled(!available && !draft.hasTunnel)
        if !available && !draft.hasTunnel {
            Text("This protocol currently supports direct connections only.").font(.footnote).foregroundStyle(.secondary)
        }
        if routeChoice == .inline && available {
            Button("Save as Shared Tunnel…") {
                legacySource = draft
                guard let kind = transport.availableTunnelKinds.first else { return }
                newTunnel = NamedTunnel(name: draft.name, kind: kind)
            }
        }
        if let id = draft.tunnelID, !store.tunnels.contains(where: { $0.id == id }) {
            Text("Tunnel unavailable. Check its settings before connecting.").foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private var controlsSection: some View {
        if draft.usesMacHighPerformance {
            Section {
                awakeToggle
                Toggle("Start in Observe Mode", isOn: $draft.controls.startInObserveMode)
                #if os(macOS)
                Toggle("Use Shared Clipboard", isOn: Binding(
                    get: { draft.controls.hpSharedClipboard == true },
                    set: { draft.controls.hpSharedClipboard = $0 }
                ))
                #endif
            } header: { Text("Control") } footer: {
                #if os(macOS)
                Text("Share new text only while controlling the active window. Switching windows turns sharing off.")
                #else
                Text("Mac High Performance currently supports US keyboard characters only.")
                #endif
            }
        } else { standardControls }
    }

    @ViewBuilder
    private var standardControls: some View {
        #if os(iOS)
        Section {
            Picker("Cursor Mode", selection: $draft.controls.cursorMode) {
                ForEach(CursorMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.systemImage).tag(mode)
                }
            }
        } header: {
            Text("Pointer")
        } footer: {
            Text(draft.controls.cursorMode.help)
        }
        #endif

        Section {
            awakeToggle
            if !draft.usesSunshine && DisconnectAction.options(for: draft.platform).count > 1 {
                Picker("Before Disconnecting", selection: Binding(
                    get: { draft.supportedDisconnectAction },
                    set: { draft.disconnectAction = $0 == .none ? nil : $0 }
                )) {
                    ForEach(DisconnectAction.options(for: draft.platform), id: \.self) { action in
                        Text(action.title).tag(action)
                    }
                }
            }
            Toggle("Start in Observe Mode", isOn: $draft.controls.startInObserveMode)
            if draft.usesSpice {
                Toggle("Use Shared Clipboard", isOn: Binding(
                    get: { draft.controls.spiceSharedClipboard == true },
                    set: { draft.controls.spiceSharedClipboard = $0 }
                ))
            } else if draft.usesVNC {
                Toggle("Use Shared Clipboard", isOn: $draft.controls.sharedClipboard)
            }
            if !draft.usesSunshine {
                Toggle("Remember Selected Display", isOn: Binding(
                    get: { draft.remembersSelectedDisplay },
                    set: { draft.rememberSelectedDisplay = $0 }
                ))
            }
        } header: {
            Text("Session")
        } footer: {
            if draft.usesSunshine {
                Text("Observe mode disables remote input. Disconnecting leaves the app running on the host.")
            } else if draft.usesSpice {
                Text("A SPICE session started in observe mode stays read-only until you reconnect with control enabled.")
                Text("Shared Clipboard automatically exchanges text with the SPICE guest agent while you have control.")
            } else {
                Text("Observe mode disables remote input. Shared Clipboard automatically exchanges text. You can also send or get text manually.")
            }
        }
    }

    @ViewBuilder
    private var awakeToggle: some View {
        #if os(macOS)
        Toggle("Keep Mac Awake", isOn: $draft.controls.keepScreenAwake)
            .help("Prevent idle sleep during a session. The display can still sleep.")
        #else
        Toggle("Keep Screen Awake", isOn: $draft.controls.keepScreenAwake)
        #endif
    }

    @ViewBuilder
    private var displaySection: some View {
        if draft.usesMacHighPerformance {
            Section {
                HPResolutionPicker(selection: Binding(
                    get: { draft.macDisplaySize ?? .fit }, set: {
                        #if os(macOS)
                        draft.hpFitWindow = draft.followsHPWindow
                        #endif
                        draft.macDisplaySize = $0
                    }
                ), fitWindow: Binding(get: { draft.followsHPWindow }, set: { draft.hpFitWindow = $0 }))
                HPBandwidthPicker(value: $draft.hpBandwidth)
            } header: { Text("Display") } footer: {
                Text("The remote display may go dark during the session.")
            }
        } else {
            standardDisplay
        }
    }

    @ViewBuilder
    private var streamingOptions: some View {
        Picker("JPEG Quality", selection: Binding(
            get: { draft.initialQuality },
            set: { draft.quality = $0 }
        )) {
            ForEach(ConnectionQuality.allCases) { quality in
                Text(quality.title).tag(quality)
            }
        }
        Picker("Frame Update Mode", selection: Binding(
            get: { draft.initialFrameUpdatePolicy },
            set: { draft.frameUpdatePolicy = $0 }
        )) {
            ForEach(FrameUpdatePolicy.allCases) { policy in
                Text(policy.title).tag(policy)
            }
        }
        #if os(macOS)
        .help("Live streaming requires server support. Other servers use on-demand updates.")
        #endif
    }

    private var standardDisplay: some View {
        Section {
            Picker("Display Scaling", selection: $draft.controls.scaling) {
                ForEach([RemoteContentMode.fit, .fill]) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            #if os(iOS)
            Picker("Remote System Scale", selection: Binding(
                get: { draft.controls.remoteScalePercent ?? 100 },
                set: { draft.controls.remoteScalePercent = $0 }
            )) {
                ForEach([100, 125, 150, 175, 200, 225, 250, 300, 350, 400], id: \.self) { percent in
                    Text(Double(percent) / 100, format: .percent).tag(percent)
                }
            }
            #endif
            Toggle(
                "Allow Pinching to Zoom",
                isOn: Binding(
                    get: { draft.controls.zoomEnabled ?? true },
                    set: { draft.controls.zoomEnabled = $0 }
                )
            )
            if draft.usesSunshine {
                SunshineStreamOptions(stream: $draft.sunshineStream)
            } else {
                Toggle("Reconnect Automatically", isOn: $draft.controls.autoReconnect)
            }
        } header: {
            Text("Display")
        } footer: {
            if draft.usesSunshine {
                Text("Sunshine streams in SDR. If HEVC is unavailable, Scrctl uses H.264.")
            } else {
                Text("Scaling controls how the framebuffer fits the session window. Pinching zooms the remote desktop; turn it off to reserve two-finger gestures for scrolling. Automatic reconnect retries up to three times after an unexpected close.")
            }
        }
    }

    private var unsupportedTunnel: Bool {
        guard draft.hasTunnel else { return false }
        if draft.usesSunshine { return true }
        let transport = draft.protocolKind ?? .vnc
        if let id = draft.tunnelID, let named = store.tunnels.first(where: { $0.id == id }) {
            return !transport.accepts(named.kind.capabilities)
        }
        return (draft.usesSpice || draft.usesMacHighPerformance) && draft.hasInlineTunnel
    }

    private var passwordRequiredError: String? {
        guard draft.usesVNC && rememberVNC else { return nil }
        guard draft.authentication != .none, password.isEmpty else { return nil }
        return NSLocalizedString("Enter a password to continue.", comment: "Missing password")
    }

    private var canSave: Bool {
        draft.isValid
            && (!draft.usesMacHighPerformance || !hpRemember || ConnectionProfile.validHPPassword(hpPassword))
            && !proxmox.loading && proxmox.pendingFingerprint == nil
            && (draft.tunnelID == nil || store.tunnels.contains { $0.id == draft.tunnelID })
            && passwordRequiredError == nil
            && !draft.hasTunnelConflict && !unsupportedTunnel
    }

    // MARK: - Actions

    private func resetProxmoxOrigin() {
        proxmox.clear()
        draft.proxmoxVMID = nil
        draft.proxmoxFingerprint = nil
    }

    private var hpUsername: Binding<String> {
        Binding(get: { draft.username }, set: { value in
            if value != draft.username {
                hpPassword = ""
                hpPasswordChanged = true
                draft.username = value
            }
        })
    }

    private func invalidateRoute() {
        password = ""
        rememberVNC = false
        removeVNC = true
        hpPassword = ""
        hpRemember = false
        hpPasswordChanged = false
        spiceTicket = ""
        rememberTicket = false
        removeTicket = true
        protocolDrafts.removeValue(forKey: .proxmox)
        proxmox.clear()
    }

    private func selectProtocol(_ kind: DesktopProtocol) {
        let current = draft.protocolKind ?? .vnc
        guard kind != current else { return }
        if draft.usesProxmox { proxmox.clear(keepingPassword: true) }
        let origin = draft
        protocolDrafts[current] = origin
        if kind == .sunshine || current == .sunshine {
            draft.port = protocolDrafts[kind]?.port ?? (kind == .sunshine ? SunshineEndpoint.defaultPort : 5900)
            sunshineAddress = nil
        }
        if let previous = protocolDrafts[kind] {
            draft.username = previous.username
            draft.authentication = previous.authentication
            draft.platform = previous.platform
            draft.disconnectAction = previous.disconnectAction
            draft.proxmoxVMID = previous.proxmoxVMID
            draft.proxmoxFingerprint = previous.proxmoxFingerprint
            draft.proxmoxPort = previous.proxmoxPort
            draft.spiceCAPEM = previous.spiceCAPEM
        } else {
            draft.clearProxmoxTarget()
            draft.spiceCAPEM = nil
            draft.authentication = .vncPassword
            if current == .proxmox || kind == .proxmox || kind == .spice {
                draft.username = ""
            }
            if kind == .sunshine {
                draft.username = ""
                draft.authentication = .none
                draft.platform = .windows
                draft.disconnectAction = nil
            }
            if kind == .proxmox {
                draft.platform = .generic
                draft.disconnectAction = nil
            }
            if kind == .macHighPerformance {
                draft.authentication = .macOSAccount
                draft.platform = .macos
                draft.disconnectAction = nil
                #if os(macOS)
                if draft.username.isEmpty { draft.username = NSUserName() }
                #endif
            } else if kind == .vnc && current == .macHighPerformance {
                draft.authentication = .macOSAccount
            }
        }
        draft.protocolKind = kind == .vnc ? nil : kind
        guard (current == .vnc && kind == .macHighPerformance) ||
              (current == .macHighPerformance && kind == .vnc) else { return }
        if draft.username.isEmpty { draft.username = origin.username }
        guard Self.sameMacAccount(origin, draft) else { return }
        if kind == .macHighPerformance, origin.authentication.requiresUsername,
           !declinedHP, hpPassword.isEmpty, rememberVNC, ConnectionProfile.validHPPassword(password) {
            hpPassword = password
            hpRemember = true
            hpPasswordChanged = true
        } else if kind == .vnc, !declinedVNC, password.isEmpty, hpRemember,
                  ConnectionProfile.validHPPassword(hpPassword) {
            draft.authentication = .macOSAccount
            password = hpPassword
            rememberVNC = true
        }
    }

    static func sameMacAccount(_ from: ConnectionProfile, _ to: ConnectionProfile) -> Bool {
        let user = from.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return ConnectionProfile.validMacHost(from.trimmedHost) && from.trimmedHost == to.trimmedHost &&
            from.connectionPort == 5900 && to.connectionPort == 5900 &&
            !from.hasInlineTunnel && !to.hasInlineTunnel && from.tunnelID == to.tunnelID &&
            !user.isEmpty && user == to.username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func applySettingsDefaults() {
        guard isCreating, !appliedSettingsDefaults else { return }
        appliedSettingsDefaults = true
        draft.controls.cursorMode = settings.settings.defaultCursorMode
        draft.controls.sharedClipboard = settings.settings.sharedClipboard
        draft.controls.autoReconnect = settings.settings.autoReconnect
    }

    private func save() {
        guard canSave else { return }
        let profile = draft.normalized()
        guard profile.isValid else { return }

        // Write credentials before touching the library so a rejected Keychain
        // write keeps the editor open instead of leaving a connection that
        // silently lacks its password.
        if profile.usesProxmox {
            guard let account = ProxmoxAccount(profile) else { return }
            switch proxmox.passwordChange(for: account) {
            case .save:
                guard OpenScreensCredentials.setSecret(
                    proxmox.password, kind: account.passwordKind, for: profile.id
                ) else {
                    saveError = NSLocalizedString("The password could not be saved to the Keychain.", comment: "PVE password")
                    return
                }
            case .remove:
                guard OpenScreensCredentials.deleteSecret(kind: account.passwordKind, for: profile.id) else {
                    saveError = NSLocalizedString("Could not remove the saved password.", comment: "PVE password")
                    return
                }
            case .unchanged:
                break
            }
            proxmox.clear()
        } else if profile.usesMacHighPerformance {
            guard let account = store.hpAccount(profile) else { return }
            if hpPasswordChanged {
                let ok = hpRemember ? store.hpSecrets.write(account, hpPassword) : store.hpSecrets.remove(account)
                guard ok else {
                    saveError = hpRemember ? String(localized: "The password could not be saved to the Keychain.")
                        : String(localized: "Could not remove the saved password.")
                    return
                }
            }
            hpPassword = ""
            proxmox.clear()
        } else if profile.usesSpice {
            let kind = OpenScreensCredentials.spiceTicketKind
            if !rememberTicket || spiceTicket.isEmpty {
                if !isCreating && removeTicket && !OpenScreensCredentials.deleteSecret(kind: kind, for: profile.id) {
                    saveError = NSLocalizedString("Could not remove the saved password.", comment: "Ticket removal")
                    return
                }
            } else if !OpenScreensCredentials.setSecret(spiceTicket, kind: kind, for: profile.id) {
                saveError = NSLocalizedString("The SPICE ticket could not be saved to Keychain.", comment: "SPICE ticket")
                return
            }
        } else if profile.usesSunshine {
            // Pairing is performed only after opening the saved connection.
            proxmox.clear()
        } else if profile.authentication == .none || !rememberVNC {
            if (!isCreating && (removeVNC || profile.authentication == .none)) || storedNewVNCPassword {
                guard OpenScreensCredentials.deleteSecret(kind: "vnc", for: profile.id) else {
                    saveError = NSLocalizedString("Could not remove the saved password.", comment: "VNC password")
                    return
                }
                storedNewVNCPassword = false
            }
        } else if !OpenScreensCredentials.setPassword(password, for: profile.id) {
            saveError = NSLocalizedString(
                "The password could not be saved to the Keychain.",
                comment: "Keychain write failure"
            )
            return
        } else if isCreating {
            storedNewVNCPassword = true
        }

        if case .edit(let old) = mode, old.ssh?.enabled == true, profile.ssh?.enabled != true {
            OpenScreensCredentials.deleteSecret(kind: "ssh-password", for: profile.id)
            OpenScreensCredentials.deleteSecret(kind: "ssh-passphrase", for: profile.id)
        }

        if case .edit(let old) = mode, let previous = ProxmoxAccount(old), previous != ProxmoxAccount(profile) {
            OpenScreensCredentials.deleteSecret(kind: previous.passwordKind, for: old.id)
        }
        if case .edit(let old) = mode, (old.protocolKind ?? .vnc) != (profile.protocolKind ?? .vnc) {
            // A later edit can also change the host. Do not retain credentials
            // for a protocol that is no longer attached to this profile.
            if old.protocolKind == .spice {
                OpenScreensCredentials.deleteSecret(kind: OpenScreensCredentials.spiceTicketKind, for: old.id)
            } else if old.usesVNC {
                OpenScreensCredentials.deletePassword(for: old.id)
            }
        }
        if isCreating {
            store.add(profile)
        } else {
            store.update(profile)
        }
        if !profile.usesVNC || profile.authentication.requiresUsername {
            RecentUsernames.record(profile.username, for: profile.protocolKind ?? .vnc)
        }
        onSaved?(profile)
        dismiss()
    }

    private var isCreating: Bool {
        if case .create = mode { return true }
        return false
    }

    private var title: String {
        isCreating
            ? NSLocalizedString("New Connection", comment: "Connection editor title")
            : NSLocalizedString("Edit Connection", comment: "Connection editor title")
    }

    private var headerSubtitle: String {
        isCreating
            ? NSLocalizedString("Configure a remote computer", comment: "Connection editor subtitle")
            : draft.endpoint
    }

    private var addressFooter: String {
        if draft.usesSunshine {
            return String(localized: "Enter a host or host:port. The default Sunshine HTTP port is 47989.")
        }
        if draft.usesMacHighPerformance {
            return String(localized: "Use a trusted network. Choose a tunnel that carries TCP and UDP, or connect directly. Manage the password in Security.")
        }
        if draft.usesProxmox {
            return String(localized: "Enter the Proxmox VE server address. Scrctl requests a new SPICE console on each connection.")
        }
        if draft.usesSpice {
            return NSLocalizedString(
                "Use the server’s TLS port. Experimental support covers basic uncompressed drawing on one display channel.",
                comment: "SPICE address"
            )
        }
        guard !draft.trimmedHost.isEmpty else {
            return NSLocalizedString(
                "The server's hostname or IP address. VNC uses port 5900 by default.",
                comment: "Address section footer"
            )
        }
        return String(
            format: NSLocalizedString("Connects to %@.", comment: "Address section footer"),
            draft.endpoint
        )
    }

    private var missingFieldsMessage: String {
        if draft.usesSunshine && draft.sunshineEndpoint == nil {
            return String(localized: "Enter a valid Sunshine host and port.")
        }
        if draft.usesMacHighPerformance {
            if !ConnectionProfile.validMacHost(draft.trimmedHost) { return String(localized: "Enter a private IPv4 address.") }
            if !ConnectionProfile.validMacAccount(draft.username.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return String(localized: "Enter a Mac account of up to 63 UTF-8 bytes.")
            }
        }
        if draft.usesSpice {
            if !(1...65535).contains(draft.connectionPort) {
                return NSLocalizedString("TLS port must be between 1 and 65535.", comment: "SPICE TLS port")
            }
            if !draft.spiceCAIsValid {
                return NSLocalizedString("Check the CA certificate in Security.", comment: "SPICE CA")
            }
        }
        if draft.trimmedName.isEmpty && draft.trimmedHost.isEmpty {
            return NSLocalizedString("Enter a name and a hostname to continue.", comment: "Missing fields")
        }
        if draft.trimmedName.isEmpty {
            return NSLocalizedString("Enter a name in Library to continue.", comment: "Missing fields")
        }
        return NSLocalizedString("Enter a hostname to continue.", comment: "Missing fields")
    }
}

private enum EditorSection: String, CaseIterable, Identifiable {
    case connection
    case security
    case display
    case controls
    case library
    case advanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .connection: NSLocalizedString("Connection", comment: "Editor section")
        case .security: NSLocalizedString("Security", comment: "Editor section")
        case .display: NSLocalizedString("Display", comment: "Editor section")
        case .controls: NSLocalizedString("Controls", comment: "Editor section")
        case .library: NSLocalizedString("Library", comment: "Editor section")
        case .advanced: NSLocalizedString("Advanced", comment: "Editor section")
        }
    }

    var systemImage: String {
        switch self {
        case .connection: "display"
        case .security: "lock.shield"
        case .display: "rectangle.on.rectangle"
        case .controls: "hand.point.up.left"
        case .library: "square.grid.2x2"
        case .advanced: "slider.horizontal.3"
        }
    }
}

private struct EditorFormStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(macOS)
        content.formStyle(.grouped)
        #else
        content
        #endif
    }
}

private struct HostInputStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        content.autocorrectionDisabled()
        #endif
    }
}

struct PlainInputStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        content.autocorrectionDisabled()
        #endif
    }
}

struct ConnectionProtocolPicker: View {
    @Binding var selection: DesktopProtocol
    let allowsHP: Bool
    var quick = false
    var allowsSunshine = true

    var body: some View {
        Picker("Connection Type", selection: $selection) {
            Text("VNC").tag(DesktopProtocol.vnc)
            if allowsHP {
                Text("Mac High Performance (Experimental)").tag(DesktopProtocol.macHighPerformance)
            }
            if allowsSunshine {
                Text("Sunshine").tag(DesktopProtocol.sunshine)
            }
            if !quick {
                Text("SPICE TLS (Experimental)").tag(DesktopProtocol.spice)
                Text("Proxmox VE").tag(DesktopProtocol.proxmox)
            }
        }
        .pickerStyle(.menu)
    }
}

private struct SunshineStreamOptions: View {
    @Binding var stream: SunshineSettings

    var body: some View {
        Picker("Stream resolution", selection: $stream.lowBandwidth) {
            Text(verbatim: "1920 × 1080 · 60 fps").tag(false)
            Text(verbatim: "1280 × 720 · 30 fps").tag(true)
        }
        Stepper(value: $stream.bitrateMbps, in: 1...150) {
            LabeledContent("Video bitrate", value: "\(stream.bitrateMbps) Mbps")
        }
        Toggle("Prefer HEVC", isOn: $stream.preferHEVC)
        Toggle("Play remote audio", isOn: $stream.audio)
    }
}

struct HPResolutionPicker: View {
    @Binding var selection: MacDisplaySize
    @Binding var fitWindow: Bool
    @State private var editing = false
    @State private var width = ""
    @State private var height = ""

    private var custom: MacDisplaySize? {
        MacDisplaySize(rawValue: "\(width)x\(height)" + (selection.scale == 2 ? "@2" : ""))
    }

    var body: some View {
        LabeledContent("Remote resolution") {
            Menu {
                ForEach(MacDisplaySize.allCases, id: \.self) { size in
                    Button { selection = size.withScale(selection.scale) ?? size } label: {
                        if size.mode == selection.mode { Label(size.title, systemImage: "checkmark") }
                        else { Text(verbatim: size.title) }
                    }
                }
                Button("Custom resolution…") {
                    width = selection.fits ? "" : String(selection.width)
                    height = selection.fits ? "" : String(selection.height)
                    editing = true
                }
            } label: { Text(verbatim: selection.title) }
        }
        .disabled(fitWindow)
        #if os(macOS)
        Toggle("Resize remote desktop to fit window", isOn: $fitWindow)
        #endif
        Picker("Display scale", selection: Binding(get: { selection.scale }, set: {
            if let updated = selection.withScale($0) { selection = updated }
        })) {
            Text(verbatim: "1×").tag(1)
            Text(verbatim: "2× HiDPI").tag(2).disabled(selection.withScale(2) == nil)
        }
        .pickerStyle(.menu)
        .alert("Custom resolution", isPresented: $editing) {
            TextField("Width (pt)", text: $width)
            TextField("Height (pt)", text: $height)
            Button("Cancel", role: .cancel) {}
            Button("Apply") { if let custom { selection = custom } }.disabled(custom == nil)
        } message: {
            Text("Enter at least 320 points per side. The maximum is 3840 × 2160 pixels in either orientation. Pixel dimensions must be even.")
        }
    }
}

@MainActor
enum RecentUsernames {
    private static let globalKey = "recentUsers.global"
    private static let hiddenKey = "recentUsers.hidden"
    private static let legacy = [DesktopProtocol.vnc, .macHighPerformance, .proxmox].map { "recentUsers." + $0.rawValue }

    static func names(_ kind: DesktopProtocol, saved: [ConnectionProfile] = [], host: String = "",
                      defaults: UserDefaults = .standard) -> [String] {
        let recent = defaults.stringArray(forKey: globalKey) ?? legacy.flatMap { defaults.stringArray(forKey: $0) ?? [] }
        let accounts = saved.filter { !$0.isDiscovered }
        let local = Set(accounts.filter { !host.isEmpty && $0.trimmedHost.caseInsensitiveCompare(host) == .orderedSame }.map(\.username))
        let sameKind = Set(accounts.filter { ($0.protocolKind ?? .vnc) == kind }.map(\.username))
        var seen = Set(defaults.stringArray(forKey: hiddenKey) ?? [])
        let names = (recent + accounts.map(\.username)).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty && seen.insert($0).inserted }
        func rank(_ name: String) -> Int { local.contains(name) ? 0 : sameKind.contains(name) ? 1 : 2 }
        return names.sorted { rank($0) < rank($1) }
    }

    static func record(_ value: String, for kind: DesktopProtocol, remove: Bool = false,
                       defaults: UserDefaults = .standard) {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind != .spice, !name.isEmpty, name.count <= 256,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return }
        let recent = names(kind, defaults: defaults).filter { $0 != name }
        let hidden = (defaults.stringArray(forKey: hiddenKey) ?? []).filter { $0 != name }
        defaults.set(Array(((remove ? [] : [name]) + recent).prefix(30)), forKey: globalKey)
        defaults.set(remove ? hidden + [name] : hidden, forKey: hiddenKey)
        legacy.forEach { defaults.removeObject(forKey: $0) }
    }

    static func address(_ raw: String, with name: String) -> String {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasScheme = input.lowercased().hasPrefix("vnc://")
        let remainder = input.dropFirst(hasScheme ? 6 : 0)
        let endpoint = remainder.lastIndex(of: "@").map { remainder[remainder.index(after: $0)...] } ?? remainder
        var components = URLComponents()
        components.user = name
        return (hasScheme ? "vnc://" : "") + (components.percentEncodedUser ?? "") + "@" + endpoint
    }
}

extension View {
    @MainActor
    func usernameMenu(_ kind: DesktopProtocol, query: String, saved: [ConnectionProfile] = [],
                      host: String = "", select: @escaping (String) -> Void) -> some View {
        HStack {
            self
            UsernameMenu(kind: kind, query: query, saved: saved, host: host, select: select)
        }
    }
}

private struct UsernameMenu: View {
    let kind: DesktopProtocol
    let query: String
    let saved: [ConnectionProfile]
    let host: String
    let select: (String) -> Void
    @State private var removed = Set<String>()

    var body: some View {
        let names = RecentUsernames.names(kind, saved: saved, host: host).filter { !removed.contains($0) }
        let matches = names.filter { $0.lowercased().hasPrefix(query.lowercased()) }
        if !names.isEmpty {
            Menu {
                ForEach(matches.isEmpty || names.contains(query) ? names : matches, id: \.self) { name in
                    Button { select(name) } label: { Text(verbatim: name) }
                }
                Divider()
                Menu("Remove from history") {
                    ForEach(names, id: \.self) { name in
                        Button(role: .destructive) {
                            RecentUsernames.record(name, for: kind, remove: true)
                            removed.insert(name)
                        } label: { Text(verbatim: name) }
                    }
                }
            } label: {
                Label("Recent usernames", systemImage: "chevron.down").labelStyle(.iconOnly)
            }
            .fixedSize()
        }
    }
}

struct ConnectionPasswordField: View {
    @Binding var password: String
    var remember: Binding<Bool>?
    var ticket = false
    var temporaryLogin = false
    var customLabel: LocalizedStringKey?
    var prompt: Text?
    @State private var revealed = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        if let remember {
            Toggle(ticket ? "Remember ticket" : "Remember password for this connection", isOn: Binding(
                get: { remember.wrappedValue },
                set: { enabled in
                    remember.wrappedValue = enabled
                    if !enabled { password = "" }
                }
            ))
        }
        if remember?.wrappedValue != false || temporaryLogin {
            HStack {
                Group {
                    if revealed {
                        TextField(label, text: $password, prompt: prompt)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    } else {
                        SecureField(label, text: $password, prompt: prompt)
                    }
                }
                .textContentType(.password)
                .autocorrectionDisabled()
                Button { revealed.toggle() } label: {
                    Image(systemName: revealed ? "eye.slash" : "eye")
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(revealed ? Text("Hide Password") : Text("Show Password"))
            }
            .onChange(of: scenePhase) { if scenePhase != .active { revealed = false } }
            .onChange(of: password) { if password.isEmpty { revealed = false } }
            .onDisappear { revealed = false }
        }
    }

    private var label: LocalizedStringKey {
        if let customLabel { return customLabel }
        if ticket { return "SPICE Ticket" }
        return temporaryLogin && remember?.wrappedValue == false ? "Password for this login only" : "Password"
    }
}

struct HPBandwidthPicker: View {
    @Binding var value: UInt16?
    @State private var custom: UInt16 = 15

    var body: some View {
        DisclosureGroup("Advanced") {
            Picker("Bandwidth preference", selection: Binding<Int>(
                get: { min(3, Int(value ?? 0)) },
                set: { choice in
                    if let value, value >= 1000 { custom = value / 1000 }
                    value = choice == 3 ? custom * 1000 : (choice == 0 ? nil : UInt16(choice))
                }
            )) {
                Text("Automatic").tag(0)
                Text("Save data").tag(1)
                Text("Prefer quality").tag(2)
                Text("Custom").tag(3)
            }
            if let rate = value, rate >= 1000 {
                Stepper(value: Binding<Int>(get: { Int(rate / 1000) },
                    set: { value = UInt16($0 * 1000) }), in: 1...60) {
                    Text(verbatim: "\(rate / 1000) Mb/s")
                }
            }
            Text("Suggested bandwidth for the Mac. Packet loss can lower this value. Actual traffic varies.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
