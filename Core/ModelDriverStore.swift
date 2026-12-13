import Foundation
import Security

/// The panel imports signed model-driver bundles into the shared container. Agent reads the
/// same directory and loads each one with Bundle, so neither process edits the application bundle.
public enum ModelDriverStore {
    public static let hostIdentifier = "xyz.arianet.CouchWhip.Service"

    private static let appGroup = "9SC32G83UR.xyz.arianet.couchwhip"
    private static let installLock = NSLock()

    public static func directory() throws -> URL {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            throw ProviderCatalog.error("CouchWhip cannot open its shared model-driver directory. Verify the App Group entitlement.")
        }
        return root.appendingPathComponent("Model Drivers", isDirectory: true)
    }

    /// Inspects a bundle opened by the panel without adding it to the driver catalog.
    public static func inspect(at url: URL) throws -> ProviderCatalog.Entry {
        guard url.isFileURL, url.pathExtension.lowercased() == "bundle" else {
            throw ProviderCatalog.error("Open a model driver bundle (.bundle).")
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try validatedEntry(at: url, isInstalled: false)
    }

    /// Copies a signed `.bundle` into the shared driver directory after signature and manifest checks.
    @discardableResult
    public static func install(from source: URL) throws -> ProviderCatalog.Entry {
        try installLock.withLock {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            guard source.isFileURL, source.pathExtension.lowercased() == "bundle" else {
                throw ProviderCatalog.error("Select a signed model driver bundle (.bundle).")
            }
            let files = FileManager.default
            let store = try directory()
            try files.createDirectory(at: store, withIntermediateDirectories: true)
            let staging = store.appendingPathComponent("." + UUID().uuidString, isDirectory: true)
            let candidate = staging.appendingPathComponent("Driver.bundle", isDirectory: true)
            try files.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: staging) }
            try files.copyItem(at: source, to: candidate)
            let entry = try validatedEntry(at: candidate)
            let hostURL = Bundle.main.bundleIdentifier == hostIdentifier ? Bundle.main.bundleURL :
                Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ServiceAgent.app", isDirectory: true)
            if let host = Bundle(url: hostURL) {
                let catalog = try ProviderCatalog(host: host)
                if catalog.entries.contains(where: {
                    $0.identifier == entry.identifier || ($0.manifest.role == .hidDecoder && entry.manifest.role == .hidDecoder && $0.manifest.device == entry.manifest.device)
                }) {
                    throw ProviderCatalog.error("A bundled or installed driver already claims this bundle identifier or device match.")
                }
            }
            let destination = store.appendingPathComponent(entry.identifier + ".bundle", isDirectory: true)
            guard !files.fileExists(atPath: destination.path) else {
                throw ProviderCatalog.error("The model driver \(entry.identifier) is already imported.")
            }
            try files.moveItem(at: candidate, to: destination)
            do { return try ProviderCatalog.Entry(url: destination, isInstalled: true) }
            catch {
                try? files.removeItem(at: destination)
                throw error
            }
        }
    }

    /// Re-checks an imported bundle immediately before mapping it into the agent.
    public static func validateSignature(of entry: ProviderCatalog.Entry) throws {
        _ = try signedInfo(at: entry.url, identifier: entry.identifier)
    }

    private static func validIdentifier(_ identifier: String) -> Bool {
        identifier.contains(".") && identifier.utf8.count <= 200 && identifier.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 46 || byte == 45
        }
    }

    /// Authenticate the bundle and its sealed Provider.plist before using the manifest.
    static func validatedEntry(at url: URL, isInstalled: Bool = true) throws -> ProviderCatalog.Entry {
        guard try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isRealDirectory else {
            throw ProviderCatalog.error("The selected .bundle must be a model driver bundle.")
        }
        let entry = try ProviderCatalog.Entry(url: url, isInstalled: isInstalled)
        guard let bundle = Bundle(url: url),
              bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "BNDL" else {
            throw ProviderCatalog.error("The selected bundle is not a loadable model driver.")
        }
        guard let principal = bundle.object(forInfoDictionaryKey: "NSPrincipalClass") as? String, !principal.isEmpty else {
            throw ProviderCatalog.error("The model driver bundle is missing NSPrincipalClass.")
        }
        guard let executable = bundle.executableURL,
              let permissions = try FileManager.default.attributesOfItem(atPath: executable.path)[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o111 != 0 else {
            throw ProviderCatalog.error("The model driver bundle is missing its executable or its executable permissions.")
        }
        guard validIdentifier(entry.identifier) else {
            throw ProviderCatalog.error("The model driver has an invalid bundle identifier.")
        }
        switch entry.manifest.role {
        case .hidDecoder:
            guard entry.manifest.device != nil else {
                throw ProviderCatalog.error("The model driver must declare a HID device match in Provider.plist.")
            }
        case .voiceFixture:
            break
        }
        _ = try signedInfo(at: url, identifier: entry.identifier)
        return entry
    }

    private static func signedInfo(at url: URL, identifier: String) throws -> [String: Any] {
        var code: SecStaticCode?
        let creation = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard creation == errSecSuccess, let code else { throw signatureError(creation) }
        var requirement: SecRequirement?
        let requirementStatus = SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement)
        guard requirementStatus == errSecSuccess, let requirement else { throw signatureError(requirementStatus) }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        let validity = SecStaticCodeCheckValidity(code, flags, requirement)
        guard validity == errSecSuccess else { throw signatureError(validity) }
        var signatureInfo: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &signatureInfo)
        guard infoStatus == errSecSuccess else { throw signatureError(infoStatus) }
        guard let info = signatureInfo as? [String: Any],
              info[kSecCodeInfoIdentifier as String] as? String == identifier else {
            throw ProviderCatalog.error("The driver package requires a matching signed identity.")
        }
        return info
    }

    private static func signatureError(_ status: OSStatus) -> NSError {
        let reason = NSError(domain: NSOSStatusErrorDomain, code: Int(status)).localizedDescription
        return ProviderCatalog.error("CouchWhip could not verify the driver's Apple-issued code signature. \(reason)")
    }
}

private extension URLResourceValues {
    var isRealDirectory: Bool { isDirectory == true && isSymbolicLink == false }
}
