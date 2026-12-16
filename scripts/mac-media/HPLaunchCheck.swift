import Foundation

@main
@MainActor
struct HPLaunchCheck {
    static func main() throws {
        var sharing = HPClipboard()
        precondition(sharing.textRecord("off") == nil && !sharing.accepts(0))
        precondition(sharing.enable(at: 5) == Data([5, 0, 0, 0, 0, 1, 0, 0]))
        precondition(sharing.requestRecord() == Data([5, 1, 0, 0, 0, 1, 0, 0]))
        precondition(sharing.textRecord("x", explicit: true) == Data([5, 1, 0, 0, 0, 1, 0, 1, 120]))
        precondition(!sharing.changed(to: 5))
        precondition(sharing.changed(to: 6))
        precondition(!sharing.changed(to: 6))
        precondition(sharing.textRecord("中") == Data([5, 0, 0, 0, 0, 1, 0, 3]) + Data("中".utf8))
        precondition(sharing.textRecord("") == nil && sharing.textRecord("a\0b") == nil)
        precondition(sharing.textRecord(String(repeating: "é", count: 2044))?.count == 4096)
        precondition(sharing.textRecord(String(repeating: "é", count: 2045)) == nil)
        precondition(sharing.disable() == Data([5, 0, 0, 0, 0, 0, 0, 0]))
        precondition(!sharing.accepts(1))
        precondition(sharing.requestRecord() == nil && sharing.textRecord("x", explicit: true) == nil)
        _ = sharing.enable(at: 7)
        precondition(!sharing.accepts(1) && sharing.accepts(2))

        let baseTime = ContinuousClock.Instant.now
        let id = UUID()
        let base = HighPerformanceTarget(user: "alice", host: "example.invalid", size: "1080p", id: id)
        let saved = HighPerformanceTarget.saved(profileID: id, user: base.user, host: base.host, size: base.size)
        let repeated = HighPerformanceTarget.saved(profileID: id, user: base.user, host: base.host, size: base.size)
        let other = HighPerformanceTarget.saved(profileID: UUID(), user: base.user, host: base.host, size: base.size)
        precondition(Set([saved, repeated, other, base]).count == 3)
        precondition(saved == repeated && saved != base && saved != other)
        let requests = HPLaunchRequests()

        var routed = saved
        routed.tunnelID = UUID()
        routed.tunnelRevision = UUID()
        precondition(routed != saved)
        precondition(requests.prepare(routed, password: "private-fixture", remember: true, now: baseTime))
        let routedJSON = try JSONEncoder().encode(routed)
        precondition(!String(decoding: routedJSON, as: UTF8.self).contains("private-fixture"))
        precondition(requests.takeLogin(routed, now: baseTime)?.remember == true)
        precondition(requests.takeLogin(routed, now: baseTime) == nil)
        precondition(requests.prepare(base, password: "temporary", remember: true, now: baseTime))
        precondition(requests.takeLogin(base, now: baseTime)?.remember == false)

        // A duplicate activation cannot attach another password while opening or active.
        let route = requests.routeID(for: saved)
        precondition(requests.routeID(for: repeated) == route)
        precondition(requests.destination(for: route) == saved)
        precondition(requests.routeID(for: other) != route)
        precondition(!requests.hasWindow(saved))
        precondition(requests.prepare(saved, password: "once", now: baseTime))
        precondition(requests.hasWindow(repeated) && !requests.hasWindow(other))
        requests.didOpen(saved)
        precondition(requests.take(saved, now: baseTime) == "once")
        precondition(requests.hasWindow(repeated))
        precondition(!requests.prepare(repeated, password: "duplicate", now: baseTime))
        requests.didClose(saved)
        precondition(requests.destination(for: route) == nil)
        precondition(requests.routeID(for: repeated) != route)
        precondition(!requests.hasWindow(repeated))
        precondition(requests.prepare(repeated, password: "reopened", now: baseTime))
        requests.didClose(repeated)
        precondition(requests.take(saved, now: baseTime) == nil)

        // Direct connections accept 1...63 UTF-8 bytes, with no NUL.
        let emptyDirect = requests.prepare(base, password: "", now: baseTime)
        precondition(!emptyDirect)
        let oneByte = requests.prepare(base, password: "a", now: baseTime)
        precondition(oneByte)
        let oneByteTaken = requests.take(base, now: baseTime)
        precondition(oneByteTaken == "a")
        let maxBytes = String(repeating: "x", count: 63)
        let maxAccepted = requests.prepare(base, password: maxBytes, now: baseTime)
        precondition(maxAccepted)
        let maxTaken = requests.take(base, now: baseTime)
        precondition(maxTaken == maxBytes)
        let overMax = requests.prepare(base, password: String(repeating: "x", count: 64), now: baseTime)
        precondition(!overMax)
        let multibyteMax = String(repeating: "é", count: 31) + "x"
        precondition(multibyteMax.utf8.count == 63)
        let multibyteAccepted = requests.prepare(base, password: multibyteMax, now: baseTime)
        precondition(multibyteAccepted)
        let multibyteTaken = requests.take(base, now: baseTime)
        precondition(multibyteTaken == multibyteMax)
        let multibyteTooLong = requests.prepare(base, password: String(repeating: "é", count: 32), now: baseTime)
        precondition(!multibyteTooLong)
        let nulRejected = requests.prepare(base, password: "ab\0cd", now: baseTime)
        precondition(!nulRejected)
        let spacesAccepted = requests.prepare(base, password: "  ", now: baseTime)
        precondition(spacesAccepted)
        let spacesTaken = requests.take(base, now: baseTime)
        precondition(spacesTaken == "  ")

        // Consumption is one-shot; expiry includes the exact 15-second boundary.
        let oneShotPrepared = requests.prepare(base, password: "once", now: baseTime)
        precondition(oneShotPrepared)
        let firstTake = requests.take(base, now: baseTime)
        precondition(firstTake == "once")
        let secondTake = requests.take(base, now: baseTime)
        precondition(secondTake == nil)
        let beforeExpiryPrepared = requests.prepare(base, password: "before", now: baseTime)
        precondition(beforeExpiryPrepared)
        let beforeExpiry = requests.take(base, now: baseTime.advanced(by: .seconds(15) - .nanoseconds(1)))
        precondition(beforeExpiry == "before")
        let atExpiryPrepared = requests.prepare(base, password: "expired", now: baseTime)
        precondition(atExpiryPrepared)
        let atExpiry = requests.take(base, now: baseTime.advanced(by: .seconds(15)))
        precondition(atExpiry == nil)
        let afterExpiryPrepared = requests.prepare(base, password: "expired-later", now: baseTime)
        precondition(afterExpiryPrepared)
        let afterExpiry = requests.take(base, now: baseTime.advanced(by: .seconds(16)))
        precondition(afterExpiry == nil)

        // Every target property participates in isolation, even when IDs match.
        let mismatches = [
            HighPerformanceTarget(user: "bob", host: "example.invalid", size: "1080p", id: id),
            HighPerformanceTarget(user: "alice", host: "other.invalid", size: "1080p", id: id),
            HighPerformanceTarget(user: "alice", host: "example.invalid", size: "720p", id: id),
            HighPerformanceTarget(user: "alice", host: "example.invalid", size: "1080p", id: id, profileID: UUID()),
            HighPerformanceTarget(user: "alice", host: "example.invalid", size: "1080p", id: UUID())
        ]
        for mismatch in mismatches {
            let prepared = requests.prepare(base, password: "private", now: baseTime)
            precondition(prepared)
            let duplicate = requests.prepare(base, password: "replacement", now: baseTime)
            precondition(!duplicate)
            let wrongTarget = requests.take(mismatch, now: baseTime)
            let correctTarget = requests.take(base, now: baseTime)
            precondition(wrongTarget == nil && correctTarget == "private")
        }

        // Interleaved windows must retain their own requests and consume separately.
        let windowA = HighPerformanceTarget(user: "a", host: "a.invalid", size: "4k", id: UUID())
        let windowB = HighPerformanceTarget(user: "b", host: "b.invalid", size: "4k", id: UUID())
        let preparedA = requests.prepare(windowA, password: "first", now: baseTime)
        let preparedB = requests.prepare(windowB, password: "second", now: baseTime)
        precondition(preparedA && preparedB)
        let takenB = requests.take(windowB, now: baseTime)
        let takenA = requests.take(windowA, now: baseTime)
        precondition(takenB == "second" && takenA == "first")
        let consumedA = requests.take(windowA, now: baseTime)
        let consumedB = requests.take(windowB, now: baseTime)
        precondition(consumedA == nil && consumedB == nil)

        let secret = "unique-test-password-never-encoded"
        let preparedForEncoding = requests.prepare(base, password: secret, now: baseTime)
        precondition(preparedForEncoding)
        let encoded = try JSONEncoder().encode(base)
        let json = String(decoding: encoded, as: UTF8.self)
        precondition(!json.contains(secret))
        let decoded = try JSONDecoder().decode(HighPerformanceTarget.self, from: encoded)
        precondition(decoded == base)
        let restored = HPLaunchRequests().take(decoded, now: baseTime)
        precondition(restored == nil)
        print("HP launch checks passed")
    }
}
