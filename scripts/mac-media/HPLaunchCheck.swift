import Foundation

@main
@MainActor
struct HPLaunchCheck {
    static func main() throws {
        let baseTime = ContinuousClock.Instant.now
        let id = UUID()
        let base = HighPerformanceTarget(user: "alice", host: "example.invalid", size: "1080p", alias: "test", id: id, direct: true)
        let ssh = HighPerformanceTarget(user: "alice", host: "example.invalid", size: "1080p", alias: "ssh", id: UUID(), direct: false)
        let legacySSH = HighPerformanceTarget(user: "alice", host: "example.invalid", size: "1080p", alias: "legacy", id: UUID(), direct: nil)
        let requests = HPLaunchRequests()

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

        // Empty passwords request sharing only for SSH, including legacy targets.
        let sshAccepted = requests.prepare(ssh, password: "", now: baseTime)
        precondition(sshAccepted)
        let sshTaken = requests.take(ssh, now: baseTime)
        precondition(sshTaken == "")
        let legacyAccepted = requests.prepare(legacySSH, password: "", now: baseTime)
        precondition(legacyAccepted)
        let legacyTaken = requests.take(legacySSH, now: baseTime)
        precondition(legacyTaken == "")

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
            HighPerformanceTarget(user: "bob", host: "example.invalid", size: "1080p", alias: "test", id: id, direct: true),
            HighPerformanceTarget(user: "alice", host: "other.invalid", size: "1080p", alias: "test", id: id, direct: true),
            HighPerformanceTarget(user: "alice", host: "example.invalid", size: "720p", alias: "test", id: id, direct: true),
            HighPerformanceTarget(user: "alice", host: "example.invalid", size: "1080p", alias: "other", id: id, direct: true),
            HighPerformanceTarget(user: "alice", host: "example.invalid", size: "1080p", alias: "test", id: id, direct: false),
            HighPerformanceTarget(user: "alice", host: "example.invalid", size: "1080p", alias: "test", id: UUID(), direct: true)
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
        let windowA = HighPerformanceTarget(user: "a", host: "a.invalid", size: "4k", alias: "A", id: UUID(), direct: true)
        let windowB = HighPerformanceTarget(user: "b", host: "b.invalid", size: "4k", alias: "B", id: UUID(), direct: true)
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
