// Compile with SelectedVoiceDelivery.swift and Core.framework.
import Core
import Foundation

private final class Probe: VoiceAudioOutput {
    private let lock = NSLock()
    private var entries: [String] = []
    private var acknowledgement: ((Bool) -> Void)?

    func record(_ event: String) { lock.withLock { entries.append(event) } }
    var events: [String] { lock.withLock { entries } }

    func delay(_ callback: @escaping (Bool) -> Void) {
        lock.withLock { acknowledgement = callback; entries.append("awaiting-ack") }
    }
    func acknowledge() { lock.withLock { acknowledgement?(true); acknowledgement = nil } }
    func begin() { record("begin") }
    func write(_ samples: [Int16]) { record("pcm-\(samples[0])") }
    func finish() { record("drain") }
    func abort() { record("abort") }
}

@main
struct SelectedDeliveryCheck {
    private static func wait(_ test: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !test() {
            if ContinuousClock.now > deadline { throw CocoaError(.userCancelled) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func main() async throws {
        let probe = Probe()
        let worker = SelectedVoiceDelivery(output: probe) { probe.record($0) }
        precondition(worker.send(.begin(start: probe.delay, finish: { probe.record("a-\($0)") })))
        try await wait { probe.events.last == "awaiting-ack" }
        precondition(worker.send(.samples([1])))
        precondition(worker.send(.end))
        // Ingress must accept the complete next utterance while the first begin
        // still has no acknowledgement. Both Mixed packets can be delivered now.
        precondition(worker.send(.begin(start: { $0(true) }, finish: { probe.record("b-\($0)") })))
        precondition(worker.send(.samples([2])))
        precondition(worker.send(.end))
        precondition(probe.events == ["begin", "awaiting-ack"])
        probe.acknowledge()
        try await wait { probe.events.last == "b-false" }
        precondition(probe.events == ["begin", "awaiting-ack", "pcm-1", "drain", "a-false",
                                     "begin", "pcm-2", "drain", "b-false"])
        precondition(worker.send(.begin(start: probe.delay, finish: { probe.record("c-\($0)") })))
        try await wait { probe.events.last == "awaiting-ack" }
        await worker.stop()
        precondition(probe.events.suffix(2) == ["abort", "c-true"])
        probe.acknowledge()
        print("Verified next-utterance admission, ordered Selected PCM/end and cancellation during slow begin.")
    }
}
