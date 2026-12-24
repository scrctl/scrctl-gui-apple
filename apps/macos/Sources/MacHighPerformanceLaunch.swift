import Foundation

/// Only routing information can be serialized by SwiftUI's WindowGroup.
struct HighPerformanceTarget: Codable, Hashable, Identifiable {
    let user: String
    let host: String
    let size: String
    let id: UUID
    var profileID: UUID? = nil
    var tunnelID: UUID?
    var tunnelRevision: UUID?
    var controlOnConnect = false
    var shareClipboard = false
    var keepAwake = true
    var fitWindow: Bool?
    var bandwidth: UInt16?

    // WindowGroup uses the whole value to find an existing scene. Repeated
    // activation of one saved tile must bring its window forward. Quick
    // Connect keeps a fresh UUID for each one-shot password instead.
    static func saved(profileID: UUID, user: String, host: String, size: String) -> Self {
        Self(user: user, host: host, size: size, id: profileID, profileID: profileID)
    }

    var destination: String { "\(user)@\(host)" }
}

/// Quick Connect and the viewer are separate scenes. A new window can
/// consume only its own launch, once. Restored routes have no request.
@MainActor
final class HPLaunchRequests {
    private struct Request {
        let password: String
        let remember: Bool
        let deadline: ContinuousClock.Instant
    }

    private var pending: [HighPerformanceTarget: Request] = [:]

    private var windows = Set<HighPerformanceTarget>()
    private var destinations: [UUID: HighPerformanceTarget] = [:]

    // Only opaque IDs enter the shared session scene. A restored ID without
    // its in-memory destination can never open a different transport.
    func routeID(for target: HighPerformanceTarget) -> UUID {
        if let existing = destinations.first(where: { $0.value == target }) { return existing.key }
        let id = UUID()
        destinations[id] = target
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            if self?.windows.contains(target) == false { self?.destinations[id] = nil }
        }
        return id
    }

    func destination(for id: UUID) -> HighPerformanceTarget? { destinations[id] }

    func hasWindow(_ target: HighPerformanceTarget) -> Bool {
        windows.contains(target) || pending[target] != nil
    }

    func didOpen(_ target: HighPerformanceTarget) {
        windows.insert(target)
    }

    func didClose(_ target: HighPerformanceTarget) {
        windows.remove(target)
        destinations = destinations.filter { $0.value != target }
        pending[target] = nil
    }

    nonisolated static func validPassword(_ password: String) -> Bool {
        (1...63).contains(password.utf8.count) && !password.utf8.contains(0)
    }

    func prepare(_ target: HighPerformanceTarget, password: String, remember: Bool = false,
                 now: ContinuousClock.Instant = .now) -> Bool {
        guard !hasWindow(target),
              Self.validPassword(password)
        else { return false }
        let deadline = now.advanced(by: .seconds(15))
        pending[target] = Request(password: password, remember: remember && target.profileID != nil, deadline: deadline)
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
        takeLogin(target, now: now)?.password
    }

    func takeLogin(_ target: HighPerformanceTarget,
                   now: ContinuousClock.Instant = .now) -> (password: String, remember: Bool)? {
        guard let request = pending.removeValue(forKey: target), now < request.deadline else {
            return nil
        }
        return (request.password, request.remember)
    }
}

/// Access is scoped to a single foreground control interval. Generation zero
/// revokes sharing. A delayed response must never cross an interval boundary.
struct HPClipboard {
    static let limit = 4088
    private var serial: UInt32 = 0
    private(set) var generation: UInt32 = 0
    private(set) var changeCount = 0
    var enabled: Bool { generation != 0 }

    mutating func enable(at count: Int) -> Data {
        serial = serial == .max ? 1 : serial + 1
        generation = serial
        changeCount = count
        return header(length: 0)
    }

    mutating func disable() -> Data {
        generation = 0
        return header(length: 0)
    }

    mutating func changed(to count: Int) -> Bool {
        guard enabled, count != changeCount else { return false }
        changeCount = count
        return true
    }

    func accepts(_ token: UInt32) -> Bool { enabled && generation == token }

    func requestRecord() -> Data? {
        enabled ? header(length: 0, explicit: true) : nil
    }

    private func header(length: Int, explicit: Bool = false) -> Data {
        var id = generation.bigEndian
        var record = Data([5, explicit ? 1 : 0])
        withUnsafeBytes(of: &id) { record.append(contentsOf: $0) }
        record.append(UInt8(length >> 8))
        record.append(UInt8(truncatingIfNeeded: length))
        return record
    }

    func textRecord(_ text: String, explicit: Bool = false) -> Data? {
        guard enabled, (1...Self.limit).contains(text.utf8.count), !text.utf8.contains(0) else { return nil }
        var record = header(length: text.utf8.count, explicit: explicit)
        record.append(contentsOf: text.utf8)
        return record
    }
}
