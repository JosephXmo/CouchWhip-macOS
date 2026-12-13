import Foundation

enum CaptureEndpoint {
    static let plistName = "xyz.arianet.CouchWhip.capture.plist"
    static let mach = "9SC32G83UR.xyz.arianet.couchwhip.capture"
    static let helperRequirement = "anchor apple generic and identifier \"xyz.arianet.CouchWhip.Capture\" and certificate leaf[subject.OU] = \"9SC32G83UR\""
    static let agentRequirement = "anchor apple generic and identifier \"xyz.arianet.CouchWhip.Service\" and certificate leaf[subject.OU] = \"9SC32G83UR\""
}

nonisolated struct CapturedHIDDevice: Codable, Sendable {
    let vendorID: UInt16?
    let productID: UInt16?
    let transport: String
    var deviceID: String
    let name: String?
    var registryID: UInt64?
    var serialNumber: String?
    var bluetoothAddress: String?
}

// One connection owns one exclusive session. Each read returns an ordered HIDReportBatch.
@objc(CouchWhipCaptureProtocol)
protocol CaptureProtocol {
    func checkInputAccess(reply: @escaping (Bool, String?) -> Void)
    func acquireDevice(reply: @escaping (Int, Int, String, String?) -> Void)
    func connectedDevices(reply: @escaping (Data?, String?) -> Void)
    func acquireDevice(at registryID: UInt64, reply: @escaping (Data?, String?) -> Void)
    func acquireSupportedDevice(at registryID: UInt64, vendorID: Int, productID: Int, transport: String,
                                reply: @escaping (Data?, String?) -> Void)
    func acquireDeviceInfo(reply: @escaping (Data?, String?) -> Void)
    func readReportBatch(reply: @escaping (Data?, String?) -> Void)
    func relinquish(reply: @escaping () -> Void)
}
