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
if CommandLine.arguments.dropFirst() == ["--test-dummy-remote"] {
    Task {
        do {
            print(try await RemoteProviderHost.runDummy())
            exit(EXIT_SUCCESS)
        } catch {
            print("Agent \(getpid()) • \(String(reflecting: error)) • \(error.localizedDescription)")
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
