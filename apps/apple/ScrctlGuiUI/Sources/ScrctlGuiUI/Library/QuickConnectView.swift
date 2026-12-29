import SwiftUI

/// One entry form for the protocols exposed by each platform.
public struct QuickConnectView: View {
    @Environment(\.dismiss) private var dismiss

    private let onConnect: (URL) -> Void
    private let onSunshine: ((ConnectionProfile) -> Void)?
    private let onOpenSpice: (() -> Void)?

    private let onPerformance: ((ConnectionProfile, String, Bool) -> Bool)?
    private let onMobileMac: ((ConnectionProfile) -> Void)?
    @Environment(ConnectionStore.self) private var store
    @State private var kind = DesktopProtocol.vnc
    @State private var tunnelID: UUID?
    @State private var remember = false
    @State private var launching = false
    @State private var address = ""
    @State private var sunshineAddress = ""
    @State private var vncAccount = ""
    @State private var macAddress = ""
    @State private var visitedMac = false
    @State private var editedVNC = false
    #if os(macOS)
    @State private var account = NSUserName()
    #else
    @State private var account = ""
    #endif
    @State private var bandwidth: UInt16?
    @State private var size = MacDisplaySize.fit
    #if os(macOS)
    @State private var fitWindow = true
    #else
    @State private var fitWindow = false
    #endif
    @State private var password = ""
    private var host: String { macLink?.host ?? macAddress.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var user: String { macLink?.username ?? account.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canConnect: Bool {
        (tunnelID == nil || store.hpTunnelRevision(tunnelID) != nil)
            && kind == .macHighPerformance && !launching && ConnectionProfile.validMacHost(host)
            && ConnectionProfile.validMacAccount(user) && (onMobileMac != nil || ConnectionProfile.validHPPassword(password))
    }

    private func clearPassword() { password = ""; remember = false }
    @FocusState private var addressFocused: Bool

    public init(onOpenSpice: (() -> Void)? = nil,
                onSunshine: ((ConnectionProfile) -> Void)? = nil,
                onMobileMac: ((ConnectionProfile) -> Void)? = nil,
                onPerformance: ((ConnectionProfile, String, Bool) -> Bool)? = nil,
                onConnect: @escaping (URL) -> Void) {
        self.onSunshine = onSunshine
        self.onMobileMac = onMobileMac
        self.onPerformance = onPerformance
        self.onOpenSpice = onOpenSpice
        self.onConnect = onConnect
    }

    private var link: VNCLink? {
        VNCLink.quick(address, account: vncAccount)
    }

    private var showsError: Bool {
        !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && link == nil
    }

    private var sunshineTarget: SunshineEndpoint? { SunshineEndpoint(sunshineAddress) }

    private var blockedSunshineRoute: Bool {
        if tunnelID != nil { return true }
        guard let sunshineTarget else { return false }
        return store.connections.first(where: { $0.sunshineEndpoint == sunshineTarget })?.isValid == false
    }

    private var connectDisabled: Bool {
        switch kind {
        case .macHighPerformance: !canConnect
        case .sunshine: launching || sunshineTarget == nil || blockedSunshineRoute
        default: link == nil
        }
    }

    private var sunshineField: some View {
        TextField("Sunshine address", text: $sunshineAddress, prompt: Text("host:47989"))
            .focused($addressFocused)
            .onSubmit(connect)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
            .submitLabel(.go)
            #endif
    }

    @ViewBuilder
    private var sunshineHint: some View {
        if tunnelID != nil {
            Text("This protocol does not support the selected tunnel.").foregroundStyle(.red)
            Button("Use a direct connection") { tunnelID = nil }
        } else if blockedSunshineRoute {
            Text("Check the saved Sunshine connection and remove any tunnel.").foregroundStyle(.red)
        } else if !sunshineAddress.isEmpty && sunshineTarget == nil {
            Text("Enter a valid Sunshine host and port.").foregroundStyle(.red)
        } else {
            Text("Enter a host or host:port. The default Sunshine HTTP port is 47989.")
                .foregroundStyle(.secondary)
        }
    }

    public var body: some View {
        #if os(iOS)
        NavigationStack {
            Form {
                if onMobileMac != nil || onSunshine != nil { protocolPicker }
                if kind == .sunshine {
                    Section {
                        sunshineField
                        Text("This protocol currently supports direct connections only.").font(.footnote)
                    } footer: {
                        sunshineHint
                        Text("Scrctl saves the connection so you can reuse its pairing.")
                    }
                } else if kind == .macHighPerformance {
                    Section {
                        TextField("Mac LAN IPv4 address", text: $macAddress)
                            .focused($addressFocused)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        HPQuickTunnelPicker(id: $tunnelID)
                        TextField("Mac account", text: macUser)
                            .usernameMenu(.macHighPerformance, query: user, saved: store.connections, host: host) { macUser.wrappedValue = $0 }
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        resolutionPicker
                    } footer: {
                        Text("Scrctl cannot verify this Mac’s identity. Only connect on a trusted network.")
                        Text("The remote display may go dark during the session.")
                    }
                } else {
                    Section {
                        addressField.accessibilityLabel("Address")
                        vncUserField
                    } footer: {
                        addressHint
                    }
                    if let onOpenSpice {
                        Section {
                            Button {
                                addressFocused = false
                                onOpenSpice()
                                dismiss()
                            } label: {
                                Label("Open SPICE File…", systemImage: "doc")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Quick Connect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect", action: connect)
                        .disabled(connectDisabled)
                }
            }
        }
        .onChange(of: addressFocused) { if !addressFocused { finishAddress() } }
        .onAppear { addressFocused = true }
        #else
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "bolt.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(Theme.Colors.accent)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Quick Connect")
                        .font(.headline)
                    Text(kind == .sunshine ? "Scrctl saves the connection so you can reuse its pairing." : kind == .macHighPerformance
                         ? "Scrctl cannot verify this Mac’s identity. Only connect on a trusted network."
                         : "Open a session by entering its vnc:// address.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if onPerformance != nil || onSunshine != nil { protocolPicker }
            if kind == .sunshine {
                sunshineField
                sunshineHint.font(.footnote)
                Text("This protocol currently supports direct connections only.").font(.footnote).foregroundStyle(.secondary)
            } else if kind == .macHighPerformance {
                TextField("Mac LAN IPv4 address", text: $macAddress).focused($addressFocused)
                if !host.isEmpty && !ConnectionProfile.validMacHost(host) {
                    Text("Enter a private IPv4 address.").foregroundStyle(.red)
                }
                HPQuickTunnelPicker(id: $tunnelID)
                TextField("Mac account", text: macUser)
                    .usernameMenu(.macHighPerformance, query: user, saved: store.connections, host: host) { macUser.wrappedValue = $0 }
                if !user.isEmpty && !ConnectionProfile.validMacAccount(user) {
                    Text("Enter a Mac account of up to 63 UTF-8 bytes.").foregroundStyle(.red)
                }
                ConnectionPasswordField(password: $password).onSubmit(connect)
                if !password.isEmpty && !ConnectionProfile.validHPPassword(password) {
                    Text("Use up to 63 UTF-8 bytes without null characters.").foregroundStyle(Theme.Colors.danger)
                }
                Toggle("Save connection and remember password", isOn: $remember)
                resolutionPicker
                Text("The remote display may go dark during the session.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                addressField
                vncUserField
                addressHint
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                Button("Connect", action: connect)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(connectDisabled)
            }
        }
        .padding(20)
        .onChange(of: host) { clearPassword() }
        .onChange(of: user) { clearPassword() }
        .onChange(of: tunnelID) { clearPassword() }
        .onChange(of: store.hpTunnelRevision(tunnelID)) { clearPassword() }
        .onDisappear { clearPassword() }
        .onChange(of: addressFocused) { if !addressFocused { finishAddress() } }
        .onAppear {
            addressFocused = true
        }
        #endif
    }

    private var protocolPicker: some View {
        ConnectionProtocolPicker(selection: Binding(get: { kind }, set: { next in
            guard next != kind else { return }
            finishAddress()
            if next == .sunshine && sunshineAddress.isEmpty {
                sunshineAddress = kind == .macHighPerformance ? host : link?.host ?? ""
            } else if next == .macHighPerformance && !visitedMac {
                visitedMac = true
                macAddress = link?.host ?? address
                if let name = link?.username, !name.isEmpty { account = name }
            } else if next == .vnc && kind == .macHighPerformance && !editedVNC {
                address = macAddress
                vncAccount = account
                editedVNC = true
            }
            kind = next
            addressFocused = true
        }), allowsHP: onPerformance != nil || onMobileMac != nil, quick: true, allowsSunshine: onSunshine != nil)
    }

    // Commit the split only after editing. Rewriting a live address can lose IME keystrokes.
    private func finishAddress() {
        if kind == .macHighPerformance {
            if let macLink {
                macAddress = macLink.host
                account = macLink.username
            }
        } else if kind == .vnc {
            let parts = VNCLink.splitInput(address)
            address = parts.address
            if let name = parts.account { vncAccount = name }
        }
    }

    private var macLink: VNCLink? {
        guard macAddress.contains("@") || macAddress.contains("＠"),
              let link = VNCLink.parse(userInput: macAddress.replacingOccurrences(of: "＠", with: "@")),
              !link.username.isEmpty, ConnectionProfile.validMacHost(link.host) else { return nil }
        return link
    }

    private var macUser: Binding<String> {
        Binding(get: { macLink?.username ?? account }, set: { finishAddress(); account = $0 })
    }

    private var vncUser: Binding<String> {
        Binding(get: { link?.username ?? vncAccount }, set: { finishAddress(); editedVNC = true; vncAccount = $0 })
    }

    private var vncUserField: some View {
        TextField("User Name", text: vncUser)
            .textContentType(.username)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .usernameMenu(.vnc, query: vncUser.wrappedValue, saved: store.connections,
                          host: link?.host ?? "") { vncUser.wrappedValue = $0 }
            .onSubmit(connect)
    }

    @ViewBuilder private var resolutionPicker: some View {
        HPResolutionPicker(selection: $size, fitWindow: $fitWindow)
        HPBandwidthPicker(value: $bandwidth)
    }

    private var addressField: some View {
        TextField("vnc://user@host:5900", text: Binding(get: { address }, set: { editedVNC = true; address = $0 }))
            .focused($addressFocused)
            .onSubmit(connect)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .submitLabel(.go)
            #else
            .textFieldStyle(.roundedBorder)
            #endif
    }

    private var addressHint: some View {
        Text(showsError ? "Enter a valid vnc:// address." : "Port defaults to 5900.")
            .font(.footnote)
            .foregroundStyle(showsError ? Theme.Colors.danger : Color.secondary)
    }

    private func connect() {
        if kind == .sunshine {
            guard !launching, !blockedSunshineRoute, let onSunshine, let sunshineTarget, let profile = store.openSunshine(sunshineTarget) else { return }
            launching = true
            onSunshine(profile)
            dismiss()
            return
        }
        if kind == .macHighPerformance {
            guard canConnect else { return }
            RecentUsernames.record(user, for: .macHighPerformance)
            var profile = ConnectionProfile(name: host, host: host, protocolKind: .macHighPerformance, username: user)
            profile.tunnelID = tunnelID
            profile.hpBandwidth = bandwidth
            profile.macDisplaySize = size
            profile.hpFitWindow = fitWindow
            profile = profile.normalized()
            if let onMobileMac {
                onMobileMac(profile)
                dismiss()
                return
            }
            guard let onPerformance else { return }
            if remember, let existing = store.connections.first(where: {
                $0.usesMacHighPerformance && $0.host == host && $0.username == user &&
                    $0.tunnelID == tunnelID && ($0.macDisplaySize ?? .fit) == size && $0.followsHPWindow == fitWindow && $0.hpBandwidth == bandwidth
            }) {
                profile = existing
            }
            guard onPerformance(profile, password, remember) else { return }
            launching = true
            clearPassword()
            dismiss()
            return
        }
        guard let link, let url = link.url else { return }
        RecentUsernames.record(link.username, for: .vnc)
        dismiss()
        onConnect(url)
    }
}
