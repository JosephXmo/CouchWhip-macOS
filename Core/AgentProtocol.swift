import Foundation

public enum AgentEndpoint {
    public static let plistName = "xyz.arianet.RemoCon.service.plist"
    public static let machServiceName = "9SC32G83UR.xyz.arianet.remocon.service"
    public static let protocolVersion = 4

    public static let appRequirement = requirement(identifier: "xyz.arianet.RemoCon-macOS")
    public static let agentRequirement = requirement(identifier: "xyz.arianet.RemoCon-macOS.Service")

    private static func requirement(identifier: String) -> String {
        "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"9SC32G83UR\""
    }
}

@objc(RemoConAgentProtocol)
public protocol RemoConAgentProtocol {
    func checkCaptureAccess(reply: @escaping (Bool, NSError?) -> Void)
    func exclusiveStatus(reply: @escaping (String, String) -> Void)
    func startExclusive(reply: @escaping () -> Void)
    func stopExclusive(reply: @escaping () -> Void)
    func status(reply: @escaping (Int, Int32) -> Void)
    func testDummyRemote(reply: @escaping (String?, String?) -> Void)
    func runSimulation(reply: @escaping (Int, Int, Int, String?) -> Void)
}
