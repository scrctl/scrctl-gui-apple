import ScrctlGuiCore
import SwiftUI

/// Keep the lookup alive when moving between sections on Mac or iPad.
@MainActor @Observable
final class ProxmoxLookup {
    private(set) var password = ""
    private(set) var edited = false
    private(set) var rememberPassword = false

    func setRememberPassword(_ enabled: Bool) {
        rememberPassword = enabled
        if !enabled { editPassword("") }
    }

    func editPassword(_ value: String) {
        password = value
        edited = true
    }

    private var restored = false
    private(set) var restoredAccount: ProxmoxAccount?

    func restore(_ profile: ConnectionProfile,
                 read: (String, UUID) -> String? = { OpenScreensCredentials.secret(kind: $0, for: $1) }) {
        guard !restored, !edited, let account = ProxmoxAccount(profile) else { return }
        restored = true
        if let saved = read(account.passwordKind, profile.id) {
            rememberPassword = true
            password = saved
            restoredAccount = account
        }
    }

    // A failed read or cancelled certificate check is not a request to remove a password.
    enum PasswordChange: Equatable {
        case unchanged, save, remove
    }

    func passwordChange(for account: ProxmoxAccount) -> PasswordChange {
        guard edited else { return .unchanged }
        if rememberPassword && !password.isEmpty { return .save }
        return restoredAccount == account ? .remove : .unchanged
    }

    var machines: [ProxmoxMachine]?
    var pendingFingerprint: String?
    var message: String?
    var loading = false
    @ObservationIgnored private var task: Task<Void, Never>?

    func clear(keepingPassword: Bool = false) {
        task?.cancel()
        task = nil
        loading = false
        if !keepingPassword {
            password = ""
            edited = false
            rememberPassword = false
            restoredAccount = nil
        }
        machines = nil
        pendingFingerprint = nil
        message = nil
    }

    func fetch(_ account: ProxmoxAccount, tunnel: TunnelConfiguration?) {
        guard !loading else { return }
        loading = true
        pendingFingerprint = nil
        message = nil
        machines = nil
        task = Task { [weak self, password] in
            do {
                let list = try await ProxmoxSessions.shared.machines(account, password: password, tunnel: tunnel)
                guard !Task.isCancelled else { return }
                self?.machines = list
            } catch ProxmoxError.verify(let fingerprint) {
                guard !Task.isCancelled else { return }
                if self?.restoredAccount == account {
                    // Never carry an existing credential over a new trust decision.
                    self?.password = ""
                    self?.edited = false
                }
                self?.pendingFingerprint = fingerprint
            } catch {
                guard !Task.isCancelled else { return }
                self?.message = error is RemoteSessionFailure ? ProxmoxError.login.localizedDescription : error.localizedDescription
            }
            self?.loading = false
            self?.task = nil
        }
    }
}

struct ProxmoxCredentialFields: View {
    @Environment(ConnectionStore.self) private var store
    @Binding var draft: ConnectionProfile
    @Bindable var lookup: ProxmoxLookup

    private var user: Binding<String> {
        Binding(
            get: { draft.username },
            set: { value in
                if value != draft.username {
                    lookup.clear()
                    draft.proxmoxVMID = nil
                    draft.username = value
                }
            }
        )
    }

    var body: some View {
        TextField("User Name", text: user, prompt: Text(verbatim: "root@pam"))
        .usernameMenu(.proxmox, query: draft.username, saved: store.connections) { user.wrappedValue = $0 }
        .textContentType(.username)
        .autocorrectionDisabled()
        #if os(iOS)
        .textInputAutocapitalization(.never)
        #endif
        if !draft.username.isEmpty && !draft.username.contains("@") {
            LabeledContent("Login Account") {
                Text(verbatim: ProxmoxAccount.qualifiedUser(draft.username))
                    .foregroundStyle(.secondary)
            }
        }
        Toggle("Remember password for this connection", isOn: Binding(
            get: { lookup.rememberPassword }, set: { lookup.setRememberPassword($0) }
        ))
        .disabled(lookup.loading)
        SecureField(lookup.rememberPassword ? "Password" : "Password for this login only", text: Binding(
            get: { lookup.password }, set: { lookup.editPassword($0) }
        ), prompt: Text("Connection password"))
            .textContentType(.password)
            .disabled(lookup.loading)
    }
}

