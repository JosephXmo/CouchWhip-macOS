import Foundation

/// The version is negotiated before interpreting any provider-specific payload.
@objc(CouchWhipRemoteProvider)
public protocol RemoteProviderProtocol {
    func validateReplay(_ events: Data, reply: @escaping (String?) -> Void)
    func describe(reply: @escaping (Int, Data) -> Void)
    /// One session per connection, one outstanding read at a time. The first read
    /// starts input. Invalidate the connection to cancel, or stop at the final batch.
    func readInput(session: String, reply: @escaping (Data?, String?) -> Void)
}

public enum ProviderContract {
    public static let version = 2
}

public enum RemoteButton: String, Codable, CaseIterable, Hashable, Sendable {
    case up, down, left, right, select, back, home, playPause, volumeUp, volumeDown, mute, voice
    case power, menu, tv
}

public enum RemoteCapability: String, Codable, Hashable, Sendable {
    case buttons, microphone, touchpad, imu, infraredReceive
}

public struct ProviderDescriptor: Codable, Equatable, Sendable {
    public let model: String
    public let buttons: Set<RemoteButton>
    public let capabilities: Set<RemoteCapability>

    public init(model: String, buttons: Set<RemoteButton>, capabilities: Set<RemoteCapability>) {
        self.model = model
        self.buttons = buttons
        self.capabilities = capabilities
    }
}

public enum TouchPhase: String, Codable, Sendable {
    case began, moved, ended, cancelled
}

public struct Vector3: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let z: Double

    public init(_ x: Double, _ y: Double, _ z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }
}

public enum RemoteInput: Codable, Equatable, Sendable {
    case button(RemoteButton, pressed: Bool)
    /// One channel of signed 16-bit samples at 16,000 Hz, in temporal order.
    case microphone(samples: [Int16])
    /// Coordinates range from 0 to 1 with the origin at the upper left.
    case touch(contact: UInt8, phase: TouchPhase, x: Double, y: Double)
    /// Acceleration in m/s² and angular velocity in rad/s in remote-local axes.
    case motion(acceleration: Vector3, angularVelocity: Vector3)
    /// Received IR envelope, alternating mark/space starting with a mark, in µs.
    case infrared(pulsesMicroseconds: [UInt32])
}

public struct RemoteInputBatch: Codable, Sendable {
    public let session: String
    public let isFinal: Bool
    public let processID: Int32
    public let events: [RemoteInput]

    public init(session: String, isFinal: Bool, processID: Int32, events: [RemoteInput]) {
        self.session = session
        self.isFinal = isFinal
        self.processID = processID
        self.events = events
    }
}
