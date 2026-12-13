import Foundation

public struct HIDDeviceIdentity: Codable, Equatable, Sendable {
    public let vendorID: UInt16
    public let productID: UInt16
    public let transport: String

    public init(vendorID: UInt16, productID: UInt16, transport: String) {
        self.vendorID = vendorID
        self.productID = productID
        self.transport = transport
    }
}

/// Each model-driver bundle supplies a Provider.plist. Matching needs no loaded driver image.
public struct ProviderManifest: Decodable {
    public enum Role: String, Decodable { case hidDecoder, voiceFixture }
    public let version: Int
    public let role: Role
    public let device: HIDDeviceIdentity?
    public let legacyReplayArgument: String?
}
