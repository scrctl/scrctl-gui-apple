import Darwin
import Foundation
import ScrctlGuiCore

protocol SpiceUploadSink: Sendable {
    func startSpiceUpload(id: UInt32, name: String, size: UInt64) async throws
    func writeSpiceUpload(id: UInt32, chunk: Data) async throws
    func finishSpiceUpload(id: UInt32) async throws
    func cancelSpiceUpload(id: UInt32) async throws
}

extension ScrctlGuiCore.RemoteSession: SpiceUploadSink {}

enum SpiceUpload {
    static func send(_ url: URL, id: UInt32, to sink: any SpiceUploadSink,
                     progress: @Sendable (Double) -> Void) async throws {
        let name = url.lastPathComponent
        guard id != 0, url.isFileURL, !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"), !name.contains(":"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Check the opened descriptor, not metadata from an earlier path lookup.
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? source.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_size >= 0 else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let size = UInt64(info.st_size)
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await sink.startSpiceUpload(id: id, name: name, size: size)
                var sent: UInt64 = 0
                var lastPercent = 0
                while sent < size {
                    try Task.checkCancellation()
                    let limit = Int(min(65_536, size - sent))
                    guard let chunk = try source.read(upToCount: limit), !chunk.isEmpty else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    try Task.checkCancellation()
                    try await sink.writeSpiceUpload(id: id, chunk: chunk)
                    sent += UInt64(chunk.count)
                    let percent = Int(Double(sent) / Double(size) * 100)
                    if percent > lastPercent && percent < 100 {
                        progress(Double(percent) / 100)
                        lastPercent = percent
                    }
                }
                try Task.checkCancellation()
                progress(1) // All bytes sent. Only finish confirms guest acceptance.
                try await sink.finishSpiceUpload(id: id)
            } catch {
                if !Task.isCancelled { try? await sink.cancelSpiceUpload(id: id) }
                throw error
            }
        } onCancel: {
            // The guest may still be deciding whether to accept the transfer.
            Task { try? await sink.cancelSpiceUpload(id: id) }
        }
    }
}
