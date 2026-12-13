import Foundation
import Core
import ServiceManagement
import XCTest
@testable import CouchWhip

/// Opt in with TEST_RUNNER_CW_TEST_REGISTERED_AGENT=1 when invoking xcodebuild test.
final class RegisteredProviderTests: XCTestCase {
    func testDeliveryContainsServicesCoreAudioAndBundledProviders() throws {
        let app = Bundle.main.bundleURL
        let core = try XCTUnwrap(Bundle(url: app.appendingPathComponent("Contents/Frameworks/Core.framework")))
        XCTAssertNotNil(core.executableURL)
        let audio = try XCTUnwrap(Bundle(url: app.appendingPathComponent("Contents/PlugIns/CouchWhipAudio.driver")))
        XCTAssertEqual(audio.bundleIdentifier, "xyz.arianet.CouchWhip.Audio")
        for (folder, plist) in [("LaunchAgents", AgentEndpoint.plistName),
                               ("LaunchDaemons", "xyz.arianet.CouchWhip.capture.plist")] {
            let url = app.appendingPathComponent("Contents/Library/\(folder)/\(plist)")
            let data = try Data(contentsOf: url)
            let job = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            let program = try XCTUnwrap(job["BundleProgram"] as? String)
            let executable = app.appendingPathComponent(program)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path), executable.path)
            if folder == "LaunchAgents" {
                let host = try XCTUnwrap(Bundle(url: executable.deletingLastPathComponent()
                    .deletingLastPathComponent().deletingLastPathComponent()))
                let extensions = host.bundleURL.appendingPathComponent("Contents/Extensions")
                XCTAssertFalse(FileManager.default.fileExists(atPath: extensions.appendingPathComponent("ServiceAgent.appexpt").path))
                let rc003Bundle = extensions.appendingPathComponent("RC003Remote.bundle")
                let dummyBundle = extensions.appendingPathComponent("DummyRemote.bundle")
                XCTAssertEqual(Bundle(url: rc003Bundle)?.object(forInfoDictionaryKey: "NSPrincipalClass") as? String, "RC003RemoteDriver")
                XCTAssertEqual(Bundle(url: dummyBundle)?.object(forInfoDictionaryKey: "NSPrincipalClass") as? String, "DummyRemoteDriver")
                let catalog = try ProviderCatalog(host: host)
                let rc003 = HIDDeviceIdentity(vendorID: 10007, productID: 12984, transport: "Bluetooth Low Energy")
                let decoder = try catalog.select(.hidDecoder, device: rc003)
                let fixture = try catalog.select(.voiceFixture)
                XCTAssertEqual(decoder.identifier, "xyz.arianet.CouchWhip.Service.RC003Remote")
                XCTAssertEqual(fixture.identifier, "xyz.arianet.CouchWhip.Service.DummyRemote")
                XCTAssertFalse(decoder.isInstalled)
                XCTAssertFalse(fixture.isInstalled)
                XCTAssertThrowsError(try ModelDriverStore.install(from: app)) {
                    XCTAssertTrue($0.localizedDescription.contains(".bundle"), $0.localizedDescription)
                }
                XCTAssertThrowsError(try ModelDriverStore.install(from: rc003Bundle)) {
                    XCTAssertTrue($0.localizedDescription.contains("already claims"), $0.localizedDescription)
                }
            }
        }
    }

    @MainActor
    func testDebugPanelReachesRegisteredServices() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CW_TEST_SERVICE_STATUS"] == "1")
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
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CW_TEST_REGISTERED_AGENT"] == "1")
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
        connection.remoteObjectInterface = NSXPCInterface(with: CouchWhipAgentProtocol.self)
        connection.resume()
        defer { connection.invalidate() }

        let provider = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler {
            XCTFail($0.localizedDescription)
            completed.fulfill()
        } as? CouchWhipAgentProtocol)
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
