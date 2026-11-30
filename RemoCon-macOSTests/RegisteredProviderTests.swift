import Foundation
import RemoConCore
import ServiceManagement
import XCTest

/// Opt in with TEST_RUNNER_REMOCON_TEST_REGISTERED_AGENT=1 when invoking xcodebuild test.
final class RegisteredProviderTests: XCTestCase {
    func testRegisteredAgentReadsDummy() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOCON_TEST_REGISTERED_AGENT"] == "1")
        let agent = SMAppService.agent(plistName: AgentEndpoint.plistName)
        try XCTSkipUnless(agent.status == .notRegistered || agent.status == .notFound,
                          "An existing registration must be preserved.")
        try agent.register()
        defer { XCTAssertNoThrow(try agent.unregister()) }
        XCTAssertEqual(agent.status, .enabled)
        guard agent.status == .enabled else { return }

        let completed = expectation(description: "Signed Agent reads the provider")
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
            provider.testDummyRemote { report, error in
                XCTAssertNil(error)
                XCTAssertTrue(report?.contains("agent \(pid) • extension ") == true, report ?? "")
                XCTAssertTrue(report?.contains("12 button pairs • 1600 PCM samples • touch 3 • IMU 1 • IR 1 • WAV 1600 frames") == true, report ?? "")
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
