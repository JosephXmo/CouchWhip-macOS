import Foundation
import Core

final class ServiceAgent: NSObject, RemoConAgentProtocol {
    private let capture: ExclusiveCapture

    init(bus: RemoteEventBus) { capture = ExclusiveCapture(bus: bus) }

    func checkCaptureAccess(reply: @escaping (Bool, NSError?) -> Void) {
        Task {
            let link = NSXPCConnection(machServiceName: CaptureEndpoint.mach, options: .privileged)
            link.setCodeSigningRequirement(CaptureEndpoint.helperRequirement)
            link.remoteObjectInterface = NSXPCInterface(with: CaptureProtocol.self)
            link.resume()
            defer { link.invalidate() }
            do {
                let allowed: Bool = try await RemoteProviderHost.request(link, by: .now() + 15) {
                    (helper: CaptureProtocol, receive) in
                    helper.checkInputAccess { allowed, error in
                        if let error { receive(.failure(RemoteProviderHost.failure(error))) }
                        else { receive(.success(allowed)) }
                    }
                }
                reply(allowed, nil)
            } catch { reply(false, error as NSError) }
        }
    }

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
            do { reply(try await RemoteProviderHost.runVoiceFixture(), nil) }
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
