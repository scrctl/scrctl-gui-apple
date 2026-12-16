import SwiftUI

/// A system sheet keeps credential input separate from the remote keyboard.
public struct CredentialPrompt: View {
    let endpoint: String
    let challenge: RemoteFailureKind
    let isSpice: Bool
    let isProxmox: Bool
    let isConnecting: Bool
    let isAwaitingMacPermission: Bool
    @State var username: String
    @State var remember: Bool
    let onConnect: (String, String, Bool) -> Void
    let onRequestPermission: () -> Void
    let onCancel: () -> Void

    // A saved Mac High Performance account is fixed for this connection.
    // Keep the protocol's byte limit in the caller, shared with Quick Connect.
    var highPerformanceValidator: ((String) -> Bool)? = nil

    var hpCanRemember = false

    public static func highPerformance(
        endpoint: String, username: String, validate: @escaping (String) -> Bool,
        canRemember: Bool, onConnect: @escaping (String, Bool) -> Void, onCancel: @escaping () -> Void
    ) -> Self {
        Self(endpoint: endpoint, challenge: .missingPassword, isSpice: false, isProxmox: false,
             isConnecting: false, isAwaitingMacPermission: false, username: username, remember: false,
             onConnect: { _, password, remember in onConnect(password, remember && canRemember) }, onRequestPermission: {},
             onCancel: onCancel, highPerformanceValidator: validate, hpCanRemember: canRemember)
    }

    @State private var password = ""
    @State private var showUsername = false
    @FocusState private var focused: Field?
    private enum Field { case username, password }

    private var requiresUsername: Bool { challenge.requiresMacAccount }
    private var canConnect: Bool {
        !isConnecting && !password.isEmpty
            && (highPerformanceValidator?(password) ?? true)
            && (!requiresUsername || !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    public var body: some View {
        NavigationStack {
            Form {
                if isAwaitingMacPermission {
                    Section {
                        VStack(spacing: 10) {
                            ProgressView()
                            Text("Requesting Permission…")
                                .font(.headline)
                            Text("Approve the screen sharing request on the Mac.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    } header: {
                        Text(verbatim: endpoint)
                    }
                } else {
                    credentialFields
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isAwaitingMacPermission ? "Ask for Permission" : "Authentication Required")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                if !isAwaitingMacPermission && !(isProxmox && isConnecting) {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Connect", action: submit)
                            .disabled(!canConnect)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: isProxmox ? 220 : 270)
        #endif
        .onAppear {
            showUsername = requiresUsername || !username.isEmpty
            if !isConnecting { focusInput() }
        }
        .onChange(of: isConnecting) { _, connecting in
            if connecting { focused = nil } else { focusInput() }
        }
    }

    @ViewBuilder
    private var credentialFields: some View {
        Section {
            Group {
                if isProxmox || highPerformanceValidator != nil {
                    LabeledContent("User Name") { Text(verbatim: username) }
                } else if !isSpice && (showUsername || requiresUsername) {
                    TextField("User Name", text: $username)
                        .textContentType(.username)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                        .focused($focused, equals: .username)
                        .submitLabel(.next)
                        .onSubmit { focused = .password }
                } else if !isSpice {
                    Button("Use a Mac account") {
                        showUsername = true
                        focused = .username
                    }
                }
                if isProxmox && isConnecting {
                    connectionProgress
                } else {
                    passwordEntry
                }
            }
            .disabled(isConnecting && !isProxmox)
        } header: {
            Text(verbatim: endpoint)
        } footer: {
            if let validate = highPerformanceValidator {
                VStack(alignment: .leading, spacing: 6) {
                    if !password.isEmpty && !validate(password) {
                        Text("Use up to 63 UTF-8 bytes without null characters.")
                            .foregroundStyle(.red)
                    }
                    Text("Scrctl cannot verify this Mac’s identity. Only connect on a trusted network.")
                    Text("The remote display may go dark during the session.")
                }
                .fixedSize(horizontal: false, vertical: true)
            } else if isConnecting {
                if !isProxmox { connectionProgress }
            } else if challenge == .macGuestRequestFailed {
                Text("The Mac did not grant screen sharing permission.")
                    .foregroundStyle(.red)
            } else if isProxmox {
                if challenge == .authenticationFailed {
                    Text("Proxmox VE rejected the login or the session expired. Sign in again.")
                        .foregroundStyle(.red)
                }
            } else if isSpice && challenge == .authenticationFailed {
                Text("The SPICE ticket was rejected or may have expired. Enter a new ticket.")
                    .foregroundStyle(.red)
            } else if challenge == .authenticationFailed {
                Text("Authentication failed. Try again.")
                    .foregroundStyle(.red)
            }
        }
        if !isSpice && challenge.offersMacGuestAccess {
            Section {
                Button(action: onRequestPermission) {
                    Text("Ask for Permission")
                        .frame(maxWidth: .infinity)
                }
                .disabled(isConnecting)
            } header: {
                HStack(spacing: 12) {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.25))
                        .frame(height: 1)
                    Text("Or")
                    Rectangle()
                        .fill(Color.secondary.opacity(0.25))
                        .frame(height: 1)
                }
                .frame(maxWidth: .infinity)
                .textCase(nil)
            }
        }
    }

    private var connectionProgress: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Connecting…")
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var passwordEntry: some View {
        SecureField(LocalizedStringKey(isSpice && !isProxmox ? "SPICE Ticket" : "Password"), text: $password)
            .textContentType(.password)
            .focused($focused, equals: .password)
            .submitLabel(.go)
            .onSubmit(submit)
        if highPerformanceValidator == nil || hpCanRemember {
            Toggle("Remember Credentials", isOn: $remember)
        }
    }

    private func focusInput() {
        focused = requiresUsername && username.isEmpty ? .username : .password
    }

    private func submit() {
        guard canConnect else { return }
        let entered = password
        password = ""
        onConnect(isSpice && !isProxmox ? "" : username, entered, remember)
    }
}
