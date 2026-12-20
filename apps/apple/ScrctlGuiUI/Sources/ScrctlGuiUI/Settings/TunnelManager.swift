import ScrctlGuiCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

struct TunnelManager: View {
    @Environment(ConnectionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var editing: NamedTunnel?
    @State private var deleting: NamedTunnel?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.tunnels) { tunnel in
                    let users = store.tunnelUsers(tunnel.id)
                    HStack {
                        Button { editing = tunnel } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: tunnel.name)
                                Text(verbatim: ([tunnel.kind.rawValue] + users.map(\.name)).joined(separator: " · "))
                                    .foregroundStyle(.secondary).font(.caption).lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button(role: .destructive) { deleting = tunnel } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete Tunnel")
                        .disabled(!users.isEmpty)
                    }
                }
                Button { editing = NamedTunnel(name: "", kind: .ssh) } label: {
                    Label("New Tunnel…", systemImage: "plus")
                }
            }
            .navigationTitle("Tunnels")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $editing) { tunnel in
                TunnelEditor(tunnel: tunnel)
            }
            .alert("Delete Tunnel", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), presenting: deleting) { value in
                Button("Delete", role: .destructive) {
                    do { try store.deleteTunnel(value) } catch { message = error.localizedDescription }
                }
                Button("Cancel", role: .cancel) {}
            } message: { value in Text(verbatim: value.name) }
            .alert("Tunnels", isPresented: Binding(
                get: { message != nil }, set: { if !$0 { message = nil } }
            )) { Button("OK", role: .cancel) {} } message: { Text(message ?? "") }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 380)
        #endif
    }
}

