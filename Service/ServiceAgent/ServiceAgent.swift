import Foundation
import Core

final class ServiceAgent: NSObject, CouchWhipAgentProtocol {
    private let routing = VoiceRouting()
    private let capture: ExclusiveCapture

    private let adapters: AdapterHost

    init(bus: RemoteEventBus, adapters: AdapterHost) {
        capture = ExclusiveCapture(bus: bus, adapters: adapters, routing: routing)
        self.adapters = adapters
    }

    func loadAdapter(bookmark: Data, reply: @escaping (String?) -> Void) { adapters.load(bookmark, reply: reply) }
    func unloadAdapter(identity: String, reply: @escaping () -> Void) { adapters.unload(identity, reply: reply) }
    func enrollExternalAdapter(id: String, reply: @escaping (String?, String?, String?) -> Void) { adapters.enroll(id, reply: reply) }
    func revokeExternalAdapter(id: String, reply: @escaping (String?) -> Void) { adapters.revoke(id, reply: reply) }
    func discardServiceFiles(reply: @escaping (String?) -> Void) { adapters.discardServiceFiles(reply: reply) }
    func adapterStatus(reply: @escaping (Data?) -> Void) { adapters.status(reply) }
    func mapAdapterAction(device: String, button: String, adapter: String?, action: String?, reply: @escaping (String?) -> Void) {
        adapters.map(device: device, button: button, adapter: adapter, action: action, reply: reply)
    }

    func primaryRemote(reply: @escaping (String?) -> Void) { reply(routing.primaryID) }
    func selectPrimaryRemote(_ deviceID: String?, reply: @escaping () -> Void) {
        routing.select(deviceID)
        reply()
    }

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

    func connectedRemotes(reply: @escaping (Data?, String?) -> Void) {
        Task {
            do { reply(try JSONEncoder().encode(await capture.connectedRemotes()), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    func captureRemote(registryID: UInt64, reply: @escaping (String?) -> Void) {
        Task {
            do {
                try await capture.capture(registryID: registryID)
                reply(nil)
            } catch { reply(error.localizedDescription) }
        }
    }

    func releaseRemote(registryID: UInt64, reply: @escaping (String?) -> Void) {
        Task {
            await capture.release(registryID: registryID)
            reply(nil)
        }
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