struct ProxmoxChooser: View {
    @Environment(ConnectionStore.self) private var store
    let showCredentials: Bool
    @Binding var draft: ConnectionProfile
    @Bindable var lookup: ProxmoxLookup

    private var account: ProxmoxAccount? { ProxmoxAccount(draft) }
    private var signedIn: Bool { account.map { ProxmoxSessions.shared.signedIn($0) } ?? false }

    var body: some View {
        Section {
            if showCredentials || !signedIn {
                ProxmoxCredentialFields(draft: $draft, lookup: lookup)
                    .onSubmit { if lookup.pendingFingerprint == nil { fetch() } }
            }
            if let pin = lookup.pendingFingerprint {
                Label(LocalizedStringKey(draft.proxmoxFingerprint == nil ? "Verify Server Certificate" : "Server Certificate Changed"),
                      systemImage: "exclamationmark.shield")
                    .foregroundStyle(.orange)
                Text("Compare this SHA-256 fingerprint with the server certificate before signing in.")
                    .font(.callout)
                Text(verbatim: pin)
                    .font(.caption.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                HStack {
                    Button("Cancel") { lookup.clear(keepingPassword: true) }
                    Spacer()
                    Button("Trust and Sign In") {
                        draft.proxmoxFingerprint = pin
                        draft.proxmoxVMID = nil
                        fetch()
                    }
                    .disabled(lookup.password.isEmpty)
                }
                .buttonStyle(.bordered)
            } else if lookup.loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading virtual machines…")
                }
            } else {
                Button(action: fetch) {
                    if signedIn {
                        Label("Refresh Virtual Machines", systemImage: "arrow.clockwise")
                    } else {
                        Label("Sign In and Choose a VM", systemImage: "server.rack")
                    }
                }
                .disabled(account == nil || (!signedIn && lookup.password.isEmpty))
            }

            if let message = lookup.message {
                Text(message).foregroundStyle(.red)
            }
        } header: {
            Text("Proxmox VE")
        } footer: {
            if lookup.rememberPassword && (showCredentials || !signedIn) {
                Text("Passwords are stored in the system Keychain for this connection.")
            }
            if !signedIn {
                Text("Linux PAM is the default. For other realms, enter the full account, such as user@pve.")
                Text("Two-factor authentication is not supported yet.")
            }
        }

        if let machines = lookup.machines {
            Section {
                if machines.isEmpty {
                    Text("No QEMU virtual machines are visible to this account.").foregroundStyle(.secondary)
                } else {
                    Picker("Virtual Machine", selection: Binding(
                        get: { draft.proxmoxVMID },
                        set: { id in
                            guard let vm = machines.first(where: { $0.vmId == id }) else { return }
                            draft.proxmoxVMID = vm.vmId
                            draft.name = vm.name.isEmpty ? "VM \(vm.vmId)" : vm.name
                        }
                    )) {
                        if let id = draft.proxmoxVMID, !machines.contains(where: { $0.vmId == id }) {
                            Text(verbatim: "VM \(id)").tag(Optional(id))
                        } else if draft.proxmoxVMID == nil {
                            Text("Choose a VM").tag(UInt32?.none)
                        }
                        ForEach(machines, id: \.vmId) { vm in
                            let status = vm.running ? String(localized: "Running") : String(localized: "Stopped")
                            Text(verbatim: "\(vm.vmId) · \(vm.name) · \(status)").tag(Optional(vm.vmId))
                        }
                    }
                }
            }
        } else if let vmID = draft.proxmoxVMID {
            LabeledContent("Virtual Machine") { Text(verbatim: "VM \(vmID)") }
        }
    }

    private func fetch() {
        guard let account, signedIn || !lookup.password.isEmpty else { return }
        do {
            lookup.fetch(account, tunnel: try store.resolveTunnel(for: draft))
        } catch { lookup.message = error.localizedDescription }
    }
}
