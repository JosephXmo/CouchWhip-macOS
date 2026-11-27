import Foundation
import RemoConCore
import ServiceManagement

enum AgentRegistration {
    static let service = SMAppService.agent(plistName: AgentEndpoint.plistName)

    static var isBundled: Bool {
        let plist = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent(AgentEndpoint.plistName)
        return FileManager.default.fileExists(atPath: plist.path)
    }
}