struct TunnelEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ConnectionStore.self) private var store
    @Environment(SSHKeyVault.self) private var keyVault
    @State private var tunnel: NamedTunnel
    @State private var loaded = false
    @State private var unavailable = false
    @State private var message: String?
    @State private var wireGuardConfig: String?
    @State private var openVpnConfig: String?
    private let legacy: ConnectionProfile?
    private let allowedKinds: [TunnelKind]
    private let onSaved: (NamedTunnel) -> Void
    @State private var sshHost = ""
    @State private var sshPort = "22"
    @State private var sshUsername = ""
    @State private var sshAuthMethod: SSHAuthMethod = .password
    @State private var sshPassword = ""
    @State private var sshKeyPath = ""
    @State private var sshKeyPassphrase = ""
    @State private var sshFingerprint = ""
    @State private var sshImportedKeyID: UUID?
    @State private var importingSSHKey = false
    @State private var sshKeyImportError: String?
    #if os(macOS)
    @State private var sshKeyFiles: [SSHKeyFile] = []
    #endif
    @State private var importingWireGuard = false
    @State private var wireGuardFileName: String?
    @State private var wireGuardImportError: String?
    @State private var importingOpenVpn = false
    @State private var openVpnFileName: String?
    @State private var openVpnImportError: String?
    @State private var openVpnSummary: String?
    private static let wireGuardByteLimit = 64 * 1024
    private static let openVpnByteLimit = 256 * 1024


    init(tunnel: NamedTunnel, legacy: ConnectionProfile? = nil,
         allowedKinds: [TunnelKind] = TunnelKind.allCases, onSaved: @escaping (NamedTunnel) -> Void = { _ in }) {
        _tunnel = State(initialValue: tunnel)
        self.legacy = legacy
        self.allowedKinds = allowedKinds
        self.onSaved = onSaved
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $tunnel.name)
                    Picker("Type", selection: $tunnel.kind) {
                        ForEach(allowedKinds, id: \.self) { kind in
                            Text(verbatim: kind.rawValue).tag(kind)
                        }
                    }
                } footer: {
                    let users = store.tunnelUsers(tunnel.id)
                    if !users.isEmpty {
                        Text("Changes apply to all listed connections the next time they connect.")
                        Text(verbatim: users.map(\.name).joined(separator: ", "))
                    }
                }
                if let message { Text(message).foregroundStyle(.red) }
                if !unavailable {
                    switch tunnel.kind {
                    case .ssh: sshSection
                    case .wireGuard: wireGuardSection
                    case .openVPN: openVPNSection
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Tunnel")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(unavailable || tunnel.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  !allowedKinds.contains(tunnel.kind) || configuration?.isValid != true)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 480)
        #endif
        .onAppear(perform: load)
    }

    private var configuration: TunnelConfiguration? {
        switch tunnel.kind {
        case .ssh:
            guard sshValidationError == nil else { return nil }
            let key = sshAuthMethod == .privateKey
            let ssh = SSHProfile(enabled: true, host: sshHost.trimmingCharacters(in: .whitespacesAndNewlines),
                                 port: sshPortNumber ?? 0, username: sshUsername.trimmingCharacters(in: .whitespacesAndNewlines),
                                 authMethod: sshAuthMethod, keyPath: key && sshImportedKeyID == nil ? sshKeyPath : "",
                                 importedKeyID: key ? sshImportedKeyID : nil,
                                 hostKeyFingerprint: sshFingerprint.trimmingCharacters(in: .whitespacesAndNewlines))
            return .ssh(ssh, secret: key ? sshKeyPassphrase : sshPassword)
        case .wireGuard: return wireGuardConfig.map(TunnelConfiguration.wireGuard)
        case .openVPN: return openVpnConfig.map(TunnelConfiguration.openVPN)
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        #if os(macOS)
        sshKeyFiles = SSHKeyCatalog.available()
        #endif
        let configuration: TunnelConfiguration
        if let legacy {
            if let ssh = legacy.ssh, ssh.enabled {
                let kind = ssh.authMethod == .privateKey ? "ssh-passphrase" : "ssh-password"
                configuration = .ssh(ssh, secret: OpenScreensCredentials.secret(kind: kind, for: legacy.id) ?? "")
            } else if let text = legacy.wireGuardConfig {
                configuration = .wireGuard(text)
            } else if let text = legacy.openVpnConfig {
                configuration = .openVPN(text)
            } else { return }
            tunnel.kind = configuration.kind
        } else {
            guard store.tunnels.contains(where: { $0.id == tunnel.id }) else { return }
            do { configuration = try tunnel.configuration(using: store.tunnelSecrets) }
            catch { unavailable = true; message = error.localizedDescription; return }
        }
        switch configuration {
        case .ssh(let ssh, let secret):
            sshHost = ssh.host.isEmpty ? legacy?.trimmedHost ?? "" : ssh.host
            sshPort = String(ssh.port)
            sshUsername = ssh.username
            sshAuthMethod = ssh.authMethod
            sshKeyPath = ssh.importedKeyID == nil ? ssh.keyPath : ""
            sshImportedKeyID = ssh.importedKeyID
            sshFingerprint = ssh.hostKeyFingerprint
            if sshAuthMethod == .password { sshPassword = secret } else { sshKeyPassphrase = secret }
        case .wireGuard(let text): wireGuardConfig = text
        case .openVPN(let text):
            openVpnConfig = text
            openVpnSummary = Self.openVpnSummary(for: text)
        }
    }

    private func save() {
        guard let configuration, !unavailable else { return }
        do {
            let saved = try store.saveTunnel(tunnel, configuration: configuration)
            if tunnel.kind == .ssh { RecentUsernames.record(sshUsername, for: .vnc) }
            onSaved(saved)
            dismiss()
        } catch { message = error.localizedDescription }
    }

    private enum KeyChoice: Hashable {
        case none, imported(UUID), file(String)
    }

    private var keySelection: Binding<KeyChoice> {
        Binding(get: {
            if let id = sshImportedKeyID { return .imported(id) }
            return sshKeyPath.isEmpty ? .none : .file(sshKeyPath)
        }, set: { choice in
            sshKeyPassphrase = ""
            sshKeyPath = ""
            sshImportedKeyID = nil
            switch choice {
            case .none: break
            case .imported(let id): sshImportedKeyID = id
            case .file(let path): sshKeyPath = path
            }
        })
    }

    private var keyPicker: some View {
        Group {
            Picker("Private key", selection: keySelection) {
                Text("Choose a key…").tag(KeyChoice.none)
                Section("Saved Keys") {
                    ForEach(keyVault.keys) { key in
                        Text(verbatim: key.name).tag(KeyChoice.imported(key.id))
                    }
                    if let id = sshImportedKeyID, !keyVault.keys.contains(where: { $0.id == id }) {
                        Text("Unavailable Key").tag(KeyChoice.imported(id)).disabled(true)
                    }
                }
                #if os(macOS)
                Section("Keys from ~/.ssh") {
                    ForEach(sshKeyFiles) { file in
                        Text(verbatim: file.name).tag(KeyChoice.file(file.path))
                    }
                    if !sshKeyPath.isEmpty, !sshKeyFiles.contains(where: { $0.path == sshKeyPath }) {
                        Text(verbatim: URL(fileURLWithPath: sshKeyPath).lastPathComponent).tag(KeyChoice.file(sshKeyPath))
                    }
                }
                #endif
            }
            HStack {
                Button("Import Key…") { importingSSHKey = true }
                #if os(macOS)
                Button("Browse…") { chooseSSHKeyFile() }
                #endif
            }
            .buttonStyle(.borderless)
            if let error = sshKeyImportError { Text(error).foregroundStyle(.red) }
        }
    }

    private func sshIdentity(_ field: Binding<String>) -> Binding<String> {
        Binding(get: { field.wrappedValue }, set: { next in
            if field.wrappedValue != next { sshPassword = "" }
            field.wrappedValue = next
        })
    }

    private var sshSection: some View {
        Section {
            TextField("SSH host", text: sshIdentity($sshHost))
                .modifier(PlainInputStyle())
            TextField("SSH port", text: sshIdentity($sshPort))
                .modifier(PlainInputStyle())
                .monospacedDigit()
            TextField("SSH user name", text: sshIdentity($sshUsername))
                .usernameMenu(.vnc, query: sshUsername, saved: store.connections, host: sshHost) { sshIdentity($sshUsername).wrappedValue = $0 }
                .modifier(PlainInputStyle())

            Picker("SSH authentication", selection: $sshAuthMethod) {
                Text("Password").tag(SSHAuthMethod.password)
                Text("Private Key").tag(SSHAuthMethod.privateKey)
            }

            if sshAuthMethod == .password {
                ConnectionPasswordField(password: $sshPassword, customLabel: "SSH password")
                    .modifier(PlainInputStyle())
            } else {
                keyPicker
                ConnectionPasswordField(password: $sshKeyPassphrase, customLabel: "Key passphrase", prompt: Text("Optional"))
                    .modifier(PlainInputStyle())
            }

            TextField("Host key SHA-256 (optional)", text: $sshFingerprint)
                .modifier(PlainInputStyle())

            if let error = sshValidationError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Theme.Colors.danger)
            }
        } header: {
            Text("SSH Tunnel")
        } footer: {
            Text("The destination is resolved by the SSH host.")
        }
        .fileImporter(
            isPresented: $importingSSHKey,
            allowedContentTypes: [.data]
        ) { result in
            switch result {
            case .success(let url):
                importSSHKey(from: url)
            case .failure(let error):
                sshKeyImportError = error.localizedDescription
            }
        }
    }

    private var wireGuardSection: some View {
        Section {
            if wireGuardConfig != nil {
                VStack(alignment: .leading, spacing: 3) {
                    Text(wireGuardFileName ?? NSLocalizedString("WireGuard configuration", comment: "WireGuard file fallback"))
                        .font(.subheadline)
                        .lineLimit(1)
                    Text(wireGuardSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Button("Remove Configuration", role: .destructive) {
                    wireGuardConfig = nil
                    wireGuardFileName = nil
                    wireGuardImportError = nil
                }
            } else {
                Button {
                    importingWireGuard = true
                } label: {
                    Label("Import WireGuard Configuration…", systemImage: "doc.badge.plus")
                }
            }

            if let error = wireGuardImportError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Theme.Colors.danger)
            }
        } header: {
            Text("WireGuard")
        } footer: {
            Text("Import a wg-quick .conf file (64 KiB maximum).")
        }
        .fileImporter(
            isPresented: $importingWireGuard,
            allowedContentTypes: [.data]
        ) { result in
            switch result {
            case .success(let url):
                importWireGuardConfig(from: url)
            case .failure(let error):
                wireGuardImportError = error.localizedDescription
            }
        }
    }

    private var openVPNSection: some View {
        Section {
            if openVpnConfig != nil {
                VStack(alignment: .leading, spacing: 3) {
                    Text(openVpnFileName ?? NSLocalizedString("OpenVPN profile", comment: "OpenVPN file fallback"))
                        .font(.subheadline)
                        .lineLimit(1)
                    if let openVpnSummary {
                        Text(openVpnSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                Button("Remove Configuration", role: .destructive) {
                    openVpnConfig = nil
                    openVpnFileName = nil
                    openVpnSummary = nil
                    openVpnImportError = nil
                }
            } else {
                Button {
                    importingOpenVpn = true
                } label: {
                    Label("Import OpenVPN Profile…", systemImage: "doc.badge.plus")
                }
            }

            if let error = openVpnImportError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Theme.Colors.danger)
            }
        } header: {
            Text("OpenVPN")
        } footer: {
            Text("Import an .ovpn profile with embedded certificates (256 KiB maximum).")
        }
        .fileImporter(
            isPresented: $importingOpenVpn,
            allowedContentTypes: [.data]
        ) { result in
            switch result {
            case .success(let url):
                importOpenVpnConfig(from: url)
            case .failure(let error):
                openVpnImportError = error.localizedDescription
            }
        }
    }

    private var wireGuardSummary: String {
        guard let text = wireGuardConfig else { return "" }
        let size = ByteCountFormatter.string(
            fromByteCount: Int64(text.utf8.count),
            countStyle: .file
        )
        let endpoint = text
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .first { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("endpoint") }
        guard let endpoint else { return size }
        return "\(endpoint.trimmingCharacters(in: .whitespaces)) · \(size)"
    }

    private func importWireGuardConfig(from url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }

        do {
            guard url.pathExtension.lowercased() == "conf" else {
                throw WireGuardImportError(NSLocalizedString("Choose a WireGuard .conf file.", comment: "WireGuard import error"))
            }

            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }

            var data = Data()
            while data.count <= Self.wireGuardByteLimit,
                  let chunk = try handle.read(upToCount: 16 * 1024),
                  !chunk.isEmpty {
                data.append(chunk)
            }
            guard data.count <= Self.wireGuardByteLimit else {
                throw WireGuardImportError(
                    NSLocalizedString("WireGuard configurations must be 64 KiB or smaller.", comment: "WireGuard import error")
                )
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw WireGuardImportError(
                    NSLocalizedString("The WireGuard configuration is not UTF-8 text.", comment: "WireGuard import error")
                )
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw WireGuardImportError(
                    NSLocalizedString("The WireGuard configuration is empty.", comment: "WireGuard import error")
                )
            }

            wireGuardConfig = text
            wireGuardFileName = url.lastPathComponent
            wireGuardImportError = nil
        } catch {
            wireGuardImportError = error.localizedDescription
        }
    }

    private func importOpenVpnConfig(from url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }

        do {
            guard url.pathExtension.lowercased() == "ovpn" else {
                throw OpenVpnImportError(NSLocalizedString("Choose an OpenVPN .ovpn profile.", comment: "OpenVPN import error"))
            }

            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }

            var data = Data()
            while data.count <= Self.openVpnByteLimit,
                  let chunk = try handle.read(upToCount: 16 * 1024),
                  !chunk.isEmpty {
                data.append(chunk)
            }
            guard data.count <= Self.openVpnByteLimit else {
                throw OpenVpnImportError(
                    NSLocalizedString("OpenVPN profiles must be 256 KiB or smaller.", comment: "OpenVPN import error")
                )
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw OpenVpnImportError(
                    NSLocalizedString("The OpenVPN profile is not UTF-8 text.", comment: "OpenVPN import error")
                )
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OpenVpnImportError(
                    NSLocalizedString("The OpenVPN profile is empty.", comment: "OpenVPN import error")
                )
            }

            let summary: OpenVpnProfileSummary
            do {
                summary = try ScrctlGuiCore.validateOpenvpnProfile(text: text)
            } catch OpenVpnProfileError.Invalid(let reason) {
                throw OpenVpnImportError(reason)
            }

            openVpnConfig = text
            openVpnFileName = url.lastPathComponent
            openVpnSummary = Self.summaryText(summary)
            openVpnImportError = nil
        } catch {
            openVpnImportError = error.localizedDescription
        }
    }

    private static func openVpnSummary(for text: String) -> String? {
        guard let summary = try? ScrctlGuiCore.validateOpenvpnProfile(text: text) else {
            return nil
        }
        return summaryText(summary)
    }

    private static func summaryText(_ summary: OpenVpnProfileSummary) -> String {
        [summary.remote, summary.proto, summary.cipher, summary.tlsWrap]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private func importSSHKey(from url: URL) {
        do {
            let key = try keyVault.importKey(contentsOf: url)
            keySelection.wrappedValue = .imported(key.id)
            sshKeyImportError = nil
        } catch {
            sshKeyImportError = error.localizedDescription
        }
    }

    #if os(macOS)
    private func chooseSSHKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            keySelection.wrappedValue = .file(url.path)
        }
    }
    #endif

    private var sshPortNumber: Int? { Int(sshPort) }

    private var sshValidationError: String? {
        if sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(localized: "Enter the SSH host for this tunnel.")
        }
        if sshUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return NSLocalizedString("SSH user name is required.", comment: "SSH validation")
        }
        guard let port = sshPortNumber, (1...65535).contains(port) else {
            return NSLocalizedString("SSH port must be between 1 and 65535.", comment: "SSH validation")
        }
        if sshAuthMethod == .privateKey {
            if let id = sshImportedKeyID {
                if !keyVault.keys.contains(where: { $0.id == id }) { return String(localized: "Unavailable Key") }
            } else {
                #if os(macOS)
                if !sshKeyPath.isEmpty { return nil }
                #endif
                return String(localized: "Choose an SSH private key for this connection.")
            }
        }
        return nil
    }
}

