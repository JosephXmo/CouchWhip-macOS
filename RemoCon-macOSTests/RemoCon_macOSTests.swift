import Core
import Testing

struct RemoCon_macOSTests {
    @Test func drainsBeforeReleasingKey() async throws {
        let output = RecordingOutput()
        let session = RemoteSession(keyboard: output, audio: output)
        let id = RemoteSessionID(deviceID: "remote")

        try await session.handle(.started(id, key: 0x04))
        try await session.handle(.pcm(id, samples: [1, 2]))
        try await session.handle(.stopped(id))
        try await session.handle(.stopped(id))

        #expect(output.events == [.begin, .key(0x04, true), .samples([1, 2]), .drain, .key(0x04, false)])
    }

    @Test func interruptionRejectsOldGenerationAndReleasesKey() async throws {
        let output = RecordingOutput()
        let session = RemoteSession(keyboard: output, audio: output)
        let old = RemoteSessionID(deviceID: "remote")
        let current = RemoteSessionID(deviceID: old.deviceID)

        try await session.handle(.started(old, key: 0x04))
        try await session.handle(.interrupted(old))
        try await session.handle(.started(current, key: 0x05))
        try await session.handle(.pcm(old, samples: [99]))
        try await session.handle(.stopped(old))
        try await session.handle(.pcm(current, samples: [7]))
        try await session.handle(.stopped(current))

        #expect(output.events == [
            .begin, .key(0x04, true), .abort, .key(0x04, false),
            .begin, .key(0x05, true), .samples([7]), .drain, .key(0x05, false)
        ])
    }

    @Test func providerVoiceInputDropsLateFramesAndIgnoresOtherButtons() async throws {
        let output = RecordingOutput()
        let session = RemoteSession(keyboard: output, audio: output)
        let id = RemoteSessionID(deviceID: "provider")
        try await session.handleVoiceInput(.button(.home, pressed: true), from: id, key: 0x68)
        try await session.handleVoiceInput(.button(.voice, pressed: true), from: id, key: 0x68)
        try await session.handleVoiceInput(.microphone(samples: [1, -1]), from: id, key: 0x68)
        try await session.handle(.interrupted(id))
        try await session.handleVoiceInput(.microphone(samples: [2]), from: id, key: 0x68)
        try await session.handleVoiceInput(.button(.voice, pressed: false), from: id, key: 0x68)
        #expect(output.events == [.begin, .key(0x68, true), .samples([1, -1]), .abort, .key(0x68, false)])
    }

    @Test func simulationDeliversKeyPairAndAudio() async throws {
        let result = try await runSessionSimulation()
        #expect(result.keyDowns == 1)
        #expect(result.keyUps == 1)
        #expect(result.samples == 160)
    }

    @Test func retriesFailedKeyReleaseBeforeAcceptingTheNextPress() async throws {
        let output = RecordingOutput()
        let session = RemoteSession(keyboard: output, audio: output)
        let first = RemoteSessionID(deviceID: "first")
        try await session.handle(.started(first, key: 4))
        output.failNextRelease = true
        await #expect(throws: RecordingOutput.Failure.self) { try await session.handle(.stopped(first)) }
        try await session.handle(.started(RemoteSessionID(deviceID: "next"), key: 5))
        #expect(output.events == [.begin, .key(4, true), .drain, .key(4, false), .begin, .key(5, true)])
    }
}

private final class RecordingOutput: KeyboardOutput, VoiceAudioOutput {
    enum Event: Equatable {
        case key(UInt8, Bool)
        case begin
        case samples([Int16])
        case drain
        case abort
    }

    var events: [Event] = []
    enum Failure: Error { case keyRelease }
    var failNextRelease = false

    func setKey(_ usage: UInt8, pressed: Bool) throws {
        if !pressed && failNextRelease {
            failNextRelease = false
            throw Failure.keyRelease
        }
        events.append(.key(usage, pressed))
    }
    func begin() { events.append(.begin) }
    func write(_ samples: [Int16]) { events.append(.samples(samples)) }
    func finish() { events.append(.drain) }
    func abort() { events.append(.abort) }
}
