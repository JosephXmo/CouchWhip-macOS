import Foundation

public struct ProviderCatalog {
    public struct Entry {
        public let url: URL
        public let identifier: String
        public let manifest: ProviderManifest
    }

    public let entries: [Entry]

    public init(host: Bundle = .main) throws {
        // Scope(.application) admits providers bundled inside this host.
        let directory = host.bundleURL.appendingPathComponent("Contents/Extensions")
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        entries = try urls.filter { $0.pathExtension == "appex" }.sorted { $0.path < $1.path }.compactMap { url in
            guard let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier,
                  let file = bundle.url(forResource: "Provider", withExtension: "plist") else { return nil }
            guard let manifest = try? PropertyListDecoder().decode(ProviderManifest.self, from: Data(contentsOf: file)),
                  manifest.version == 1 else { return nil }
            return Entry(url: url, identifier: identifier, manifest: manifest)
        }
    }

    public func select(_ role: ProviderManifest.Role, device: HIDDeviceIdentity? = nil) throws -> Entry {
        let matches = entries.filter { $0.manifest.role == role && $0.manifest.device == device }
        guard let only = matches.first else {
            throw NSError(domain: "RemoCon.ProviderSelection", code: 1, userInfo: [NSLocalizedDescriptionKey: "No bundled \(role.rawValue) matches the requested source."])
        }
        guard matches.count == 1 else {
            throw NSError(domain: "RemoCon.ProviderSelection", code: 1, userInfo: [NSLocalizedDescriptionKey: "Multiple providers match: \(matches.map(\.identifier).joined(separator: ", "))."])
        }
        return only
    }
}
