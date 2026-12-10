import Foundation

enum CaptureEndpoint {
    static let mach = "9SC32G83UR.xyz.arianet.remocon.capture"
    static let helperRequirement = "anchor apple generic and identifier \"xyz.arianet.RemoCon.Capture\" and certificate leaf[subject.OU] = \"9SC32G83UR\""
    static let agentRequirement = "anchor apple generic and identifier \"xyz.arianet.RemoCon-macOS.Service\" and certificate leaf[subject.OU] = \"9SC32G83UR\""
}

struct CapturedHIDDevice: Codable {
    let vendorID: UInt16
    let productID: UInt16
    let transport: String
    var deviceID: String
    let name: String?
    var registryID: UInt64?
    var serialNumber: String?
}

// One connection owns one exclusive session. Each read returns an ordered HIDReportBatch.
@objc(RemoConCaptureProtocol)
protocol CaptureProtocol {
    func checkInputAccess(reply: @escaping (Bool, String?) -> Void)
    func acquireDevice(reply: @escaping (Int, Int, String, String?) -> Void)
    func connectedDevices(reply: @escaping (Data?, String?) -> Void)
    func acquireDevice(at registryID: UInt64, reply: @escaping (Data?, String?) -> Void)
    func acquireDeviceInfo(reply: @escaping (Data?, String?) -> Void)
    func readReportBatch(reply: @escaping (Data?, String?) -> Void)
    func relinquish(reply: @escaping () -> Void)
}
