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
            let contents = host.appendingPathComponent("Contents/Extensions/\(name).appex/Contents")
            try write(["CFBundleIdentifier": "test.\(name)", "CFBundlePackageType": "XPC!"],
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
        let broken = host.appendingPathComponent("Contents/Extensions/Broken.appex/Contents/Resources/Provider.plist")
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

    func testObservationRetainsUnderlyingStageAndPointEvidence() throws {
        let host = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).app")
        defer { try? FileManager.default.removeItem(at: host) }
        let ext = host.appendingPathComponent("Contents/Extensions")
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        let point = "test.host.remote-provider"
        let diag = ProviderDiagnostics(host: host, point: point, provider: "test.host.rc003")
        let denied = NSError(domain: "test.extensionkit", code: 16, userInfo: [
            NSLocalizedDescriptionKey: "Host is not entitled observe"
        ])
        let wrapped = NSError(domain: "test.wrapper", code: 5, userInfo: [NSUnderlyingErrorKey: denied])
        let missing = diag.observation(wrapped).localizedDescription
        for fragment in ["denied this host", "no readable .appexpt", host.path, point, "test.host.rc003",
                         "test.wrapper (5)", "test.extensionkit (16)"] { XCTAssertTrue(missing.contains(fragment), missing) }
        let definition: [String: Any] = ["EXVersion": 2, point: ["EXExtensionPointName": "remote-provider"]]
        try PropertyListSerialization.data(fromPropertyList: definition, format: .xml, options: 0)
            .write(to: ext.appendingPathComponent("ServiceAgent.appexpt"))
        XCTAssertTrue(diag.observation(denied).localizedDescription.contains("host declares this point"))
        let unregistered = diag.observation(NSError(domain: NSOSStatusErrorDomain, code: -10814))
        XCTAssertFalse(unregistered.localizedDescription.contains("denied this host"))
        let indexed = diag.indexed(enabled: 0, disabled: 1, unapproved: 2, registration: 0, indexer: "exit 0")
        XCTAssertTrue(indexed.localizedDescription.contains("1 disabled, 2 awaiting approval"))
    }
}
