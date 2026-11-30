import Foundation
import RemoConCore

final class ServiceDelegate: NSObject, NSXPCListenerDelegate {
    private let daemon = Daemon()

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: RemoConAgentProtocol.self)
        connection.exportedObject = daemon
        connection.resume()
        return true
    }
}

// One-shot entry point for a launchd smoke test in an independent job.
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--decode-rc003"] {
    Task {
        do {
            try await RemoteProviderHost.decodeRC003()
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
    guard options.isSubset(of: ["--wav", "--virtual-hid"]) else { exit(EX_USAGE) }
    let exportWave = options.contains("--wav")
    Task {
        do {
            let report = try await RemoteProviderHost.runDummy(exportWaveTo: exportWave ? .standardOutput : nil,
                                                               virtualHID: options.contains("--virtual-hid"))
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

let delegate = ServiceDelegate()
let listener = NSXPCListener(machServiceName: AgentEndpoint.machServiceName)
listener.setConnectionCodeSigningRequirement(AgentEndpoint.appRequirement)
listener.delegate = delegate
listener.resume()
dispatchMain()
