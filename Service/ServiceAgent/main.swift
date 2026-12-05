import Foundation
import Core

final class ServiceAgentDelegate: NSObject, NSXPCListenerDelegate {
    private let service: ServiceAgent
    init(bus: RemoteEventBus) { service = ServiceAgent(bus: bus) }

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: RemoConAgentProtocol.self)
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
            guard argument == "--decode-hid" || catalog.entries.contains(where: { $0.manifest.legacyReplayArgument == argument }) else {
                exit(EX_USAGE)
            }
            try await RemoteProviderHost.decodeHID(catalog: catalog)
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }
    dispatchMain()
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

let bus = RemoteEventBus()
let eventDelegate = RemoteEventListener(bus: bus)
let events = NSXPCListener(machServiceName: RemoteEventEndpoint.machServiceName)
events.setConnectionCodeSigningRequirement(AgentEndpoint.appRequirement)
events.delegate = eventDelegate
events.resume()

let delegate = ServiceAgentDelegate(bus: bus)
let listener = NSXPCListener(machServiceName: AgentEndpoint.machServiceName)
listener.setConnectionCodeSigningRequirement(AgentEndpoint.appRequirement)
listener.delegate = delegate
listener.resume()
dispatchMain()
