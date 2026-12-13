import XCTest
@testable import CouchWhip

@MainActor
final class BackgroundAuthorizationTests: XCTestCase {
    func testLoginItemsPromptDoesNotOpenInputMonitoring() {
        let setup = ServiceSetup()
        var opened: [URL] = []
        setup.openSettingsURL = { opened.append($0) }

        setup.presentLoginItemsAuthorization()

        XCTAssertEqual(setup.permissionPrompt, .loginItems)
        XCTAssertEqual(setup.permissionPrompt?.title, "Allow CouchWhip in the Background")
        XCTAssertTrue(setup.permissionPrompt?.explanation.contains("notification") == true)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertFalse(setup.message.contains("Privacy & Security"))
    }

    func testInputMonitoringPromptOpensItsOwnSettingsPage() {
        let setup = ServiceSetup()
        var opened: [URL] = []
        setup.openSettingsURL = { opened.append($0) }

        setup.presentInputMonitoringAuthorization()

        XCTAssertEqual(setup.permissionPrompt, .inputMonitoring)
        XCTAssertEqual(
            opened.map(\.absoluteString),
            ["x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"]
        )
        XCTAssertTrue(setup.message.contains("Input Monitoring"))
        XCTAssertFalse(setup.message.contains("Login Items"))
    }

    func testDaemonRegisterEPERMNamesTheCall() {
        let denied = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM), userInfo: [
            NSLocalizedDescriptionKey: "The operation couldn’t be completed. Operation not permitted"
        ])
        let wrapped = ServiceSetup.registrationFailure(denied)
        XCTAssertTrue(wrapped.localizedDescription.contains("SMAppService.register()"))
        XCTAssertTrue(wrapped.localizedDescription.contains("Operation not permitted"))
        XCTAssertTrue(wrapped.localizedDescription.contains("Trash"))
    }

    func testDaemonReplyTimeoutIsTreatedAsUnreachable() {
        let timeout = NSError(domain: "CouchWhip.ProviderHost", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "The background service did not reply."
        ])
        let legacy = NSError(domain: "CouchWhip.ProviderHost", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Provider timed out."
        ])
        let disconnected = NSError(domain: NSCocoaErrorDomain, code: 4097, userInfo: [
            NSLocalizedDescriptionKey: "Couldn’t communicate with a helper application."
        ])
        let unrelated = NSError(domain: "CouchWhip.Setup", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Background service registration did not complete."
        ])
        XCTAssertTrue(ServiceSetup.daemonIsUnreachable(timeout))
        XCTAssertTrue(ServiceSetup.daemonIsUnreachable(legacy))
        XCTAssertTrue(ServiceSetup.daemonIsUnreachable(disconnected))
        XCTAssertFalse(ServiceSetup.daemonIsUnreachable(unrelated))
    }

    func testUnregisterRemovesAdapterSocketAndLeavesImportedDrivers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cw-unreg-\(UUID().uuidString)", isDirectory: true)
        let socket = root.appendingPathComponent("cw/v1")
        let driver = root.appendingPathComponent("Model Drivers/xyz.arianet.CouchWhip.Service.RC003Remote.bundle/Contents/Info.plist")
        try FileManager.default.createDirectory(at: socket.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: socket)
        try FileManager.default.createDirectory(at: driver.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: driver)
        defer { try? FileManager.default.removeItem(at: root) }

        try ServiceSetup.removeAdapterSocket(in: root)

        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("cw").path))
        XCTAssertEqual(try String(contentsOf: driver, encoding: .utf8), "keep")
    }

    func testDismissingOnePromptDoesNotRequestTheOther() {
        let setup = ServiceSetup()
        var opened: [URL] = []
        setup.openSettingsURL = { opened.append($0) }
        setup.presentLoginItemsAuthorization()
        setup.dismissPermissionPrompt()
        XCTAssertNil(setup.permissionPrompt)
        XCTAssertTrue(opened.isEmpty)

        setup.presentInputMonitoringAuthorization()
        setup.dismissPermissionPrompt()
        XCTAssertNil(setup.permissionPrompt)
        XCTAssertEqual(opened.count, 1)
    }
}
