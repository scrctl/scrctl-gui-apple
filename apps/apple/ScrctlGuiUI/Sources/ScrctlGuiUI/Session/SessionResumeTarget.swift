extension ConnectionProfile {
    /// A session may outlive edits in another iPad window. Do not resolve a
    /// replacement host's secrets against the suspended session's old route.
    func sameSessionTarget(as other: Self) -> Bool {
        id == other.id && engine == other.engine && usesProxmox == other.usesProxmox &&
            trimmedHost == other.trimmedHost && connectionPort == other.connectionPort &&
            username == other.username && authentication == other.authentication &&
            tunnelID == other.tunnelID && ssh == other.ssh && wireGuardConfig == other.wireGuardConfig &&
            openVpnConfig == other.openVpnConfig && normalizedSpiceCA == other.normalizedSpiceCA &&
            proxmoxVMID == other.proxmoxVMID && proxmoxFingerprint == other.proxmoxFingerprint &&
            sunshineSettings == other.sunshineSettings && macDisplaySize == other.macDisplaySize
    }
}
