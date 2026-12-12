import Foundation
import ServiceManagement

@objc(CouchWhipAgentStatusCommand)
final class AgentStatusCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        switch AgentRegistration.service.status {
        case .notRegistered: "disabled"
        case .enabled: "enabled"
        case .requiresApproval: "requires approval"
        case .notFound: AgentRegistration.isBundled ? "disabled" : "unavailable"
        @unknown default: "unknown"
        }
    }
}
