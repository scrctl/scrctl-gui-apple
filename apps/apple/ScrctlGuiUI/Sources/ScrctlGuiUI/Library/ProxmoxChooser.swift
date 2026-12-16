import ScrctlGuiCore
import SwiftUI

/// Keep the lookup alive when moving between sections on Mac or iPad.
@MainActor @Observable
final class ProxmoxLookup {
    var password = ""
    var machines: [ProxmoxMachine]?
    var pendingFingerprint: String?
    var message: String?
    var loading = false
    @ObservationIgnored private var task: Task<Void, Never>?

    func clear() {
        task?.cancel()
        task = nil
        loading = false
        password = ""
        machines = nil
        pendingFingerprint = nil
        message = nil
    }

    func fetch(_ account: ProxmoxAccount) {
        guard !loading else { return }
        loading = true
        pendingFingerprint = nil
        message = nil
        machines = nil
        task = Task { [weak self, password] in
            do {
                let list = try await ProxmoxSessions.shared.machines(account, password: password)
                guard !Task.isCancelled else { return }
                self?.machines = list
                self?.password = ""
            } catch ProxmoxError.verify(let fingerprint) {
                guard !Task.isCancelled else { return }
                self?.pendingFingerprint = fingerprint
            } catch {
                guard !Task.isCancelled else { return }
                self?.password = ""
                self?.message = error is RemoteSessionFailure ? ProxmoxError.login.localizedDescription : error.localizedDescription
            }
            self?.loading = false
            self?.task = nil
        }
    }
}

struct ProxmoxChooser: View {
    @Binding var draft: ConnectionProfile
    @Bindable var lookup: ProxmoxLookup

    private var account: ProxmoxAccount? { ProxmoxAccount(draft) }
    private var signedIn: Bool { account.map { ProxmoxSessions.shared.signedIn($0) } ?? false }

    var body: some View {
        Section {
            TextField("User Name", text: Binding(
                get: { draft.username },
                set: { value in
                    if value != draft.username {
                        lookup.clear()
                        draft.proxmoxVMID = nil
                        draft.username = value
                    }
                }
            ), prompt: Text(verbatim: "root@pam"))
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
            if !signedIn {
                SecureField("Password", text: $lookup.password)
                    .textContentType(.password)
                    .disabled(lookup.loading)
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
                    Button("Cancel") { lookup.clear() }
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
                ProgressView("Loading virtual machines…")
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
            if !signedIn {
                Text("Linux PAM is the default. For other realms, enter the full account, such as user@pve. Your password is not saved.")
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
        lookup.fetch(account)
    }
}
