import Foundation

// All native lifetime changes happen under lock, off the main thread. A discovery
// request may overlap a session, so neither may stop the other's loopback server.
final class XdbRuntime: @unchecked Sendable {
    static let shared = XdbRuntime()
    private let lock = NSLock()
    private var server: OpaquePointer?
    private var users = 0
    private let directory: URL

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "org.scrctl.macos/XDB")) {
        self.directory = directory
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    func acquire() throws -> UInt16 {
        try lock.withLock {
            if server == nil {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                server = xdb_server_start(0, directory.path)
            }
            guard let server, xdb_server_is_running(server) != 0, xdb_server_port(server) != 0 else {
                if users == 0, let server { xdb_server_stop(server); self.server = nil }
                throw Failure(String(localized: "Could not start the local XDB service."))
            }
            users += 1
            return xdb_server_port(server)
        }
    }

    func release() {
        lock.withLock {
            precondition(users > 0)
            users -= 1
            if users == 0, let server {
                xdb_server_stop(server)
                self.server = nil
            }
        }
    }
}

// Only interrupt is allowed concurrently with request. Clear the handle under
// the same lock before destroying it. The callback is synchronous with request.
final class XdbSetupRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var client: OpaquePointer?
    private let onPin: @Sendable (String) -> Void

    init(onPin: @escaping @Sendable (String) -> Void) { self.onPin = onPin }

    func cancel() {
        lock.withLock {
            cancelled = true
            if let client { xdb_client_interrupt(client) }
        }
    }

    func run(method: String, parameters: String) throws {
        let port = try XdbRuntime.shared.acquire()
        defer { XdbRuntime.shared.release() }
        let failed = XdbRuntime.Failure(String(localized: "XDB request failed. Check device trust and Developer Mode."))
        guard let handle = xdb_client_connect(port, { raw, context in
            guard let raw, let context,
                  let event = try? JSONSerialization.jsonObject(with: Data(String(cString: raw).utf8)) as? [String: Any],
                  event["event"] as? String == "pin",
                  let pin = (event["data"] as? [String: Any])?["pin"] as? String else { return }
            Unmanaged<XdbSetupRequest>.fromOpaque(context).takeUnretainedValue().onPin(pin)
        }, Unmanaged.passUnretained(self).toOpaque()) else { throw failed }
        defer {
            lock.withLock { client = nil }
            xdb_client_destroy(handle)
        }
        try lock.withLock {
            if cancelled { throw CancellationError() }
            client = handle
        }
        var response: OpaquePointer?
        defer { if let response { xdb_response_destroy(response) } }
        guard xdb_client_request(handle, method, parameters, &response) == 1,
              let response, let raw = xdb_response_json(response),
              let result = try JSONSerialization.jsonObject(with: Data(String(cString: raw).utf8)) as? [String: Any]
        else { throw failed }
        guard result["ok"] as? Bool == true else {
            if let message = (result["error"] as? [String: Any])?["message"] as? String {
                throw XdbRuntime.Failure(message)
            }
            throw failed
        }
    }
}
