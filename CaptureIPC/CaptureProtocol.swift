import Foundation

enum CaptureEndpoint {
    static let mach = "9SC32G83UR.xyz.arianet.remocon.capture"
    static let helperRequirement = "anchor apple generic and identifier \"xyz.arianet.RemoCon.Capture\" and certificate leaf[subject.OU] = \"9SC32G83UR\""
    static let agentRequirement = "anchor apple generic and identifier \"xyz.arianet.RemoCon-macOS.Daemon\" and certificate leaf[subject.OU] = \"9SC32G83UR\""
}

// One connection owns one exclusive session. Read returns complete seven-byte RC003 key reports.
@objc(RemoConCaptureProtocol)
protocol CaptureProtocol {
    func acquire(reply: @escaping (String?) -> Void)
    func readReports(reply: @escaping (Data?, String?) -> Void)
    func relinquish(reply: @escaping () -> Void)
}
