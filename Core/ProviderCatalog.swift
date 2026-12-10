import Foundation

public struct ProviderCatalog {
    public struct Entry {
        public let url: URL
        public let identifier: String
        public let manifest: ProviderManifest
    }

    public let entries: [Entry]
    private let directory: URL
    private let invalidCandidates: [String]

    public init(host: Bundle = .main) throws {
        // Scope(.application) admits providers bundled inside this host.
        directory = host.bundleURL.appendingPathComponent("Contents/Extensions")
        var accepted: [Entry] = []
        var invalid: [String] = []
        let urls: [URL]
        do { urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { urls = [] }
        for url in urls.filter({ $0.pathExtension == "appex" }).sorted(by: { $0.path < $1.path }) {
            guard let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier,
                  let file = bundle.url(forResource: "Provider", withExtension: "plist") else {
                invalid.append("\(url.lastPathComponent) (missing identifier or Provider.plist)")
                continue
            }
            do {
                let manifest = try PropertyListDecoder().decode(ProviderManifest.self, from: Data(contentsOf: file))
                guard manifest.version == 1 else {
                    invalid.append("\(identifier) (unsupported manifest version \(manifest.version))")
                    continue
                }
                accepted.append(Entry(url: url, identifier: identifier, manifest: manifest))
            } catch { invalid.append("\(identifier) (invalid Provider.plist: \(error.localizedDescription))") }
        }
        entries = accepted
        invalidCandidates = invalid
    }

    public func select(_ role: ProviderManifest.Role, device: HIDDeviceIdentity? = nil) throws -> Entry {
        let matches = entries.filter { $0.manifest.role == role && $0.manifest.device == device }
        guard let only = matches.first else {
            let hardware = device.map { String(format: " VID %04X, PID %04X (%@).", $0.vendorID, $0.productID, $0.transport) } ?? ""
            let skipped = invalidCandidates.isEmpty ? "" : " Rejected candidates: " + invalidCandidates.joined(separator: ", ") + "."
            throw NSError(domain: "RemoCon.ProviderSelection", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "No bundled \(role.rawValue) matches the requested source.\(hardware) Checked \(directory.path).\(skipped)"
            ])
        }
        guard matches.count == 1 else {
            throw NSError(domain: "RemoCon.ProviderSelection", code: 1, userInfo: [NSLocalizedDescriptionKey: "Multiple providers match: \(matches.map(\.identifier).joined(separator: ", "))."])
        }
        return only
    }
}
