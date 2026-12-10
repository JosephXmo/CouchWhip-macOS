import Foundation

public struct AdapterAction: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case instant, hold }
    public let id: String
    public let name: String
    public let kind: Kind
    /// A hold whose lifetime follows the microphone stream, including output drain.
    public let microphone: Bool?
}

public struct AdapterManifest: Codable, Sendable {
    public let id: String
    public let name: String
    public let actions: [AdapterAction]
}

public struct AdapterMapping: Codable, Hashable, Sendable {
    /// The user-approved entry. Two adapters may declare the same action ID.
    public let adapter: String
    public let action: String

    public init(adapter: String, action: String) { self.adapter = adapter; self.action = action }
}

public struct ConnectedAdapter: Codable, Identifiable, Sendable {
    public let id: String
    public let manifest: AdapterManifest
    public let detail: String
    public let external: Bool

    public init(id: String, manifest: AdapterManifest, detail: String, external: Bool) {
        self.id = id; self.manifest = manifest; self.detail = detail; self.external = external
    }
}

public struct AdapterStatus: Codable, Sendable {
    public let adapters: [ConnectedAdapter]
    public let detail: String
    public let mappings: [String: [String: AdapterMapping]]
    public let socketPath: String?
    public let registrations: [String]

    public init(adapters: [ConnectedAdapter], detail: String, mappings: [String: [String: AdapterMapping]],
                socketPath: String?, registrations: [String]) {
        self.adapters = adapters; self.detail = detail; self.mappings = mappings
        self.socketPath = socketPath; self.registrations = registrations
    }
}
