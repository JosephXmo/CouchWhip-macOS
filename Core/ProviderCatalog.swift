import Foundation
import Security

public struct ProviderCatalog {
    public struct Entry {
        public let url: URL
        public let identifier: String
        public let manifest: ProviderManifest
        public let isInstalled: Bool

        init(url: URL, isInstalled: Bool) throws {
            guard let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier,
                  let file = bundle.url(forResource: "Provider", withExtension: "plist") else {
                throw ProviderCatalog.error("Missing bundle identifier or Provider.plist.")
            }
            let manifest: ProviderManifest
            do { manifest = try PropertyListDecoder().decode(ProviderManifest.self, from: Data(contentsOf: file)) }
            catch { throw ProviderCatalog.error("invalid Provider.plist: \(error.localizedDescription)") }
            guard manifest.version == 1 else {
                throw ProviderCatalog.error("Unsupported manifest version \(manifest.version).")
            }
            self.url = url
            self.identifier = identifier
            self.manifest = manifest
            self.isInstalled = isInstalled
        }

        /// Match the connected process to the exact approved build regardless of duplicate registrations.
        public func signingRequirement() throws -> String {
            var signature: SecStaticCode?
            let creation = SecStaticCodeCreateWithPath(url as CFURL, [], &signature)
            guard creation == errSecSuccess, let signature else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(creation))
            }
            var info: CFDictionary?
            let status = SecCodeCopySigningInformation(signature, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
            guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
            guard let hashes = (info as? [String: Any])?[kSecCodeInfoCdHashes as String] as? [Data],
                  !hashes.isEmpty else {
                throw ProviderCatalog.error("This driver has no signed code hash.")
            }
            return hashes.map { hash in
                "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
            }.joined(separator: " or ")
        }
    }

    public let entries: [Entry]
    private let directories: [URL]
    private let invalidCandidates: [String]

    public init(host: Bundle = .main) throws {
        let bundled = host.bundleURL.appendingPathComponent("Contents/Extensions")
        let installed = host.bundleIdentifier == ModelDriverStore.hostIdentifier ? try? ModelDriverStore.directory() : nil
        directories = [bundled] + (installed.map { [$0] } ?? [])
        var accepted: [Entry] = []
        var invalid: [String] = []
        func add(_ urls: [URL], isInstalled: Bool) {
            for url in urls {
                do {
                    let entry = try isInstalled ? ModelDriverStore.validatedEntry(at: url) : Entry(url: url, isInstalled: false)
                    accepted.append(entry)
                } catch { invalid.append("\(Bundle(url: url)?.bundleIdentifier ?? url.lastPathComponent) (\(error.localizedDescription))") }
            }
        }
        add(try Self.driverURLs(in: bundled), isInstalled: false)
        if let installed {
            let carriers = try Self.children(of: installed).filter { $0.pathExtension == "app" }
            for carrier in carriers { add(try ModelDriverStore.driverURLs(in: carrier), isInstalled: true) }
        }
        entries = accepted
        invalidCandidates = invalid
    }

    static func driverURLs(in directory: URL) throws -> [URL] {
        try children(of: directory).filter { $0.pathExtension == "appex" }
    }

    private static func children(of directory: URL) throws -> [URL] {
        let urls: [URL]
        do { urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { urls = [] }
        return urls.sorted { $0.path < $1.path }
    }

    public func select(_ role: ProviderManifest.Role, device: HIDDeviceIdentity? = nil) throws -> Entry {
        let matches = entries.filter { $0.manifest.role == role && $0.manifest.device == device }
        guard let only = matches.first else {
            let hardware = device.map { String(format: " VID %04X, PID %04X (%@).", $0.vendorID, $0.productID, $0.transport) } ?? ""
            let skipped = invalidCandidates.isEmpty ? "" : " Rejected candidates: " + invalidCandidates.joined(separator: ", ") + "."
            let locations = directories.map(\.path).joined(separator: ", ")
            let scope = directories.count == 1 ? "" : " No installed driver matched either."
            throw Self.error("No bundled \(role.rawValue) matches the requested source.\(scope)\(hardware) Checked \(locations).\(skipped)")
        }
        guard matches.count == 1 else {
            throw NSError(domain: "CouchWhip.ProviderSelection", code: 1, userInfo: [NSLocalizedDescriptionKey: "Multiple providers match: \(matches.map(\.identifier).joined(separator: ", "))."])
        }
        return only
    }

    static func error(_ detail: String) -> NSError {
        NSError(domain: "CouchWhip.ProviderSelection", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
    }
}
