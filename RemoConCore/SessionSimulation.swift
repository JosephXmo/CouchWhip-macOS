public struct SimulationResult: Equatable, Sendable {
    public let keyDowns: Int
    public let keyUps: Int
    public let samples: Int
}

public func runSessionSimulation() async throws -> SimulationResult {
    let output = SimulationOutput()
    let coordinator = RemoteSession(keyboard: output, audio: output)
    let id = RemoteSessionID(deviceID: "simulation")

    try await coordinator.handle(.started(id, key: 0x04))
    try await coordinator.handle(.pcm(id, samples: Array(repeating: 0, count: 160)))
    try await coordinator.handle(.stopped(id))

    return SimulationResult(keyDowns: output.keyDowns, keyUps: output.keyUps, samples: output.samples)
}

private final class SimulationOutput: KeyboardOutput, VoiceAudioOutput {
    var keyDowns = 0
    var keyUps = 0
    var samples = 0

    func setKey(_ usage: UInt8, pressed: Bool) {
        if pressed {
            keyDowns += 1
        } else {
            keyUps += 1
        }
    }

    func begin() {}

    func write(_ samples: [Int16]) {
        self.samples += samples.count
    }

    func finish() {}
    func abort() {}
}
