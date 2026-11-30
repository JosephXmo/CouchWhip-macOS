import ExtensionFoundation
import Foundation
import RemoConCore

enum RemoteProviderHost {
    private static let dummyIdentifier = "xyz.arianet.RemoCon-macOS.Daemon.DummyRemote"

    static func runDummy(exportWaveTo output: FileHandle? = nil, virtualHID: Bool = false) async throws -> String {
        let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .remoteProvider)
        let state = monitor.state
        guard let identity = state.identities.first(where: { $0.bundleIdentifier == dummyIdentifier }) else {
            throw failure("Dummy Remote unavailable (enabled \(state.identities.count), disabled \(state.disabledCount), awaiting approval \(state.unapprovedCount)).")
        }
        let process = try await AppExtensionProcess(configuration: .init(appExtensionIdentity: identity))
        defer { process.invalidate() }
        let connection = try process.makeXPCConnection()
        defer { connection.invalidate() }
        connection.remoteObjectInterface = NSXPCInterface(with: RemoteProviderProtocol.self)
        connection.resume()

        let deadline = DispatchTime.now() + 5
        let (version, metadata): (Int, Data) = try await request(connection, by: deadline) { (provider: RemoteProviderProtocol, receive) in
            provider.describe { receive(.success(($0, $1))) }
        }
        guard version == ProviderContract.version else { throw failure("Unsupported provider protocol \(version).") }
        let descriptor = try JSONDecoder().decode(ProviderDescriptor.self, from: metadata)
        let id = RemoteSessionID(deviceID: identity.bundleIdentifier)
        let peerPID = connection.processIdentifier
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("remocon-\(id.generation.uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let device = virtualHID ? try await VirtualKeyboard() : nil
        try await device?.verifyEnumeration()
        let keyboard = DiagnosticVoiceKey(device: device)
        let recording = try WaveRecordingOutput(url: url)
        let voice = RemoteSession(keyboard: keyboard, audio: recording)
        var events: [RemoteInput] = []
        do {
            try await readDummyInput(connection, session: id.generation.uuidString, peerPID: peerPID, by: deadline) { batch in
                for input in batch.events {
                    try await voice.handleVoiceInput(input, from: id, key: DiagnosticVoiceKey.usage)
                }
                events.append(contentsOf: batch.events)
            }
            let result = try DummyReplayCheck(descriptor: descriptor, events: events)
            guard keyboard.edges == [true, false] else { throw failure("Missing diagnostic voice key edges.") }
            try recording.verify(frames: result.samples)
            if let output { try output.write(contentsOf: Data(contentsOf: url)) }
            let hid = device.map { " • HID registry \($0.registryID) • F13 down/up dispatched" } ?? ""
            return "\(descriptor.model) • agent \(getpid()) • extension \(peerPID) • \(result.buttonPairs) button pairs • \(result.samples) PCM samples • touch \(result.touchEvents) • IMU \(result.motionEvents) • IR \(result.infraredEvents) • WAV \(result.samples) frames\(hid)"
        } catch {
            try? await voice.handle(.interrupted(id))
            try? await device?.releaseAll()
            throw error
        }
    }

    private static func readDummyInput(
        _ connection: NSXPCConnection, session: String, peerPID: Int32, by deadline: DispatchTime,
        consume: (RemoteInputBatch) async throws -> Void
    ) async throws {
        // A finite diagnostic must also terminate if a provider never reports end of input.
        for _ in 0..<64 {
            let data: Data = try await request(connection, by: deadline) { (provider: RemoteProviderProtocol, receive) in
                provider.readInput(session: session) { bytes, error in
                    guard let bytes, error == nil else {
                        receive(.failure(failure(error ?? "Missing input batch.")))
                        return
                    }
                    receive(.success(bytes))
                }
            }
            guard data.count <= 65536 else { throw failure("Oversized dummy input batch.") }
            let batch = try JSONDecoder().decode(RemoteInputBatch.self, from: data)
            guard batch.session == session, peerPID > 0, peerPID != getpid(), batch.processID == peerPID else {
                throw failure("Input batch came from an unexpected process or session.")
            }
            try await consume(batch)
            if batch.isFinal { return }
        }
        throw failure("Dummy Remote exceeded the diagnostic batch limit.")
    }

    static func request<T, Provider>(
        _ connection: NSXPCConnection, by deadline: DispatchTime,
        send: (Provider, @escaping (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let reply = PendingReply(continuation)
            let timeout = DispatchWorkItem { reply.finish(.failure(failure("Dummy Remote timed out."))) }
            DispatchQueue.global().asyncAfter(deadline: deadline, execute: timeout)
            let receive: (Result<T, Error>) -> Void = { result in
                timeout.cancel()
                reply.finish(result)
            }
            guard let provider = connection.remoteObjectProxyWithErrorHandler({
                receive(.failure($0))
            }) as? Provider else {
                receive(.failure(failure("Missing provider interface.")))
                return
            }
            send(provider, receive)
        }
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "RemoCon.ProviderHost", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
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

/// The explicit HID probe forwards F13. Ordinary diagnostics only record its edges.
private final class DiagnosticVoiceKey: KeyboardOutput {
    static let usage: UInt8 = 0x68
    private(set) var edges: [Bool] = []

    private let device: VirtualKeyboard?

    init(device: VirtualKeyboard?) { self.device = device }

    func setKey(_ usage: UInt8, pressed: Bool) async throws {
        guard usage == Self.usage else { throw SessionError.invalidKey }
        try await device?.setKey(usage, pressed: pressed)
        edges.append(pressed)
    }
}
