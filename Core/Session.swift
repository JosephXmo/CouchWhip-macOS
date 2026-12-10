import Foundation

public struct RemoteSessionID: Codable, Hashable, Sendable {
    public let deviceID: String
    public let generation: UUID

    public init(deviceID: String, generation: UUID = UUID()) {
        self.deviceID = deviceID
        self.generation = generation
    }
}

public enum RemoteEvent: Sendable {
    case started(RemoteSessionID, key: UInt8)
    case pcm(RemoteSessionID, samples: [Int16])
    case stopped(RemoteSessionID)
    case interrupted(RemoteSessionID)
}

/// Values are keyboard usages from the USB HID Usage Tables.
public protocol KeyboardOutput: AnyObject {
    func setKey(_ usage: UInt8, pressed: Bool) async throws
}

/// Sessions use signed 16-bit mono PCM at 16 kHz.
public protocol VoiceAudioOutput: AnyObject {
    func begin() async throws
    func write(_ samples: [Int16]) async throws
    func finish() async throws
    func abort() async
}

public enum SessionError: Error, Equatable {
    case busy
    case invalidKey
}

/// Deliver events from one async consumer and await each call before delivering
/// the next event. An audio adapter finishes after its queued PCM has drained.
public final class RemoteSession {
    private let keyboard: any KeyboardOutput
    private let audio: any VoiceAudioOutput
    private var active: (id: RemoteSessionID, key: UInt8)?
    private var pendingRelease: UInt8?

    public init(keyboard: any KeyboardOutput, audio: any VoiceAudioOutput) {
        self.keyboard = keyboard
        self.audio = audio
    }

    /// Consume a provider's voice edges and PCM in delivery order, across batch boundaries.
    public func handleVoiceInput(_ input: RemoteInput, from id: RemoteSessionID, key: UInt8) async throws {
        switch input {
        case .button(.voice, pressed: true): try await handle(.started(id, key: key))
        case .button(.voice, pressed: false): try await handle(.stopped(id))
        case let .microphone(samples): try await handle(.pcm(id, samples: samples))
        default: break
        }
    }

    public func handle(_ event: RemoteEvent) async throws {
        if let pendingRelease { try await release(pendingRelease) }
        switch event {
        case let .started(id, key):
            if active?.id == id { return }
            guard active == nil else { throw SessionError.busy }
            guard key >= 4 else { throw SessionError.invalidKey }
            do { try await audio.begin() }
            catch {
                await audio.abort()
                throw error
            }
            do {
                try await keyboard.setKey(key, pressed: true)
                active = (id, key)
            } catch {
                await audio.abort()
                try? await release(key)
                throw error
            }
        case let .pcm(id, samples):
            guard active?.id == id, !samples.isEmpty else { return }
            do {
                try await audio.write(samples)
            } catch {
                try? await handle(.interrupted(id))
                throw error
            }
        case let .stopped(id):
            guard let active, active.id == id else { return }
            self.active = nil
            do {
                try await audio.finish()
            } catch {
                await audio.abort()
                try? await release(active.key)
                throw error
            }
            try await release(active.key)
        case let .interrupted(id):
            guard let active, active.id == id else { return }
            self.active = nil
            await audio.abort()
            try await release(active.key)
        }
    }

    private func release(_ key: UInt8) async throws {
        pendingRelease = key
        try await keyboard.setKey(key, pressed: false)
        pendingRelease = nil
    }
}
