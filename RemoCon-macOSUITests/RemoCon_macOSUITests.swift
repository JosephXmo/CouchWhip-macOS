//
//  RemoCon_macOSUITests.swift
//  RemoCon-macOSUITests
//
//  Created by Joseph Phantom on 27/11/2026.
//

import XCTest

final class RemoCon_macOSUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testControlPanelIsSingleInstance() throws {
        let app = XCUIApplication()
        app.launch()
        let panel = app.windows["CouchWhip"]
        XCTAssertTrue(panel.waitForExistence(timeout: 8))
        app.typeKey("n", modifierFlags: .command)
        app.activate()
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertTrue(panel.exists)
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
