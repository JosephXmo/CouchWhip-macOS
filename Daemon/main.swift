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

let delegate = ServiceDelegate()
let listener = NSXPCListener(machServiceName: AgentEndpoint.machServiceName)
listener.setConnectionCodeSigningRequirement(AgentEndpoint.appRequirement)
listener.delegate = delegate
listener.resume()
dispatchMain()
