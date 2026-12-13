import Foundation
import Core

final class ServiceAgentDelegate: NSObject, NSXPCListenerDelegate {
    private let service: ServiceAgent
    init(bus: RemoteEventBus, adapters: AdapterHost) { service = ServiceAgent(bus: bus, adapters: adapters) }

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: CouchWhipAgentProtocol.self)
        connection.exportedObject = service
        connection.resume()
        return true
    }
}

// One-shot entry point for a launchd smoke test in an independent job.
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.count == 1, let argument = arguments.first, argument.hasPrefix("--decode-") {
    Task {
        do {
            let catalog = try ProviderCatalog()
            guard argument == "--decode-hid" || argument == "--decode-gatt-pcm" || catalog.entries.contains(where: { $0.manifest.legacyReplayArgument == argument }) else {
                exit(EX_USAGE)
            }
            try await RemoteProviderHost.decodeHID(catalog: catalog, exportPCM: argument == "--decode-gatt-pcm")
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }
    dispatchMain()
}
if arguments.first == "--load-bundle", arguments.count == 2 {
    let url = URL(fileURLWithPath: arguments[1])
    do {
        let entry = try ProviderCatalog.Entry(url: url, isInstalled: false)
        var driver: NSObject? = try ModelDriverRuntime.load(entry)
        let identifier = entry.identifier
        let role = entry.manifest.role.rawValue
        if let decoder = driver as? HIDRemoteDecoderProtocol {
            var version = 0
            decoder.describe { version = $0; _ = $1 }
            guard version == 1 else { throw ModelDriverRuntime.loadingError("HID decoder handshake returned version \(version).") }
        } else if let fixture = driver as? RemoteProviderProtocol {
            var version = 0
            fixture.describe { version = $0; _ = $1 }
            guard version == ProviderContract.version else { throw ModelDriverRuntime.loadingError("Voice fixture handshake returned version \(version).") }
        } else {
            throw ModelDriverRuntime.loadingError("The bundle principal class does not implement a model driver.")
        }
        driver = nil
        let unmapped = ModelDriverRuntime.unload(entry, unmap: true)
        var reloaded: NSObject? = try ModelDriverRuntime.load(entry)
        reloaded = nil
        _ = ModelDriverRuntime.unload(entry, unmap: true)
        let line = "loaded \(identifier) role \(role) unmapped=\(unmapped) active=\(ModelDriverRuntime.activeLoads(of: entry))\n"
        try FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
        exit(EXIT_SUCCESS)
    } catch {
        let message = "Agent \(getpid()) • \(error.localizedDescription)\n"
        try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
        exit(EXIT_FAILURE)
    }
}
if arguments.first == "--test-dummy-remote" {
    let options = Set(arguments.dropFirst())
    guard options.isSubset(of: ["--wav"]) else { exit(EX_USAGE) }
    let exportWave = options.contains("--wav")
    Task {
        do {
            let report = try await RemoteProviderHost.runVoiceFixture(exportWaveTo: exportWave ? .standardOutput : nil)
            let stream = exportWave ? FileHandle.standardError : FileHandle.standardOutput
            try stream.write(contentsOf: Data((report + "\n").utf8))
            exit(EXIT_SUCCESS)
        } catch {
            let message = "Agent \(getpid()) • \(error.localizedDescription)\n"
            try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
            exit(EXIT_FAILURE)
        }
    }
    dispatchMain()
}

let adapters = AdapterHost()
let bus = RemoteEventBus(onChange: adapters.consume)
let eventDelegate = RemoteEventListener(bus: bus)
let events = NSXPCListener(machServiceName: RemoteEventEndpoint.machServiceName)
events.setConnectionCodeSigningRequirement(AgentEndpoint.appRequirement)
events.delegate = eventDelegate
events.resume()

let delegate = ServiceAgentDelegate(bus: bus, adapters: adapters)
let listener = NSXPCListener(machServiceName: AgentEndpoint.machServiceName)
listener.setConnectionCodeSigningRequirement(AgentEndpoint.appRequirement)
listener.delegate = delegate
listener.resume()
dispatchMain()
