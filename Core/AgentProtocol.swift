import Foundation

public enum AgentEndpoint {
    public static let plistName = "xyz.arianet.CouchWhip.service.plist"
    public static let machServiceName = "9SC32G83UR.xyz.arianet.couchwhip.service"
    public static let protocolVersion = 8

    public static let appRequirement = requirement(identifier: "xyz.arianet.CouchWhip")
    public static let agentRequirement = requirement(identifier: "xyz.arianet.CouchWhip.Service")

    private static func requirement(identifier: String) -> String {
        "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"9SC32G83UR\""
    }
}

@objc(CouchWhipAgentProtocol)
public protocol CouchWhipAgentProtocol {
    func primaryRemote(reply: @escaping (String?) -> Void)
    func selectPrimaryRemote(_ deviceID: String?, reply: @escaping () -> Void)
    func checkCaptureAccess(reply: @escaping (Bool, NSError?) -> Void)
    func exclusiveStatus(reply: @escaping (String, String) -> Void)
    func startExclusive(reply: @escaping () -> Void)
    func stopExclusive(reply: @escaping () -> Void)
    func connectedRemotes(reply: @escaping (Data?, String?) -> Void)
    func captureRemote(registryID: UInt64, reply: @escaping (String?) -> Void)
    func releaseRemote(registryID: UInt64, reply: @escaping (String?) -> Void)
    func loadAdapter(bookmark: Data, reply: @escaping (String?) -> Void)
    func unloadAdapter(identity: String, reply: @escaping () -> Void)
    func enrollExternalAdapter(id: String, reply: @escaping (String?, String?, String?) -> Void)
    func revokeExternalAdapter(id: String, reply: @escaping (String?) -> Void)
    /// Deletes pairing credentials the agent wrote in its own container. The socket directory is removed by the panel after bootout.
    func discardServiceFiles(reply: @escaping (String?) -> Void)
    func adapterStatus(reply: @escaping (Data?) -> Void)
    func mapAdapterAction(device: String, button: String, adapter: String?, action: String?, reply: @escaping (String?) -> Void)
    func status(reply: @escaping (Int, Int32) -> Void)
    func testDummyRemote(reply: @escaping (String?, String?) -> Void)
    func runSimulation(reply: @escaping (Int, Int, Int, String?) -> Void)
}
