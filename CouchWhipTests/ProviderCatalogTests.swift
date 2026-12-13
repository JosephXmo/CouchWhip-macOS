import Core
import Foundation
import XCTest

final class ProviderCatalogTests: XCTestCase {
    func testSelectsByHardwareAndRejectsAmbiguity() throws {
        let host = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).app")
        defer { try? FileManager.default.removeItem(at: host) }
        func write(_ plist: [String: Any], _ path: URL) throws {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: path)
        }
        try write(["CFBundleIdentifier": "test.host", "CFBundlePackageType": "APPL"],
                  host.appendingPathComponent("Contents/Info.plist"))
        func add(_ name: String, _ product: Int) throws {
            let contents = host.appendingPathComponent("Contents/Extensions/\(name).bundle/Contents")
            try write(["CFBundleIdentifier": "test.\(name)", "CFBundlePackageType": "BNDL", "NSPrincipalClass": name],
                      contents.appendingPathComponent("Info.plist"))
            try write(["version": 1, "role": "hidDecoder",
                       "device": ["vendorID": 42, "productID": product, "transport": "test bus"]],
                      contents.appendingPathComponent("Resources/Provider.plist"))
        }
        let bundle = try XCTUnwrap(Bundle(url: host))
        let device = HIDDeviceIdentity(vendorID: 42, productID: 19, transport: "test bus")
        XCTAssertThrowsError(try ProviderCatalog(host: bundle).select(.hidDecoder, device: device)) {
            XCTAssertTrue($0.localizedDescription.contains("No bundled hidDecoder matches"))
            XCTAssertTrue($0.localizedDescription.contains("Contents/Extensions"))
        }
        try add("Broken", 19)
        let broken = host.appendingPathComponent("Contents/Extensions/Broken.bundle/Contents/Resources/Provider.plist")
        try write(["version": 1], broken)
        XCTAssertThrowsError(try ProviderCatalog(host: bundle).select(.hidDecoder, device: device)) {
            XCTAssertTrue($0.localizedDescription.contains("test.Broken (invalid Provider.plist"))
        }
        try add("Unrelated", 5)
        XCTAssertThrowsError(try ProviderCatalog(host: bundle).select(.hidDecoder, device: device)) {
            XCTAssertTrue($0.localizedDescription.contains("No bundled hidDecoder matches the requested source."))
            XCTAssertTrue($0.localizedDescription.contains("Contents/Extensions"))
        }
        try add("AnotherModel", 19)
        XCTAssertEqual(try ProviderCatalog(host: bundle).select(.hidDecoder, device: device).identifier, "test.AnotherModel")
        try add("ConflictingModel", 19)
        XCTAssertThrowsError(try ProviderCatalog(host: bundle).select(.hidDecoder, device: device)) {
            XCTAssertEqual($0.localizedDescription, "Multiple providers match: test.AnotherModel, test.ConflictingModel.")
        }
    }

    func testLoadFailureRetainsUnderlyingCause() throws {
        let host = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).app")
        defer { try? FileManager.default.removeItem(at: host) }
        let driver = host.appendingPathComponent("Contents/Extensions/RC003.bundle")
        let denied = NSError(domain: "test.bundle", code: 16, userInfo: [
            NSLocalizedDescriptionKey: "The bundle executable is missing"
        ])
        let wrapped = NSError(domain: "test.wrapper", code: 5, userInfo: [NSUnderlyingErrorKey: denied])
        let diag = ProviderDiagnostics(host: host, driver: driver, provider: "test.host.rc003")
        let missing = diag.failure("Could not load the model driver bundle.", cause: wrapped).localizedDescription
        for fragment in ["Could not load the model driver bundle", host.path, driver.path, "test.host.rc003",
                         "test.wrapper (5)", "test.bundle (16)"] { XCTAssertTrue(missing.contains(fragment), missing) }
    }
}
