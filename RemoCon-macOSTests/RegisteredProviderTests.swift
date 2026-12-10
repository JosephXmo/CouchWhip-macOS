import Foundation
import Core
import ServiceManagement
import XCTest
@testable import RemoCon_macOS

/// Opt in with TEST_RUNNER_REMOCON_TEST_REGISTERED_AGENT=1 when invoking xcodebuild test.
final class RegisteredProviderTests: XCTestCase {
    func testDeliveryContainsServicesCoreAndAudioDriver() throws {
        let app = Bundle.main.bundleURL
        let core = try XCTUnwrap(Bundle(url: app.appendingPathComponent("Contents/Frameworks/Core.framework")))
        XCTAssertNotNil(core.executableURL)
        let audio = try XCTUnwrap(Bundle(url: app.appendingPathComponent("Contents/PlugIns/RemoConAudio.driver")))
        XCTAssertEqual(audio.bundleIdentifier, "xyz.arianet.RemoCon.Audio")
        for (folder, plist) in [("LaunchAgents", AgentEndpoint.plistName),
                               ("LaunchDaemons", "xyz.arianet.RemoCon.capture.plist")] {
            let url = app.appendingPathComponent("Contents/Library/\(folder)/\(plist)")
            let data = try Data(contentsOf: url)
            let job = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            let program = try XCTUnwrap(job["BundleProgram"] as? String)
            let executable = app.appendingPathComponent(program)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path), executable.path)
            if folder == "LaunchAgents" {
                let host = try XCTUnwrap(Bundle(url: executable.deletingLastPathComponent()
                    .deletingLastPathComponent().deletingLastPathComponent()))
                let catalog = try ProviderCatalog(host: host)
                let rc003 = HIDDeviceIdentity(vendorID: 0x2717, productID: 0x32B8, transport: "Bluetooth Low Energy")
                let decoder = try catalog.select(.hidDecoder, device: rc003)
                XCTAssertEqual(decoder.identifier, "xyz.arianet.RemoCon-macOS.Service.RC003Remote")
                let adapter = host.bundleURL.appendingPathComponent("Contents/Helpers/TerminalAdapter")
                XCTAssertTrue(FileManager.default.isExecutableFile(atPath: adapter.path))
            }
        }
    }

    @MainActor
    func testDebugPanelReachesRegisteredServices() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOCON_TEST_SERVICE_STATUS"] == "1")
        let setup = ServiceSetup()
        try XCTSkipUnless(setup.agent.status == .enabled && setup.daemon.status == .enabled)
        try await setup.connectToAgent()
        let result: (Bool, NSError?) = try await setup.agentRequest { proxy, done in
            proxy.checkCaptureAccess { done(($0, $1)) }
        }
        XCTAssertNil(result.1)
        print("Panel → ServiceAgent → ServiceDaemon replied; input monitoring granted = \(result.0)")
        do {
            let _: Bool = try await setup.agentRequest(timeout: 1) { _, _ in }
            XCTFail("An unanswered request must time out.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("did not reply"), error.localizedDescription)
        }
    }

    func testRegisteredAgentRunsSimulation() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOCON_TEST_REGISTERED_AGENT"] == "1")
        let agent = SMAppService.agent(plistName: AgentEndpoint.plistName)
        try XCTSkipUnless(agent.status == .notRegistered || agent.status == .notFound,
                          "An existing registration must be preserved.")
        try agent.register()
        defer { XCTAssertNoThrow(try agent.unregister()) }
        XCTAssertEqual(agent.status, .enabled)
        guard agent.status == .enabled else { return }

        let completed = expectation(description: "Signed Agent runs the built-in simulation")
        let connection = NSXPCConnection(machServiceName: AgentEndpoint.machServiceName)
        connection.setCodeSigningRequirement(AgentEndpoint.agentRequirement)
        connection.remoteObjectInterface = NSXPCInterface(with: RemoConAgentProtocol.self)
        connection.resume()
        defer { connection.invalidate() }

        let provider = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler {
            XCTFail($0.localizedDescription)
            completed.fulfill()
        } as? RemoConAgentProtocol)
        provider.status { version, pid in
            XCTAssertEqual(version, AgentEndpoint.protocolVersion)
            XCTAssertNotEqual(pid, getpid())
            provider.runSimulation { downs, ups, samples, error in
                XCTAssertNil(error)
                XCTAssertEqual([downs, ups, samples], [1, 1, 160])
                provider.exclusiveStatus { phase, _ in
                    XCTAssertEqual(phase, "idle")
                    provider.stopExclusive {
                        provider.exclusiveStatus { stopped, _ in
                            XCTAssertEqual(stopped, "idle")
                            completed.fulfill()
                        }
                    }
                }
            }
        }
        await fulfillment(of: [completed], timeout: 20)
    }
}
