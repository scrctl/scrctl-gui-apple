import Foundation

/// Only routing information can be serialized by SwiftUI's WindowGroup.
struct HighPerformanceTarget: Codable, Hashable {
    let user: String
    let host: String
    let size: String
    let alias: String
    let id: UUID
    var direct: Bool? = nil

    var destination: String { "\(user)@\(host)" }
}

/// Quick Connect and the viewer are separate scenes. A new window can
/// consume only its own launch, once. Restored routes have no request.
@MainActor
final class HPLaunchRequests {
    private struct Request {
        let password: String
        let deadline: ContinuousClock.Instant
    }

    private var pending: [HighPerformanceTarget: Request] = [:]

    static func validPassword(_ password: String) -> Bool {
        (1...63).contains(password.utf8.count) && !password.utf8.contains(0)
    }

    func prepare(_ target: HighPerformanceTarget, password: String,
                 now: ContinuousClock.Instant = .now) -> Bool {
        // Empty is the explicit SSH guest request, never a LAN fallback.
        guard pending[target] == nil,
              Self.validPassword(password) || (password.isEmpty && target.direct != true)
        else { return false }
        let deadline = now.advanced(by: .seconds(15))
        pending[target] = Request(password: password, deadline: deadline)
        Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            if self?.pending[target]?.deadline == deadline {
                self?.pending[target] = nil
            }
        }
        return true
    }

    func take(_ target: HighPerformanceTarget,
              now: ContinuousClock.Instant = .now) -> String? {
        guard let request = pending.removeValue(forKey: target), now < request.deadline else {
            return nil
        }
        return request.password
    }
}
