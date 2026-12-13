import AppKit
import XCTest
@testable import CouchWhip

final class ModelDriverOpenPanelTests: XCTestCase {
    func testPanelAcceptsBundlePackageAndRejectsPlainFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cw-open-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("DeskDriver.bundle")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundlePackageType": "BNDL", "CFBundleIdentifier": "test.desk.driver"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let note = root.appendingPathComponent("notes.txt")
        try Data("no".utf8).write(to: note)

        let panel = NSOpenPanel()
        ModelDriverOpenPanel.configure(panel)
        XCTAssertFalse(panel.treatsFilePackagesAsDirectories)
        XCTAssertTrue(panel.canChooseDirectories)
        XCTAssertTrue(panel.canChooseFiles)
        XCTAssertTrue(panel.allowedContentTypes.isEmpty)

        let delegate = ModelDriverOpenDelegate()
        XCTAssertTrue(delegate.panel(panel, shouldEnable: bundle))
        XCTAssertTrue(delegate.panel(panel, shouldEnable: root))
        XCTAssertFalse(delegate.panel(panel, shouldEnable: note))
        XCTAssertNoThrow(try delegate.panel(panel, validate: bundle))
        XCTAssertThrowsError(try delegate.panel(panel, validate: root))
        XCTAssertThrowsError(try delegate.panel(panel, validate: note))
    }
}
