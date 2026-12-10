import Core
import ServiceManagement
import SwiftUI

struct ContentView: View {
    @ObservedObject var setup: ServiceSetup
    @StateObject private var monitor = RemoteEventMonitor()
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
                    if setup.hasDummyFixture { Button("Test Dummy Remote") { requestTest(dummy: true) } }
                }.disabled(isRequestPending)
                ExclusiveControl(agentEnabled: status == .enabled, setup: setup)
                RemoteEventPanel(monitor: monitor)
                PrimaryRemotePanel(setup: setup, devices: monitor.state.devices.values.sorted { $0.id.deviceID < $1.id.deviceID })
                ActionAdapterPanel(setup: setup, devices: monitor.state.devices.values.sorted { $0.id.deviceID < $1.id.deviceID })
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
        Task {
            defer { isRequestPending = false }
            do {
                details = try await setup.agentRequest(minimumVersion: dummy ? 2 : 1) { proxy, done in
                    if dummy {
                        proxy.testDummyRemote { result, error in
                            done(error ?? result ?? "Empty reply from the background service.")
                        }
                    } else {
                        proxy.runSimulation { downs, ups, samples, error in
                            done(error ?? "Key down \(downs)  •  Key up \(ups)  •  PCM samples \(samples)")
                        }
                    }
                }
            } catch { details = error.localizedDescription }
        }
    }
}

#Preview {
    ContentView(setup: ServiceSetup())
}
