import Darwin
import Foundation
import Security

enum HALEndpoint {
    static let mach = "9SC32G83UR.xyz.arianet.couchwhip.hal"
    static let daemonRequirement = """
        anchor apple generic and identifier "xyz.arianet.CouchWhip.Capture" and certificate leaf[subject.OU] = "9SC32G83UR"
        """
    static let appRequirement = """
        anchor apple generic and identifier "xyz.arianet.CouchWhip" and certificate leaf[subject.OU] = "9SC32G83UR"
        """
}

/// The helper owns every destination path and validates the reconstructed bundle.
@objc(CouchWhipHALControl)
protocol HALControl {
    func installDriver(_ data: Data, reply: @escaping (String?) -> Void)
    func uninstallDriver(reply: @escaping (String?) -> Void)
}

struct HALDriverContents: Codable {
    static let bundleName = "CouchWhipAudio.driver"
    static let payloadLimit = 32 * 1_024 * 1_024

    private static let executable = "Contents/MacOS/CouchWhipAudio"
    private static let infoPlist = "Contents/Info.plist"
    private static let resources = "Contents/_CodeSignature/CodeResources"
    private static let requirement = """
        anchor apple generic and identifier "xyz.arianet.CouchWhip.Audio" and certificate leaf[subject.OU] = "9SC32G83UR"
        """

    let executable: Data
    let infoPlist: Data
    let resources: Data

    static func read(from bundle: URL) throws -> Data {
        try checkSignature(bundle)
        let contents = try HALDriverContents(
            executable: Data(contentsOf: bundle.appending(path: executable)),
            infoPlist: Data(contentsOf: bundle.appending(path: infoPlist)),
            resources: Data(contentsOf: bundle.appending(path: resources))
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(contents)
        guard data.count <= payloadLimit else { throw HALInstallError("The audio driver package exceeds the size limit.") }
        return data
    }

    func write(to bundle: URL) throws {
        let files = FileManager.default
        let directoryPermissions: [FileAttributeKey: Any] = [.posixPermissions: 0o755]
        let directories = [bundle] + ["Contents", "Contents/MacOS", "Contents/_CodeSignature"].map {
            bundle.appending(path: $0)
        }
        for directory in directories {
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: directoryPermissions)
        }
        for (name, data, permissions) in [
            (Self.executable, executable, 0o755),
            (Self.infoPlist, infoPlist, 0o644),
            (Self.resources, resources, 0o644)
        ] {
            let file = bundle.appending(path: name)
            try data.write(to: file, options: .withoutOverwriting)
            try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path)
        }
    }

    static func checkSignature(_ bundle: URL) throws {
        var code: SecStaticCode?
        var constraint: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &constraint) == errSecSuccess,
              let constraint,
              SecStaticCodeCheckValidity(code, flags, constraint) == errSecSuccess else {
            throw HALInstallError("CouchWhip could not verify the signed audio driver at \(bundle.path).")
        }
    }
}

enum DriverQuarantine {
    /// A sandboxed ServiceDaemon stamps this on the installed driver and is not allowed to remove it.
    /// The daemon is unsandboxed so a new install is not stamped; this still clears a stamp left behind.
    static func clear(_ root: URL) throws {
        let name = "com.apple.quarantine"
        var paths = [root.path]
        if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator { paths.append(url.path) }
        }
        for path in paths {
            if removexattr(path, name, XATTR_NOFOLLOW) != 0, errno != ENOATTR {
                throw HALInstallError("Could not remove the sandbox quarantine attribute from \(path). Core Audio will not load the driver.")
            }
        }
    }
}

struct HALInstallError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