private struct OpenVpnImportError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

private struct WireGuardImportError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

/// Quick Connect uses the same named routes and capability checks as the editor.
public struct HPQuickTunnelPicker: View {
    @Environment(ConnectionStore.self) private var store
    @Binding private var id: UUID?
    @State private var newTunnel: NamedTunnel?
    private let kinds = DesktopProtocol.macHighPerformance.availableTunnelKinds

    public init(id: Binding<UUID?>) { _id = id }

    public var body: some View {
        HStack {
            Picker("Tunnel", selection: $id) {
                Text("Direct connection").tag(UUID?.none)
                ForEach(store.tunnels) { tunnel in
                    Text(verbatim: "\(tunnel.name) · \(tunnel.kind.rawValue)")
                        .tag(Optional(tunnel.id)).disabled(!kinds.contains(tunnel.kind))
                }
                if let id, !store.tunnels.contains(where: { $0.id == id }) {
                    Text("Unavailable Tunnel").tag(Optional(id)).disabled(true)
                }
            }
            Button {
                if let kind = kinds.first { newTunnel = NamedTunnel(name: "", kind: kind) }
            } label: { Label("New Tunnel…", systemImage: "plus").labelStyle(.iconOnly) }
                .disabled(kinds.isEmpty)
        }
        .sheet(item: $newTunnel) { tunnel in
            TunnelEditor(tunnel: tunnel, allowedKinds: kinds) { saved in id = saved.id }
        }
    }
}
