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
    let deviceID: String
    let name: String?
}

// One connection owns one exclusive session. Each read returns an ordered HIDReportBatch.
@objc(RemoConCaptureProtocol)
protocol CaptureProtocol {
    func checkInputAccess(reply: @escaping (Bool, String?) -> Void)
    func acquireDevice(reply: @escaping (Int, Int, String, String?) -> Void)
    func acquireDeviceInfo(reply: @escaping (Data?, String?) -> Void)
    func readReportBatch(reply: @escaping (Data?, String?) -> Void)
    func relinquish(reply: @escaping () -> Void)
}
