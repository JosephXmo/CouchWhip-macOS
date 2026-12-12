import Foundation
import CoreServices
import Security

/// The panel imports signed model drivers into the shared container. Agent reads the
/// same directory, so neither process needs to modify the application bundle.
public enum ModelDriverStore {
    public static let hostIdentifier = "xyz.arianet.CouchWhip.Service"
    public static let extensionPointIdentifier = hostIdentifier + ".remote-provider"

    private static let appGroup = "9SC32G83UR.xyz.arianet.couchwhip"
    private static let installLock = NSLock()

    public static func directory() throws -> URL {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            throw ProviderCatalog.error("CouchWhip cannot open its shared model-driver directory. Verify the App Group entitlement.")
        }
        return root.appendingPathComponent("Model Drivers", isDirectory: true)
    }

    /// Inspects a file opened by the panel without adding it to the driver catalog.
    public static func inspectExtension(at url: URL) throws -> ProviderCatalog.Entry {
        guard url.isFileURL, url.pathExtension.lowercased() == "appex" else {
            throw ProviderCatalog.error("Open a model driver with the .appex extension.")
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try validatedEntry(at: url, isInstalled: false)
    }

    /// Copies the selected driver package for matching and code-signing checks.
    /// ExtensionKit observes the original driver app registered with macOS.
    @discardableResult
    public static func install(from source: URL) throws -> ProviderCatalog.Entry {
        try installLock.withLock {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            guard source.isFileURL, source.pathExtension.lowercased() == "app" else {
                throw ProviderCatalog.error("Select the signed model driver app that contains the ExtensionKit extension.")
            }
            let files = FileManager.default
            let store = try directory()
            try files.createDirectory(at: store, withIntermediateDirectories: true)
            let staging = store.appendingPathComponent("." + UUID().uuidString, isDirectory: true)
            let candidate = staging.appendingPathComponent("Driver.app", isDirectory: true)
            try files.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: staging) }
            try files.copyItem(at: source, to: candidate)
            guard try candidate.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isRealDirectory,
                  let carrier = Bundle(url: candidate),
                  carrier.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL",
                  let identifier = carrier.bundleIdentifier, validIdentifier(identifier) else {
                throw ProviderCatalog.error("The selected item must be a valid model driver app.")
            }
            _ = try signedInfo(at: candidate, identifier: identifier)
            let drivers = try driverURLs(in: candidate).filter {
                let attributes = Bundle(url: $0)?.object(forInfoDictionaryKey: "EXAppExtensionAttributes") as? [String: Any]
                return attributes?["EXExtensionPointIdentifier"] as? String == extensionPointIdentifier
            }
            guard drivers.count == 1, let driver = drivers.first else {
                throw ProviderCatalog.error("The app must contain one CouchWhip model driver for \(extensionPointIdentifier).")
            }
            let entry = try validatedEntry(at: driver)
            let hostURL = Bundle.main.bundleIdentifier == hostIdentifier ? Bundle.main.bundleURL :
                Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ServiceAgent.app", isDirectory: true)
            if let host = Bundle(url: hostURL) {
                let catalog = try ProviderCatalog(host: host)
                if catalog.entries.contains(where: {
                    $0.identifier == entry.identifier || ($0.manifest.role == .hidDecoder && $0.manifest.device == entry.manifest.device)
                }) {
                    throw ProviderCatalog.error("A bundled or installed driver already claims this bundle identifier or device match.")
                }
            }
            let relative = driver.pathComponents.suffix(3).joined(separator: "/")
            // Sandboxed callers can receive -10819 even for packages macOS has
            // indexed. The Agent observes and reports actual ExtensionKit state.
            _ = LSRegisterURL(source as CFURL, true)
            let destination = store.appendingPathComponent(identifier + ".app", isDirectory: true)
            guard !files.fileExists(atPath: destination.path) else {
                throw ProviderCatalog.error("The model driver app \(identifier) is already imported.")
            }
            try files.moveItem(at: candidate, to: destination)
            do {
                let installed = destination.appendingPathComponent(relative, isDirectory: true)
                return try ProviderCatalog.Entry(url: installed, isInstalled: true)
            } catch {
                try? files.removeItem(at: destination)
                throw error
            }
        }
    }

    static func driverURLs(in carrier: URL) throws -> [URL] {
        try ["Contents/Extensions", "Contents/PlugIns"].flatMap {
            try ProviderCatalog.driverURLs(in: carrier.appendingPathComponent($0, isDirectory: true))
        }
    }

    private static func validIdentifier(_ identifier: String) -> Bool {
        identifier.contains(".") && identifier.utf8.count <= 200 && identifier.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 46 || byte == 45
        }
    }

    /// Authenticate the copied code and its sealed Provider.plist before using the manifest.
    static func validatedEntry(at url: URL, isInstalled: Bool = true) throws -> ProviderCatalog.Entry {
        guard try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isRealDirectory else {
            throw ProviderCatalog.error("The selected .appex must be a model driver bundle.")
        }
        let entry = try ProviderCatalog.Entry(url: url, isInstalled: isInstalled)
        guard let bundle = Bundle(url: url),
              bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "XPC!" else {
            throw ProviderCatalog.error("The selected bundle is not an ExtensionKit extension.")
        }
        guard let executable = bundle.executableURL,
              let permissions = try FileManager.default.attributesOfItem(atPath: executable.path)[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o111 != 0 else {
            throw ProviderCatalog.error("The extension bundle is missing its executable or its executable permissions.")
        }
        guard validIdentifier(entry.identifier) else {
            throw ProviderCatalog.error("The extension has an invalid bundle identifier.")
        }
        guard entry.manifest.role == .hidDecoder, entry.manifest.device != nil else {
            throw ProviderCatalog.error("The extension must declare a HID device match in Provider.plist.")
        }
        let attributes = bundle.object(forInfoDictionaryKey: "EXAppExtensionAttributes") as? [String: Any]
        guard attributes?["EXExtensionPointIdentifier"] as? String == extensionPointIdentifier else {
            throw ProviderCatalog.error("The driver targets a different ExtensionKit extension point. Expected \(extensionPointIdentifier).")
        }
        let info = try signedInfo(at: url, identifier: entry.identifier)
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        guard entitlements?["com.apple.security.app-sandbox"] as? Bool == true else {
            throw ProviderCatalog.error("The model driver requires the App Sandbox entitlement.")
        }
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
