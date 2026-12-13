import Core
import Foundation
import XCTest

final class ModelDriverLifecycleTests: XCTestCase {
    private func agentBundle() throws -> Bundle {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ServiceAgent.app")
        return try XCTUnwrap(Bundle(url: url), "ServiceAgent is missing from \(url.path)")
    }

    private func builtDriver(_ name: String) throws -> ProviderCatalog.Entry {
        let url = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("\(name).bundle")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Build \(name).bundle beside CouchWhip.app. It is an imported plugin, not part of ServiceAgent.")
        return try ProviderCatalog.Entry(url: url, isInstalled: false)
    }

    func testDiscoverLoadUseUnloadAndReloadDrivers() throws {
        let host = try agentBundle()
        let embedded = host.bundleURL.appendingPathComponent("Contents/Extensions")
        XCTAssertFalse(FileManager.default.fileExists(atPath: embedded.appendingPathComponent("RC003Remote.bundle").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: embedded.appendingPathComponent("DummyRemote.bundle").path))
        let decoder = try builtDriver("RC003Remote")
        let fixture = try builtDriver("DummyRemote")
        XCTAssertEqual(decoder.identifier, "xyz.arianet.CouchWhip.Service.RC003Remote")
        XCTAssertEqual(fixture.identifier, "xyz.arianet.CouchWhip.Service.DummyRemote")

        try useHID(decoder)
        XCTAssertEqual(ModelDriverRuntime.activeLoads(of: decoder), 0)
        try useHID(decoder)

        try useFixture(fixture)
        XCTAssertEqual(ModelDriverRuntime.activeLoads(of: fixture), 0)

        let first = try ModelDriverRuntime.load(decoder)
        let second = try ModelDriverRuntime.load(decoder)
        XCTAssertEqual(ModelDriverRuntime.activeLoads(of: decoder), 2)
        XCTAssertFalse(ModelDriverRuntime.unload(decoder))
        XCTAssertEqual(ModelDriverRuntime.activeLoads(of: decoder), 1)
        var version = 0
        (first as? HIDRemoteDecoderProtocol)?.describe { version = $0; _ = $1 }
        XCTAssertEqual(version, 1)
        _ = second
        XCTAssertEqual(ModelDriverRuntime.activeLoads(of: decoder), 1)
        _ = ModelDriverRuntime.unload(decoder)
        XCTAssertEqual(ModelDriverRuntime.activeLoads(of: decoder), 0)
    }

    func testActorIsolatedDecoderRepliesWithoutTimingOut() async throws {
        let version = try await ActorDecoderProbe().describe()
        XCTAssertEqual(version, 1)
    }

    private func useHID(_ entry: ProviderCatalog.Entry) throws {
        var driver: NSObject? = try ModelDriverRuntime.load(entry)
        XCTAssertEqual(ModelDriverRuntime.activeLoads(of: entry), 1)
        let decoder = try XCTUnwrap(driver as? HIDRemoteDecoderProtocol)
        var version = 0
        var data = Data()
        decoder.describe { version = $0; data = $1 }
        XCTAssertEqual(version, 1)
        let descriptor = try JSONDecoder().decode(ProviderDescriptor.self, from: data)
        XCTAssertEqual(descriptor.model, "RC003")
        let payload: Data = try ModelDriverRuntime.answer { receive in
            decoder.decode(reportID: 1, bytes: Data([0x01, 0x28, 0x00, 0x00, 0x00, 0x00, 0x00])) { bytes, error in
                if let bytes, error == nil { receive(.success(bytes)) }
                else { receive(.failure(CocoaError(.coderInvalidValue))) }
            }
        }
        let events = try JSONDecoder().decode([RemoteInput].self, from: payload)
        XCTAssertEqual(events, [.button(.select, pressed: true)])
        driver = nil
        _ = ModelDriverRuntime.unload(entry)
    }

    private func useFixture(_ entry: ProviderCatalog.Entry) throws {
        var driver: NSObject? = try ModelDriverRuntime.load(entry)
        let fixture = try XCTUnwrap(driver as? RemoteProviderProtocol)
        let described: (Int, Data) = try ModelDriverRuntime.answer { receive in
            fixture.describe { receive(.success(($0, $1))) }
        }
        XCTAssertEqual(described.0, ProviderContract.version)
        let descriptor = try JSONDecoder().decode(ProviderDescriptor.self, from: described.1)
        XCTAssertEqual(descriptor.model, "Dummy Remote")
        let session = UUID().uuidString
        let payload: Data = try ModelDriverRuntime.answer { receive in
            fixture.readInput(session: session) { bytes, error in
                if let bytes, error == nil { receive(.success(bytes)) }
                else { receive(.failure(CocoaError(.coderInvalidValue))) }
            }
        }
        let batch = try JSONDecoder().decode(RemoteInputBatch.self, from: payload)
        XCTAssertEqual(batch.session, session)
        XCTAssertEqual(batch.processID, getpid())
        XCTAssertFalse(batch.events.isEmpty)
        driver = nil
        _ = ModelDriverRuntime.unload(entry)
    }
}

private actor ActorDecoderProbe {
    func describe() throws -> Int {
        let url = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("RC003Remote.bundle")
        let entry = try ProviderCatalog.Entry(url: url, isInstalled: false)
        let driver = try ModelDriverRuntime.load(entry)
        defer { _ = ModelDriverRuntime.unload(entry) }
        let decoder = try XCTUnwrap(driver as? HIDRemoteDecoderProtocol)
        return try ModelDriverRuntime.answer { receive in
            decoder.describe { version, _ in receive(.success(version)) }
        }
    }
}
