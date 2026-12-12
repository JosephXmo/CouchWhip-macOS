import ExtensionFoundation
import Foundation
import CoreServices
import Core

enum RemoteProviderHost {
    static func runVoiceFixture(exportWaveTo output: FileHandle? = nil) async throws -> String {
        let catalog = try ProviderCatalog()
        let entry = try catalog.select(.voiceFixture)
        let (identity, process, connection) = try await launch(entry)
        defer { process.invalidate() }
        defer { connection.invalidate() }
        connection.remoteObjectInterface = NSXPCInterface(with: RemoteProviderProtocol.self)
        connection.resume()

        let deadline = DispatchTime.now() + 5
        let (version, metadata): (Int, Data) = try await request(connection, by: deadline) { (provider: RemoteProviderProtocol, receive) in
            provider.describe { receive(.success(($0, $1))) }
        }
        guard version == ProviderContract.version else { throw failure("Unsupported fixture protocol \(version).") }
        let descriptor = try JSONDecoder().decode(ProviderDescriptor.self, from: metadata)
        let id = RemoteSessionID(deviceID: identity.bundleIdentifier)
        let peerPID = connection.processIdentifier
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("couchwhip-\(id.generation.uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let keyboard = DiagnosticVoiceKey()
        let recording = try WaveRecordingOutput(url: url)
        let voice = RemoteSession(keyboard: keyboard, audio: recording)
        var events: [RemoteInput] = []
        do {
            try await readFixture(connection, session: id.generation.uuidString, peerPID: peerPID, by: deadline) { batch in
                for input in batch.events {
                    try await voice.handleVoiceInput(input, from: id, key: DiagnosticVoiceKey.usage)
                }
                events.append(contentsOf: batch.events)
            }
            let observed = try JSONEncoder().encode(events)
            let error: String? = try await request(connection, by: deadline) { (provider: RemoteProviderProtocol, receive) in
                provider.validateReplay(observed) { receive(.success($0)) }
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
            return "\(descriptor.model) • agent \(getpid()) • extension \(peerPID) • \(pairs) button pairs • \(samples) PCM samples • touch \(touch) • IMU \(motion) • IR \(infrared) • WAV \(samples) frames"
        } catch {
            try? await voice.handle(.interrupted(id))
            throw error
        }
    }

    private static func readFixture(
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
            guard data.count <= 65536 else { throw failure("Oversized fixture input batch.") }
            let batch = try JSONDecoder().decode(RemoteInputBatch.self, from: data)
            guard batch.session == session, peerPID > 0, peerPID != getpid(), batch.processID == peerPID else {
                throw failure("Input batch came from an unexpected process or session.")
            }
            try await consume(batch)
            if batch.isFinal { return }
        }
        throw failure("Fixture exceeded the diagnostic batch limit.")
    }

    static func diagnostics(for entry: ProviderCatalog.Entry) -> ProviderDiagnostics {
        ProviderDiagnostics(host: Bundle.main.bundleURL, point: AppExtensionPoint.remoteProvider.id, provider: entry.identifier)
    }

    static func launch(_ entry: ProviderCatalog.Entry) async throws -> (AppExtensionIdentity, AppExtensionProcess, NSXPCConnection) {
        let identity = try await identity(for: entry)
        let process: AppExtensionProcess
        do { process = try await AppExtensionProcess(configuration: .init(appExtensionIdentity: identity)) }
        catch { throw diagnostics(for: entry).failure("ExtensionKit could not start the selected driver process.", cause: error) }
        do {
            let connection = try process.makeXPCConnection()
            if entry.isInstalled { connection.setCodeSigningRequirement(try entry.signingRequirement()) }
            return (identity, process, connection)
        }
        catch {
            process.invalidate()
            throw diagnostics(for: entry).failure("The driver process started, but its XPC connection could not be created.", cause: error)
        }
    }

    private static let indexLock = NSLock()
    private static var indexedBundledDrivers: Set<URL> = []

    /// A missing key means an enabled matching identity is currently available.
    static func driverAvailability(for entries: [ProviderCatalog.Entry]) async -> [String: String] {
        guard !entries.isEmpty else { return [:] }
        let registration = LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
        do {
            let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .remoteProvider)
            let state = monitor.state
            var unavailable: [String: String] = [:]
            for entry in entries {
                let d = diagnostics(for: entry)
                let count = state.identities.count { $0.bundleIdentifier == entry.identifier && $0.extensionPointIdentifier == d.point }
                if count == 0 {
                    // A fresh install may not have indexed the embedded extension yet.
                    // Queue the same lookup capture uses so the next poll can see it.
                    if !entry.isInstalled && indexLock.withLock({ indexedBundledDrivers.insert(entry.url).inserted }) {
                        Task { _ = try? await identity(for: entry) }
                    }
                    unavailable[entry.identifier] = d.indexed(enabled: state.identities.count, disabled: state.disabledCount,
                                                              unapproved: state.unapprovedCount, registration: registration,
                                                              indexer: "current system registry", installed: entry.isInstalled).localizedDescription
                } else if count > 1 {
                    unavailable[entry.identifier] = d.failure("ExtensionKit has multiple enabled copies of this driver.").localizedDescription
                }
            }
            return unavailable
        } catch {
            var unavailable: [String: String] = [:]
            for entry in entries { unavailable[entry.identifier] = diagnostics(for: entry).observation(error).localizedDescription }
            return unavailable
        }
    }

    static func identity(for entry: ProviderCatalog.Entry) async throws -> AppExtensionIdentity {
        let d = diagnostics(for: entry)
        let registration = LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
        let monitor: AppExtensionPoint.Monitor
        do { monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .remoteProvider) }
        catch { throw d.observation(error) }
        func find() throws -> AppExtensionIdentity? {
            let matches = monitor.identities.filter { $0.bundleIdentifier == entry.identifier && $0.extensionPointIdentifier == d.point }
            guard matches.count <= 1 else {
                throw d.failure("ExtensionKit returned \(matches.count) enabled identities for this driver. Check for duplicate registered copies of the host.")
            }
            return matches.first
        }
        if let identity = try find() { return identity }
        if entry.isInstalled {
            let state = monitor.state
            throw d.indexed(enabled: state.identities.count, disabled: state.disabledCount, unapproved: state.unapprovedCount,
                            registration: registration, indexer: "installed model driver app", installed: true)
        }
        let index = Process()
        index.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        index.arguments = ["-a", entry.url.path]
        do { try index.run() }
        catch { throw d.failure("Could not ask PlugInKit to index the driver at \(entry.url.path).", cause: error) }
        defer { if index.isRunning { index.terminate() } }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let identity = try find() { return identity }
            if !index.isRunning && index.terminationStatus != 0 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        if let identity = try find() { return identity }
        let state = monitor.state
        throw d.indexed(enabled: state.identities.count, disabled: state.disabledCount, unapproved: state.unapprovedCount,
                        registration: registration, indexer: index.isRunning ? "still running" : "exit \(index.terminationStatus)")
    }

    static func request<T, Provider>(
        _ connection: NSXPCConnection, by deadline: DispatchTime,
        send: (Provider, @escaping (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let reply = PendingReply(continuation)
            let timeout = DispatchWorkItem { reply.finish(.failure(failure("Provider timed out."))) }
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
