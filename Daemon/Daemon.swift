import Foundation
import RemoConCore

final class Daemon: NSObject, RemoConAgentProtocol {
    func status(reply: @escaping (Int, Int32) -> Void) {
        reply(AgentEndpoint.protocolVersion, ProcessInfo.processInfo.processIdentifier)
    }

    func runSimulation(reply: @escaping (Int, Int, Int, String?) -> Void) {
        Task {
            do {
                let result = try await runSessionSimulation()
                reply(result.keyDowns, result.keyUps, result.samples, nil)
            } catch {
                reply(0, 0, 0, error.localizedDescription)
            }
        }
    }
}
