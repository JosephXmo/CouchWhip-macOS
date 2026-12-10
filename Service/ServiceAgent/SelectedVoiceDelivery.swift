import Core
import Foundation

/// The ordered Selected stream can wait for an adapter and drain to its original
/// target without stalling decoding or the next Mixed utterance.
final class SelectedVoiceDelivery {
    enum Event {
        case begin(start: (@escaping (Bool) -> Void) -> Void, finish: (Bool) -> Void)
        case samples([Int16])
        case end
    }

    private let input: AsyncStream<Event>.Continuation
    private let worker: Task<Void, Never>

    init(output: VoiceAudioOutput, status: @escaping (String) async -> Void) {
        let (events, input) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingOldest(512))
        self.input = input
        worker = Task {
            var finishAction: ((Bool) -> Void)?
            func cancelTake() async {
                guard let finish = finishAction else { return }
                finishAction = nil
                await output.abort()
                finish(true)
            }
            for await event in events {
                if Task.isCancelled { break }
                do {
                    switch event {
                    case let .begin(start, finish):
                        await cancelTake()
                        do {
                            try await output.begin()
                            try Task.checkCancellation()
                        } catch {
                            await output.abort()
                            throw error
                        }
                        finishAction = finish
                        let (gate, signal) = AsyncStream<Void>.makeStream()
                        start { _ in signal.finish() }
                        // Cancellation wakes the loop even when a target never replies.
                        for await _ in gate {}
                    case let .samples(samples):
                        if finishAction != nil { try await output.write(samples) }
                    case .end:
                        if let finish = finishAction {
                            try await output.finish()
                            finish(false)
                            finishAction = nil
                        }
                    }
                } catch {
                    await cancelTake()
                    await status("Selected voice: " + error.localizedDescription)
                }
            }
            await cancelTake()
        }
    }

    func send(_ event: Event) -> Bool {
        if case .enqueued = input.yield(event) { return true }
        return false
    }

    func stop() async {
        worker.cancel()
        input.finish()
        await worker.value
    }
}
