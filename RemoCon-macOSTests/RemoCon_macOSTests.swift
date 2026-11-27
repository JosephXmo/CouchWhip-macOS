import RemoConCore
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

    @Test func simulationDeliversKeyPairAndAudio() async throws {
        let result = try await runSessionSimulation()
        #expect(result.keyDowns == 1)
        #expect(result.keyUps == 1)
        #expect(result.samples == 160)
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

    func setKey(_ usage: UInt8, pressed: Bool) { events.append(.key(usage, pressed)) }
    func begin() { events.append(.begin) }
    func write(_ samples: [Int16]) { events.append(.samples(samples)) }
    func finish() { events.append(.drain) }
    func abort() { events.append(.abort) }
}
