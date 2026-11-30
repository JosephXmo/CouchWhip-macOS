import Foundation
import RemoConCore

final class Daemon: NSObject, RemoConAgentProtocol {
    private let capture = ExclusiveCapture()

    func exclusiveStatus(reply: @escaping (String, String) -> Void) {
        Task {
            let (phase, detail) = await capture.status()
            reply(phase, detail)
        }
    }

    func startExclusive(reply: @escaping () -> Void) {
        Task { await capture.start(); reply() }
    }

    func stopExclusive(reply: @escaping () -> Void) {
        Task { await capture.stop(); reply() }
    }

    func status(reply: @escaping (Int, Int32) -> Void) {
        reply(AgentEndpoint.protocolVersion, ProcessInfo.processInfo.processIdentifier)
    }

    func testDummyRemote(reply: @escaping (String?, String?) -> Void) {
        Task {
            do { reply(try await RemoteProviderHost.runDummy(), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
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
