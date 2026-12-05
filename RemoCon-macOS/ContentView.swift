import Core
import ServiceManagement
import SwiftUI

struct ContentView: View {
    @StateObject private var setup = ServiceSetup()
    @State private var status = SMAppService.Status.notRegistered
    @State private var details = ""
    @State private var isRequestPending = false

    private let agent = AgentRegistration.service

    var body: some View {
        Form {
            Section("Background services") {
                if setup.working {
                    ProgressView()
                    Button("Cancel setup") { setup.cancel() }
                } else {
                    if !setup.verified {
                        Button("Register & Enable") { setup.enable() }
                    }
                    if setup.installed {
                        Button("Unregister services") { Task { await setup.unregister() } }
                    }
                }
                if !setup.message.isEmpty { Text(setup.message).textSelection(.enabled) }
            }
            if status == .enabled {
                HStack {
                    Button("Run simulation") { requestTest(dummy: false) }
                    Button("Test Dummy Remote") { requestTest(dummy: true) }
                }.disabled(isRequestPending)
                ExclusiveControl(agentEnabled: status == .enabled, setup: setup)
                RemoteEventPanel()
            }
            if !details.isEmpty {
                Text(details)
                    .textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 420, minHeight: 320)
        .task {
            setup.resumePending()
            while !Task.isCancelled {
                status = agent.status
                setup.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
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
            guard version == AgentEndpoint.protocolVersion || (2...3).contains(version) || (!dummy && version == 1) else {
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

#Preview {
    ContentView()
}
