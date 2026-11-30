import Foundation
import RemoConCore
import ServiceManagement
import SwiftUI

struct ExclusiveControl: View {
    let agentEnabled: Bool
    private let helper = SMAppService.daemon(plistName: "xyz.arianet.RemoCon.capture.plist")
    @State private var registration = SMAppService.Status.notRegistered
    @State private var phase = "idle"
    @State private var detail = ""
    @State private var busy = false

    var body: some View {
        Section("RC003 exclusive input") {
            HStack {
                if ["active", "starting", "stopping"].contains(phase) {
                    Button("Release RC003") { perform(.stop) }
                        .disabled(busy || phase == "stopping")
                } else {
                    Button("Capture RC003") { perform(.start) }
                        .disabled(busy || !agentEnabled || registration != .enabled)
                }
            }
            switch registration {
            case .enabled:
                Button("Unregister capture helper") { changeHelper(false) }
                    .disabled(busy || ["active", "starting", "stopping"].contains(phase))
            case .requiresApproval:
                Button("Approve in Login Items") { SMAppService.openSystemSettingsLoginItems() }
                Button("Unregister capture helper") { changeHelper(false) }
            default:
                Button("Register capture helper") { changeHelper(true) }
            }
            Text(agentEnabled ? phase.capitalized : "Enable the background service to capture.")
            if !detail.isEmpty { Text(detail).textSelection(.enabled) }
        }
        .task(id: agentEnabled) {
            while !Task.isCancelled {
                registration = helper.status
                if agentEnabled, registration == .enabled, !busy {
                    do {
                        let result = try await request(.inspect)
                        if !Task.isCancelled && !busy { (phase, detail) = result }
                    } catch {
                        if !Task.isCancelled && !busy { phase = "unavailable"; detail = error.localizedDescription }
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func changeHelper(_ enable: Bool) {
        do {
            if enable { try helper.register() } else { try helper.unregister() }
            detail = ""
        } catch {
            detail = enable && helper.status == .requiresApproval ? "Waiting for administrator approval." : error.localizedDescription
        }
        registration = helper.status
        if !enable { phase = "idle" }
    }

    private enum Action { case inspect, start, stop }
    private func perform(_ action: Action) {
        busy = true
        Task {
            defer { busy = false }
            do { (phase, detail) = try await request(action) }
            catch { detail = error.localizedDescription }
        }
    }

    private func request(_ action: Action) async throws -> (String, String) {
        let link = NSXPCConnection(machServiceName: AgentEndpoint.machServiceName)
        link.setCodeSigningRequirement(AgentEndpoint.agentRequirement)
        link.remoteObjectInterface = NSXPCInterface(with: RemoConAgentProtocol.self)
        link.resume()
        defer { link.invalidate() }
        return try await withCheckedThrowingContinuation { result in
            guard let agent = link.remoteObjectProxyWithErrorHandler({ result.resume(throwing: $0) }) as? RemoConAgentProtocol else {
                result.resume(throwing: CocoaError(.xpcConnectionInvalid))
                return
            }
            agent.status { version, _ in
                guard version == AgentEndpoint.protocolVersion else {
                    result.resume(throwing: CocoaError(.featureUnsupported))
                    return
                }
                let snapshot = { agent.exclusiveStatus { result.resume(returning: ($0, $1)) } }
                switch action {
                case .inspect: snapshot()
                case .start: agent.startExclusive(reply: snapshot)
                case .stop: agent.stopExclusive(reply: snapshot)
                }
            }
        }
    }
}
