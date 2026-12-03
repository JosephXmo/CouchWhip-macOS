import ExtensionFoundation
import Foundation
import Core

@main
struct DummyRemote: AppExtension {
    @AppExtensionPoint.Bind
    var extensionPoint: AppExtensionPoint {
        AppExtensionPoint.Identifier(host: "xyz.arianet.RemoCon-macOS.Service", name: "remote-provider")
    }

    var configuration: some AppExtensionConfiguration {
        ConnectionHandler { (connection: NSXPCConnection) in
            // ExtensionFoundation admits the bundled provider through the host-scoped point.
            connection.exportedInterface = NSXPCInterface(with: RemoteProviderProtocol.self)
            connection.exportedObject = DummyProvider()
            connection.resume()
            return true
        }
    }
}

private final class DummyProvider: NSObject, RemoteProviderProtocol {
    private let descriptor = ProviderDescriptor(
            model: "Dummy Remote", buttons: Set(DummyReplayCheck.buttons),
            capabilities: [.buttons, .microphone, .touchpad, .imu, .infraredReceive]
        )
    func validateReplay(_ data: Data, reply: @escaping (String?) -> Void) {
        do {
            let events = try JSONDecoder().decode([RemoteInput].self, from: data)
            _ = try DummyReplayCheck(descriptor: descriptor, events: events)
            reply(nil)
        } catch { reply(error.localizedDescription) }
    }

    func describe(reply: @escaping (Int, Data) -> Void) {
        reply(ProviderContract.version, (try? JSONEncoder().encode(descriptor)) ?? Data())
    }

    // NSXPCConnection delivers requests to this per-connection object serially.
    private var activeSession: String?
    private var cursor = 0
    private let fixture = makeFixture()

    func readInput(session: String, reply: @escaping (Data?, String?) -> Void) {
        guard UUID(uuidString: session) != nil, activeSession == nil || activeSession == session else {
            reply(nil, "Invalid input session.")
            return
        }
        guard cursor < fixture.count else {
            reply(nil, "The input session has ended.")
            return
        }
        activeSession = session
        let end = min(cursor + 4, fixture.count)
        let batch = RemoteInputBatch(session: session, isFinal: end == fixture.count,
                                     processID: getpid(), events: Array(fixture[cursor..<end]))
        do {
            let encoded = try JSONEncoder().encode(batch)
            cursor = end
            reply(encoded, nil)
        } catch {
            reply(nil, error.localizedDescription)
        }
    }

    private static func makeFixture() -> [RemoteInput] {
        var events: [RemoteInput] = []
        for button in DummyReplayCheck.buttons {
            events.append(.button(button, pressed: true))
            if button == .voice {
                // 100 ms of 400 Hz square wave. Each frame covers 10 ms.
                let frame: [Int16] = (0..<160).map { $0 % 40 < 20 ? 4096 : -4096 }
                events += Array(repeating: .microphone(samples: frame), count: 10)
            }
            events.append(.button(button, pressed: false))
        }
        events += [
            .touch(contact: 0, phase: .began, x: 0.25, y: 0.5),
            .touch(contact: 0, phase: .moved, x: 0.75, y: 0.5),
            .touch(contact: 0, phase: .ended, x: 0.75, y: 0.5),
            .motion(acceleration: Vector3(0, 0, 9.81), angularVelocity: Vector3(0, 0.5, 0)),
            .infrared(pulsesMicroseconds: [2400, 600, 1200, 600, 600])
        ]
        return events
    }
}
