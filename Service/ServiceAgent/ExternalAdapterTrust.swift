import CryptoKit
import Darwin
import Foundation

enum ExternalAdapterTrust {
    static func validID(_ id: String) -> Bool {
        let alphabet = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return (1...128).contains(id.utf8.count) && id.unicodeScalars.allSatisfy(alphabet.contains)
    }

    // Bind persisted mappings to one enrollment, even across an interrupted revoke.
    static func identity(id: String, key: Data) -> String {
        let generation = Data(SHA256.hash(data: key)).base64EncodedString()
        return "external:\(id)#\(generation)"
    }

    static func randomBytes() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    static func canonicalBytes(_ string: String?) -> Data? {
        guard let string, let bytes = Data(base64Encoded: string), bytes.count == 32,
              bytes.base64EncodedString() == string else { return nil }
        return bytes
    }

    static func transcript(role: String, id: String, client: String, server: String) -> Data {
        Data("CW-adapter-v1\n\(role)\n\(id)\n\(client)\n\(server)".utf8)
    }

    static func proof(key: Data, message: Data) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))).base64EncodedString()
    }

    static func verify(_ proof: String?, key: Data, message: Data) -> Bool {
        guard let digest = canonicalBytes(proof) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(digest, authenticating: message, using: SymmetricKey(data: key))
    }
}

/// Local to the logged-in user's sandbox. Replacing the file commits the complete set of enrollments.
struct AdapterCredentials {
    let directory: URL
    private var file: URL { directory.appendingPathComponent("credentials.json") }

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CW/AdapterTrust", isDirectory: true)) {
        self.directory = directory
    }

    func read() throws -> [String: Data] {
        do {
            let entries = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: file))
            guard entries.allSatisfy({ ExternalAdapterTrust.validID($0.key) && $0.value.count == 32 }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return entries
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
    }

    func write(_ entries: [String: Data]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let bytes = try JSONEncoder().encode(entries)
        var template = Array(directory.appendingPathComponent(".trust.XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw ExternalAdapterListener.posixError() }
        let temporary = String(cString: template)
        defer { unlink(temporary) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: bytes)
        try handle.close()
        guard rename(temporary, file.path) == 0 else { throw ExternalAdapterListener.posixError() }
    }

    func remove() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }
}
