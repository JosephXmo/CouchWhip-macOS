import RemoConCore
import ServiceManagement
import SwiftUI

struct ContentView: View {
    @State private var status = SMAppService.Status.notRegistered
    @State private var details = ""
    @State private var isRequestPending = false
    @Environment(\.scenePhase) private var scenePhase

    private let agent = AgentRegistration.service

    var body: some View {
        Form {
            LabeledContent("Background service", value: statusText)
            HStack {
                switch status {
                case .notRegistered, .notFound:
                    if AgentRegistration.isBundled {
                        Button("Enable") { updateRegistration(enable: true) }
                    }
                case .enabled:
                    Button("Disable") { updateRegistration(enable: false) }
                        .disabled(isRequestPending)
                    Button("Run simulation") { requestTest(dummy: false) }
                        .disabled(isRequestPending)
                    Button("Test Dummy Remote") { requestTest(dummy: true) }
                        .disabled(isRequestPending)
                case .requiresApproval:
                    Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    Button("Disable") { updateRegistration(enable: false) }
                default:
                    EmptyView()
                }
            }
            ExclusiveControl(agentEnabled: status == .enabled)
            if !details.isEmpty {
                Text(details)
                    .textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 420, minHeight: 320)
        .onAppear { status = agent.status }
        .onChange(of: scenePhase) {
            if scenePhase == .active { status = agent.status }
        }
    }

    private var statusText: String {
        switch status {
        case .notRegistered: "Disabled"
        case .enabled: "Enabled"
        case .requiresApproval: "Waiting for approval"
        case .notFound: AgentRegistration.isBundled ? "Disabled" : "Launch agent missing"
        @unknown default: "Unknown"
        }
    }

    private func updateRegistration(enable: Bool) {
        details = ""
        do {
            if enable {
                try agent.register()
            } else {
                try agent.unregister()
            }
        } catch {
            details = error.localizedDescription
        }
        status = agent.status
    }

    private func requestTest(dummy: Bool) {
        isRequestPending = true
        details = ""
        let connection = NSXPCConnection(machServiceName: AgentEndpoint.machServiceName)
        connection.setCodeSigningRequirement(AgentEndpoint.agentRequirement)
        connection.remoteObjectInterface = NSXPCInterface(with: RemoConAgentProtocol.self)
        connection.resume()

        let finish: @Sendable (String) -> Void = { message in
            connection.invalidate()
            DispatchQueue.main.async {
                details = message
                isRequestPending = false
                status = agent.status
            }
        }

        guard let proxy = connection.remoteObjectProxyWithErrorHandler({
            finish($0.localizedDescription)
        }) as? RemoConAgentProtocol else {
            finish("The background service interface is unavailable.")
            return
        }
        proxy.status { version, pid in
            guard version == AgentEndpoint.protocolVersion || version == 2 || (!dummy && version == 1) else {
                finish("The background service uses an incompatible protocol version.")
                return
            }
            if dummy {
                proxy.testDummyRemote { result, error in
                    finish(error ?? result ?? "Empty reply from the background service.")
                }
                return
            }
            proxy.runSimulation { downs, ups, samples, error in
                finish(error ?? "Process \(pid)  •  Key down \(downs)  •  Key up \(ups)  •  PCM samples \(samples)")
            }
        }
    }
}
