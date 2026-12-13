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
