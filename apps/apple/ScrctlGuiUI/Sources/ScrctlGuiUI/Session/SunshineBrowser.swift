import CryptoKit
import Foundation
import Observation
import struct ScrctlGuiCore.GsGamepad

/// Metadata safe to show in the session window. Neither a client identity
/// nor a Core handle is passed to SwiftUI's navigation or restoration state.
public struct SunshineCatalog: Sendable {
    public struct App: Identifiable, Sendable {
        public let id: UInt32
        public let title: String

        public init(id: UInt32, title: String) {
            self.id = id
            self.title = title
        }
    }

    public let name: String
    public let fingerprint: String
    public let currentGame: UInt32
    public let hevc: Bool
    public let apps: [App]

    public init(name: String, fingerprint: String, currentGame: UInt32, hevc: Bool, apps: [App]) {
        self.name = name
        self.fingerprint = fingerprint
        self.currentGame = currentGame
        self.hevc = hevc
        var seen = Set<UInt32>()
        self.apps = apps.filter { $0.id != 0 && seen.insert($0.id).inserted }
    }

    public var currentApp: App? {
        guard currentGame != 0 else { return nil }
        return apps.first { $0.id == currentGame } ?? App(id: currentGame, title: String(localized: "Current app"))
    }

    /// Validate again at launch. A running app can be resumed explicitly,
    /// including a host that no longer lists it, but can never be replaced.
    public func allows(id: UInt32, resume: Bool) -> Bool {
        if currentGame != 0 { return resume && id == currentGame }
        return !resume && apps.contains { $0.id == id }
    }
}

public enum SunshineAction: Sendable {
    case pair, refresh
    case open(id: UInt32, resume: Bool)
}

@MainActor
@Observable
public final class SunshineBrowser {
    public enum Phase {
        case loading
        case unpaired
        case pairing(pin: String)
        case choose(SunshineCatalog)
        case opening
        case failed(message: String, paired: Bool)
    }

    public var phase: Phase = .loading
    public init() {}
}

/// A transient bookmark for a running application. No client credential or PIN
/// is copied into view state. A different pairing can never silently resume it.
public struct SunshineResumeTarget: Sendable, Equatable {
    public let appID: UInt32
    private let fingerprint: String
    private let identityDigest: SHA256.Digest

    public init(appID: UInt32, fingerprint: String, identity: Data) {
        self.appID = appID
        self.fingerprint = fingerprint
        identityDigest = SHA256.hash(data: identity)
    }

    public func matches(_ catalog: SunshineCatalog, identity: Data) -> Bool {
        appID != 0 && catalog.currentGame == appID && !fingerprint.isEmpty &&
            catalog.fingerprint == fingerprint && identityDigest == SHA256.hash(data: identity)
    }
}

@MainActor
public protocol SunshineSession: NativeCanvasSession {
    var resumeTarget: SunshineResumeTarget? { get set }
    var browser: SunshineBrowser { get }
    func perform(_ action: SunshineAction)
    func cancelSetup()
    func sendGamepad(_ state: GsGamepad)
}

public extension SunshineSession {
    var resumeTarget: SunshineResumeTarget? {
        get { nil }
        set {}
    }
    func cancelSetup() {}
}
