import Foundation
import CoreGraphics
import Darwin

@main
struct XdbRuntimeCheck {
    static func main() throws {
        let size = CGSize(width: 400, height: 200)
        for (angle, expected) in [("rot0", CGPoint(x: 0.25, y: 0.5)), ("rot90", CGPoint(x: 0.5, y: 0.75)),
                                  ("rot180", CGPoint(x: 0.75, y: 0.5)), ("rot270", CGPoint(x: 0.5, y: 0.25))] {
            let layout = XdbGeometry(width: 832, height: 1600, panelWidth: 800, panelHeight: 1600, orientation: angle)
            precondition(layout.width == 800 && layout.panel(CGPoint(x: 100, y: 100), in: size) == expected)
        }
        let unknown = XdbGeometry(width: 100, height: 100, panelWidth: nil, panelHeight: nil, orientation: nil)
        precondition(unknown.panel(.zero, in: size) == nil)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = XdbRuntime(directory: directory)
        for _ in 0..<2 {
            let first = try runtime.acquire()
            let second = try runtime.acquire()
            precondition(first == second && first != 0)
            runtime.release()
            guard let client = xdb_client_connect(second, nil, nil) else { fatalError("XDB hello") }
            var response: OpaquePointer?
            precondition(xdb_client_request(client, "server.info", "{}", &response) == 1)
            let json = try JSONSerialization.jsonObject(with: Data(String(cString: xdb_response_json(response)).utf8))
            precondition((json as? [String: Any])?["ok"] as? Bool == true)
            xdb_response_destroy(response)
            xdb_client_destroy(client)
            runtime.release()
            // Probe the socket directly: using the desktop client could auto-start a daemon.
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            precondition(fd >= 0)
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = first.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let result = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            precondition(result < 0 && errno == ECONNREFUSED)
        }
        print("XDB shared server, RPC and final shutdown OK")
    }
}
