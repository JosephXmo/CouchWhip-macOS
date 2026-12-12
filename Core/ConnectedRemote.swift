import Foundation

/// A connected Bluetooth HID service and the state of its CouchWhip capture lease.
public struct ConnectedRemote: Codable, Equatable, Identifiable, Sendable {
    public enum CaptureState: String, Codable, Sendable {
        case unavailable, available, starting, active, stopping, failed
    }

    public let id: UInt64
    public let deviceID: String
    public let name: String?
    public let identity: HIDDeviceIdentity?
    public let driverID: String?
    public let captureState: CaptureState
    public let detail: String?
    public let bluetoothAddress: String?

    public init(id: UInt64, deviceID: String, name: String?, identity: HIDDeviceIdentity?,
                driverID: String?, captureState: CaptureState, detail: String?, bluetoothAddress: String?) {
        self.id = id
        self.deviceID = deviceID
        self.name = name
        self.identity = identity
        self.driverID = driverID
        self.captureState = captureState
        self.detail = detail
        self.bluetoothAddress = bluetoothAddress
    }
}
