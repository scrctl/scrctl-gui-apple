import Foundation
import ScrctlGuiCore
import ScrctlGuiUI
import SwiftUI
import UniformTypeIdentifiers

/// The opaque file object belongs to one session, never to the library or a window restoration value.
public struct SpiceFileRequest: Identifiable, Sendable {
    let file: SpiceViewerFile
    public let profile: ConnectionProfile
    public var id: UUID { profile.id }

    public init(contents: Data) throws {
        let parsed = try SpiceViewerFile.parse(contents: contents)
        file = parsed
        profile = ConnectionProfile(
            name: parsed.proxied() ? "Proxmox SPICE" : "SPICE",
            host: parsed.address(), protocolKind: .spice,
            spiceTLSPort: Int(parsed.port()), platform: .generic,
            controls: ControlPreferences(sharedClipboard: false, autoReconnect: false)
        )
    }

    // Other viewers may register the same extension under a different UTI.
    static var documentTypes: [UTType] {
        let declared = UTType(importedAs: "org.virt-viewer.vv")
        guard let resolved = UTType(filenameExtension: "vv"), resolved != declared, !resolved.isDynamic else {
            return [declared]
        }
        return [declared, resolved]
    }

    static func read(_ url: URL) throws -> Self {
        guard url.isFileURL, url.pathExtension.lowercased() == "vv" else { throw CocoaError(.fileReadUnsupportedScheme) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 256 * 1024
        var data = Data()
        while data.count <= limit, let chunk = try handle.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
        }
        return try Self(contents: data)
    }
}

public struct SpiceFileImport: ViewModifier {
    @Binding var selecting: Bool
    let open: (SpiceFileRequest) -> Void
    let openLink: (URL) -> Void
    @State private var request: SpiceFileRequest?
    @State private var failed = false
    @State private var reading: Task<Void, Never>?

    public init(selecting: Binding<Bool> = .constant(false), open: @escaping (SpiceFileRequest) -> Void,
                openLink: @escaping (URL) -> Void) {
        _selecting = selecting
        self.open = open
        self.openLink = openLink
    }

    public func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                if url.isFileURL { load(url) } else { openLink(url) }
            }
            .fileImporter(isPresented: $selecting, allowedContentTypes: SpiceFileRequest.documentTypes) { result in
                if case .success(let url) = result { load(url) }
            }
            .alert("Open SPICE connection?", isPresented: Binding(
                get: { request != nil }, set: { if !$0 { request = nil } }
            ), presenting: request) { item in
                Button("Cancel", role: .cancel) {}
                Button("Connect") { open(item) }
            } message: { item in
                Text(verbatim: item.profile.name + " · " + item.profile.endpoint + "\n" +
                    NSLocalizedString("Only open trusted files. This connection will not be saved.", comment: "SPICE file"))
            }
            .alert("Cannot open SPICE file", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Choose a valid TLS SPICE .vv file up to 256 KB.")
            }
    }

    private func load(_ url: URL) {
        reading?.cancel()
        request = nil
        failed = false
        reading = Task {
            let result = await Task.detached { try? SpiceFileRequest.read(url) }.value
            guard !Task.isCancelled else { return }
            request = result
            failed = result == nil
            reading = nil
        }
    }
}
