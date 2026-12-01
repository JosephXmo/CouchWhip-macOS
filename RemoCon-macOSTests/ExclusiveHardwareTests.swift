import Foundation
import Core
import ServiceManagement
import XCTest

/// Explicit hardware test. Releases RC003 and removes its temporary Agent registration. The user must enable the system helper first.
final class ExclusiveHardwareTests: XCTestCase {
    func testHelperRejectsPanelIdentity() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOCON_TEST_EXCLUSIVE_HARDWARE"] == "1")
        let job = SMAppService.daemon(plistName: "xyz.arianet.RemoCon.capture.plist")
        try XCTSkipUnless(job.status == .enabled)
        // The test host has the correct team and App identity. Only the Agent is allowed.
        let link = NSXPCConnection(machServiceName: CaptureEndpoint.mach, options: .privileged)
        link.setCodeSigningRequirement(CaptureEndpoint.helperRequirement)
        link.remoteObjectInterface = NSXPCInterface(with: CaptureProtocol.self)
        link.resume()
        defer { link.invalidate() }
        let completed = expectation(description: "Helper refused direct panel connection")
        let helper = try XCTUnwrap(link.remoteObjectProxyWithErrorHandler { error in
            let error = error as NSError
            XCTAssertEqual(error.domain, NSCocoaErrorDomain)
            XCTAssertTrue([4097, 4099].contains(error.code), error.description)
            completed.fulfill()
        } as? CaptureProtocol)
        helper.relinquish {
            XCTFail("Capture helper accepted a direct panel request")
            completed.fulfill()
        }
        wait(for: [completed], timeout: 10)
    }

    func testAcquireReleaseAndReacquire() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOCON_TEST_EXCLUSIVE_HARDWARE"] == "1")
        let agent = SMAppService.agent(plistName: AgentEndpoint.plistName)
        // A background Agent already in use may own an interactive capture.
        try XCTSkipUnless(agent.status == .notRegistered || agent.status == .notFound, "Existing Agent registration")
        try agent.register()
        defer { XCTAssertNoThrow(try agent.unregister()) }
        func connect() -> NSXPCConnection {
            let link = NSXPCConnection(machServiceName: AgentEndpoint.machServiceName)
            link.setCodeSigningRequirement(AgentEndpoint.agentRequirement)
            link.remoteObjectInterface = NSXPCInterface(with: RemoConAgentProtocol.self)
            link.resume()
            return link
        }
        var link = connect()
        defer { link.invalidate() }

        func call<T>(_ send: (RemoConAgentProtocol, @escaping (T) -> Void) -> Void) async throws -> T {
            try await withCheckedThrowingContinuation { continuation in
                guard let proxy = link.remoteObjectProxyWithErrorHandler({
                    continuation.resume(throwing: $0)
                }) as? RemoConAgentProtocol else {
                    continuation.resume(throwing: CocoaError(.xpcConnectionInvalid))
                    return
                }
                send(proxy) { continuation.resume(returning: $0) }
            }
        }
        do {
            var previousPID: Int32?
            for cycle in 0..<3 {
                let _: Bool = try await call { proxy, reply in proxy.startExclusive { reply(true) } }
                let deadline = ContinuousClock.now + .seconds(15)
                var phase = "starting"
                var detail = ""
                while phase == "starting", ContinuousClock.now < deadline {
                    (phase, detail) = try await call { proxy, reply in
                        proxy.exclusiveStatus { reply(($0, $1)) }
                    }
                    if phase == "starting" { try await Task.sleep(for: .milliseconds(100)) }
                }
                if cycle == 0, phase == "active",
                   let button = ProcessInfo.processInfo.environment["REMOCON_TEST_PRESS_BUTTON"] {
                    print("CAPTURE-READY waiting for one \(button) press and release")
                    fflush(stdout)
                    let limit = ContinuousClock.now + .seconds(120)
                    var matched = false
                    while ContinuousClock.now < limit {
                        let snapshot: (String, String) = try await call { proxy, reply in
                            proxy.exclusiveStatus { reply(($0, $1)) }
                        }
                        guard snapshot.0 == "active" else {
                            XCTFail(snapshot.1)
                            break
                        }
                        if snapshot.1 == "2 • \(button) up" {
                            matched = true
                            break
                        }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    XCTAssertTrue(matched, "Missing physical button edges")
                }
                let pid: Int32 = try await call { proxy, reply in proxy.status { _, pid in reply(pid) } }
                print("HARDWARE cycle=\(cycle + 1) agentPID=\(pid) phase=\(phase) detail=\(detail)")
                if cycle == 2 { XCTAssertNotEqual(pid, previousPID) }
                previousPID = pid
                if cycle == 1, phase == "active" {
                    // Remove our test Agent while its lease is live. A fresh Agent must acquire it again.
                    link.invalidate()
                    try await agent.unregister()
                    try agent.register()
                    link = connect()
                    continue
                }
                let _: Bool = try await call { proxy, reply in proxy.stopExclusive { reply(true) } }
                XCTAssertEqual(phase, "active", detail)
                guard phase == "active" else { return }
                let stopped: String = try await call { proxy, reply in
                    proxy.exclusiveStatus { phase, _ in reply(phase) }
                }
                XCTAssertEqual(stopped, "idle")
            }
        } catch {
            let _: Bool? = try? await call { proxy, reply in proxy.stopExclusive { reply(true) } }
            throw error
        }
    }
}
