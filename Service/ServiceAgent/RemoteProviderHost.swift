import Foundation
import Core

enum RemoteProviderHost {
    static func runVoiceFixture(exportWaveTo output: FileHandle? = nil) async throws -> String {
        let catalog = try ProviderCatalog()
        let entry = try catalog.select(.voiceFixture)
        var driver: NSObject? = try ModelDriverRuntime.load(entry)
        var caught: Error?
        var report = ""
        do {
            guard let provider = driver as? RemoteProviderProtocol else {
                throw diagnostics(for: entry).failure("The model driver principal class does not provide the voice fixture.")
            }
            let deadline = DispatchTime.now() + 5
            let (version, metadata): (Int, Data) = try await invoke(provider, by: deadline) { fixture, receive in
                fixture.describe { receive(.success(($0, $1))) }
            }
            guard version == ProviderContract.version else { throw failure("Unsupported fixture protocol \(version).") }
            let descriptor = try JSONDecoder().decode(ProviderDescriptor.self, from: metadata)
            let id = RemoteSessionID(deviceID: entry.identifier)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("couchwhip-\(id.generation.uuidString).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            let keyboard = DiagnosticVoiceKey()
            let recording = try WaveRecordingOutput(url: url)
            let voice = RemoteSession(keyboard: keyboard, audio: recording)
            var events: [RemoteInput] = []
            do {
                try await readFixture(provider, session: id.generation.uuidString, by: deadline) { batch in
                    for input in batch.events {
                        try await voice.handleVoiceInput(input, from: id, key: DiagnosticVoiceKey.usage)
                    }
                    events.append(contentsOf: batch.events)
                }
                let observed = try JSONEncoder().encode(events)
                let error: String? = try await invoke(provider, by: deadline) { fixture, receive in
                    fixture.validateReplay(observed) { receive(.success($0)) }
                }
                if let error { throw failure(error) }
                var pairs = 0, samples = 0, touch = 0, motion = 0, infrared = 0
                for event in events {
                    switch event {
                    case .button(_, pressed: false): pairs += 1
                    case let .microphone(frame): samples += frame.count
                    case .touch: touch += 1
                    case .motion: motion += 1
                    case .infrared: infrared += 1
                    default: break
                    }
                }
                guard keyboard.edges == [true, false] else { throw failure("Missing diagnostic voice key edges.") }
                try recording.verify(frames: samples)
                if let output { try output.write(contentsOf: Data(contentsOf: url)) }
                report = "\(descriptor.model) • agent \(getpid()) • bundle \(entry.identifier) • \(pairs) button pairs • \(samples) PCM samples • touch \(touch) • IMU \(motion) • IR \(infrared) • WAV \(samples) frames"
            } catch {
                try? await voice.handle(.interrupted(id))
                throw error
            }
        } catch {
            caught = error
        }
        driver = nil
        _ = ModelDriverRuntime.unload(entry)
        if let caught { throw caught }
        return report
    }

    private static func readFixture(
        _ provider: RemoteProviderProtocol, session: String, by deadline: DispatchTime,
        consume: (RemoteInputBatch) async throws -> Void
    ) async throws {
        // A finite diagnostic must also terminate if a provider never reports end of input.
        for _ in 0..<64 {
            let data: Data = try await invoke(provider, by: deadline) { fixture, receive in
                fixture.readInput(session: session) { bytes, error in
                    guard let bytes, error == nil else {
                        receive(.failure(failure(error ?? "Missing input batch.")))
                        return
                    }
                    receive(.success(bytes))
                }
            }
            guard data.count <= 65536 else { throw failure("Oversized fixture input batch.") }
            let batch = try JSONDecoder().decode(RemoteInputBatch.self, from: data)
            guard batch.session == session, batch.processID == getpid() else {
                throw failure("Input batch came from an unexpected process or session.")
            }
            try await consume(batch)
            if batch.isFinal { return }
        }
        throw failure("Fixture exceeded the diagnostic batch limit.")
    }

    static func diagnostics(for entry: ProviderCatalog.Entry) -> ProviderDiagnostics {
        ProviderDiagnostics(host: Bundle.main.bundleURL, driver: entry.url, provider: entry.identifier)
    }

    /// A missing key means the bundle loaded and its principal class matches the manifest.
    static func driverAvailability(for entries: [ProviderCatalog.Entry]) async -> [String: String] {
        var unavailable: [String: String] = [:]
        for entry in entries {
            do { try ModelDriverRuntime.preflight(entry) }
            catch {
                unavailable[entry.identifier] = diagnostics(for: entry)
                    .failure("The model driver bundle could not be loaded.", cause: error).localizedDescription
            }
        }
        return unavailable
    }

    static func invoke<T, Provider>(
        _ provider: Provider, by deadline: DispatchTime,
        send: (Provider, @escaping (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        try await deliver(by: deadline) { receive in send(provider, receive) }
    }

    static func request<T, Provider>(
        _ connection: NSXPCConnection, by deadline: DispatchTime,
        send: (Provider, @escaping (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        try await deliver(by: deadline) { receive in
            guard let provider = connection.remoteObjectProxyWithErrorHandler({
                receive(.failure($0))
            }) as? Provider else {
                receive(.failure(failure("Missing provider interface.")))
                return
            }
            send(provider, receive)
        }
    }

    private static func deliver<T>(
        by deadline: DispatchTime, start: (@escaping (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let reply = PendingReply(continuation)
            let timeout = DispatchWorkItem { reply.finish(.failure(failure("Provider timed out."))) }
            DispatchQueue.global().asyncAfter(deadline: deadline, execute: timeout)
            let receive: (Result<T, Error>) -> Void = { result in
                timeout.cancel()
                reply.finish(result)
            }
            start(receive)
        }
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "CouchWhip.ProviderHost", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// XPC failure, a normal reply, and the diagnostic deadline may race each other.
private final class PendingReply<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<T, Error>) {
        let pending = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }
}

/// Record the diagnostic voice key locally.
private final class DiagnosticVoiceKey: KeyboardOutput {
    static let usage: UInt8 = 0x68
    private(set) var edges: [Bool] = []

    func setKey(_ usage: UInt8, pressed: Bool) async throws {
        guard usage == Self.usage else { throw SessionError.invalidKey }
        edges.append(pressed)
    }
}
