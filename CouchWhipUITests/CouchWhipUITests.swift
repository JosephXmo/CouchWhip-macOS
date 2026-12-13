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
    func testImportPanelSelectsBundlePackage() throws {
        let app = XCUIApplication()
        app.launch()
        let file = app.menuBars.menuBarItems["File"]
        XCTAssertTrue(file.waitForExistence(timeout: 8))
        file.click()
        file.menuItems["Import Model Driver…"].click()
        let panel = app.dialogs["Import Model Driver"]
        XCTAssertTrue(panel.waitForExistence(timeout: 5))
        let browser = panel.browsers["ColumnView"]
        let desktop = browser.textFields.matching(NSPredicate(format: "value == 'Desktop'")).firstMatch
        if !desktop.waitForExistence(timeout: 2) {
            panel.staticTexts.matching(NSPredicate(format: "value == 'Desktop'")).firstMatch.click()
        } else {
            desktop.click()
        }
        let driver = browser.textFields.matching(NSPredicate(format: "value BEGINSWITH 'DeskDriver'")).firstMatch
        guard driver.waitForExistence(timeout: 3) else {
            panel.buttons["Cancel"].click()
            throw XCTSkip("Desktop has no DeskDriver.bundle fixture to select.")
        }
        driver.click()
        let choose = panel.buttons["Import"]
        XCTAssertTrue(choose.isEnabled, "The .bundle package must be selectable")
        choose.click()
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
        let notice = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'DeskDriver' OR value CONTAINS 'DeskDriver'")).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 8))
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
