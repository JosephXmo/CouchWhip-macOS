//
//  CouchWhipUITests.swift
//  CouchWhipUITests
//
//  Created by Joseph Phantom on 27/11/2026.
//

import XCTest

final class CouchWhipUITests: XCTestCase {

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testControlPanelIsSingleInstance() throws {
        let app = XCUIApplication()
        app.launch()
        let panel = app.windows["CouchWhip"]
        XCTAssertTrue(panel.waitForExistence(timeout: 8))
        XCTAssertTrue(panel.staticTexts["Bluetooth Devices"].exists)
        XCTAssertFalse(panel.buttons["Register & Enable"].exists)
        XCTAssertFalse(panel.buttons["Launch adapter…"].exists)
        app.typeKey("n", modifierFlags: .command)
        app.activate()
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertTrue(panel.exists)
    }

    @MainActor
    func testManagementAndLoadingCommandsAreInTheMenuBar() {
        let app = XCUIApplication()
        app.launch()
        let appMenu = app.menuBars.menuBarItems["CouchWhip"]
        XCTAssertTrue(appMenu.waitForExistence(timeout: 8))
        appMenu.click()
        XCTAssertTrue(appMenu.menuItems["Audio Driver"].exists)
        XCTAssertTrue(appMenu.menuItems["Background Services"].exists)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])

        let file = app.menuBars.menuBarItems["File"]
        XCTAssertTrue(file.exists)
        file.click()
        let importDriver = file.menuItems["Import Model Driver…"]
        XCTAssertTrue(importDriver.exists)
        XCTAssertTrue(importDriver.isEnabled)
        XCTAssertTrue(file.menuItems["Launch Action Adapter…"].exists)
        importDriver.click()
        let panel = XCUIApplication().dialogs["Import Model Driver"]
        XCTAssertTrue(panel.waitForExistence(timeout: 5))
        panel.buttons["Cancel"].click()
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
