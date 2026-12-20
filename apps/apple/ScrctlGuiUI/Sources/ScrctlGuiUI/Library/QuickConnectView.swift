import SwiftUI

/// One entry form for the protocols exposed by each platform.
public struct QuickConnectView: View {
    @Environment(\.dismiss) private var dismiss

    private let onConnect: (URL) -> Void
    private let onOpenSpice: (() -> Void)?

    private let onPerformance: ((ConnectionProfile, String, Bool) -> Bool)?
    private let onMobileMac: ((ConnectionProfile) -> Void)?
    @Environment(ConnectionStore.self) private var store
    @State private var kind = DesktopProtocol.vnc
    @State private var tunnelID: UUID?
    @State private var remember = false
    @State private var launching = false
    @State private var address = ""
    #if os(macOS)
    @State private var account = NSUserName()
    #else
    @State private var account = ""
    #endif
    @State private var size = MacDisplaySize.hd
    @State private var password = ""
    private var host: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var user: String { account.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canConnect: Bool {
        (tunnelID == nil || store.hpTunnelRevision(tunnelID) != nil)
            && kind == .macHighPerformance && !launching && ConnectionProfile.validMacHost(host)
            && ConnectionProfile.validMacAccount(user) && (onMobileMac != nil || ConnectionProfile.validHPPassword(password))
    }

    private func clearPassword() { password = ""; remember = false }
    @FocusState private var addressFocused: Bool

    public init(onOpenSpice: (() -> Void)? = nil,
                onMobileMac: ((ConnectionProfile) -> Void)? = nil,
                onPerformance: ((ConnectionProfile, String, Bool) -> Bool)? = nil,
                onConnect: @escaping (URL) -> Void) {
        self.onMobileMac = onMobileMac
        self.onPerformance = onPerformance
        self.onOpenSpice = onOpenSpice
        self.onConnect = onConnect
    }

    private var link: VNCLink? {
        VNCLink.parse(userInput: address)
    }

    private var showsError: Bool {
        !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && link == nil
    }

    public var body: some View {
        #if os(iOS)
        NavigationStack {
            Form {
                if onMobileMac != nil { protocolPicker }
                if kind == .macHighPerformance {
                    Section {
                        TextField("Mac LAN IPv4 address", text: $address)
                            .focused($addressFocused)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        HPQuickTunnelPicker(id: $tunnelID)
                        TextField("Mac account", text: $account)
                            .usernameMenu(.macHighPerformance, query: account, saved: store.connections, host: host) { account = $0 }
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
                    } header: {
                        Text("Open a session by entering its vnc:// address.")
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
                        .disabled(kind == .macHighPerformance ? !canConnect : link == nil)
                }
            }
        }
        .onChange(of: kind) { address = ""; addressFocused = true }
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
                    Text(kind == .macHighPerformance
                         ? "Scrctl cannot verify this Mac’s identity. Only connect on a trusted network."
                         : "Open a session by entering its vnc:// address.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if onPerformance != nil { protocolPicker }
            if kind == .macHighPerformance {
                TextField("Mac LAN IPv4 address", text: $address).focused($addressFocused)
                if !host.isEmpty && !ConnectionProfile.validMacHost(host) {
                    Text("Enter a private IPv4 address.").foregroundStyle(.red)
                }
                HPQuickTunnelPicker(id: $tunnelID)
                TextField("Mac account", text: $account)
                    .usernameMenu(.macHighPerformance, query: account, saved: store.connections, host: host) { account = $0 }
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
                    .disabled(kind == .macHighPerformance ? !canConnect : link == nil)
            }
        }
        .padding(20)
        .onChange(of: kind) { address = ""; clearPassword(); addressFocused = true }
        .onChange(of: host) { clearPassword() }
        .onChange(of: user) { clearPassword() }
        .onChange(of: tunnelID) { clearPassword() }
        .onChange(of: store.hpTunnelRevision(tunnelID)) { clearPassword() }
        .onDisappear { clearPassword() }
        .onAppear {
            addressFocused = true
        }
        #endif
    }

    private var protocolPicker: some View {
        ConnectionProtocolPicker(selection: $kind, allowsHP: true, quick: true)
    }

    private var resolutionPicker: some View {
        HPResolutionPicker(selection: $size)
    }

    private var addressField: some View {
        TextField("vnc://user@host:5900", text: $address)
            .focused($addressFocused)
            .onSubmit(connect)
            .usernameMenu(.vnc, query: link?.username ?? "", saved: store.connections, host: link?.host ?? "") {
                address = RecentUsernames.address(address, with: $0)
            }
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
        if kind == .macHighPerformance {
            guard canConnect else { return }
            RecentUsernames.record(user, for: .macHighPerformance)
            var profile = ConnectionProfile(name: host, host: host, protocolKind: .macHighPerformance, username: user)
            profile.tunnelID = tunnelID
            profile.macDisplaySize = size
            profile = profile.normalized()
            if let onMobileMac {
                profile.controls.hpControlOnConnect = true
                onMobileMac(profile)
                dismiss()
                return
            }
            guard let onPerformance else { return }
            if remember, let existing = store.connections.first(where: {
                $0.usesMacHighPerformance && $0.host == host && $0.username == user &&
                    $0.tunnelID == tunnelID && ($0.macDisplaySize ?? .hd) == size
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
