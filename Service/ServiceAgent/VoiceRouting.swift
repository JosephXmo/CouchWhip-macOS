import Core
import Foundation

/// Every live source has one player on each HAL feeder. Core Audio mixes the
/// concurrent players on the device clock. Gain on the Selected players is one-hot.
final class VoiceRouting: @unchecked Sendable {
    private let lock = NSLock()
    private let defaults: UserDefaults
    private static let preference = "CW.primaryControlDevice"
    private var primary: String?
    private var active: [RemoteSessionID: MicrophoneOutput] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        primary = defaults.string(forKey: Self.preference)
    }

    var primaryID: String? { lock.withLock { primary } }

    func select(_ deviceID: String?) {
        lock.withLock {
            guard deviceID != primary else { return }
            // Mute first so a switch cannot briefly enable two sources.
            for player in active.values { player.setAudible(false) }
            primary = deviceID
            for (session, player) in active where session.deviceID == deviceID { player.setAudible(true) }
            defaults.set(deviceID, forKey: Self.preference)
        }
    }

    fileprivate func register(_ player: MicrophoneOutput, session: RemoteSessionID) {
        lock.withLock {
            active[session]?.setAudible(false)
            player.setAudible(primary == session.deviceID)
            active[session] = player
        }
    }

    fileprivate func remove(_ player: MicrophoneOutput, session: RemoteSessionID) {
        lock.withLock {
            player.setAudible(false)
            if active[session] === player { active.removeValue(forKey: session) }
        }
    }
}

/// One selected player per active utterance. Gain changes also apply to its queued samples.
final class SelectedVoiceOutput: VoiceAudioOutput {
    private let player = MicrophoneOutput(feed: .selected)
    private let routing: VoiceRouting
    private let session: RemoteSessionID

    init(session: RemoteSessionID, routing: VoiceRouting) {
        self.session = session
        self.routing = routing
    }

    func begin() throws {
        try player.begin()
        routing.register(player, session: session)
    }

    func write(_ samples: [Int16]) throws { try player.write(samples) }

    func finish() async throws {
        defer { routing.remove(player, session: session) }
        try await player.finish()
    }

    func abort() {
        routing.remove(player, session: session)
        player.abort()
    }
}
