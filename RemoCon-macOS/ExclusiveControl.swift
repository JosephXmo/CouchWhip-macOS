import Foundation
import Core
import ServiceManagement
import SwiftUI

struct ExclusiveControl: View {
    let agentEnabled: Bool
    @ObservedObject var setup: ServiceSetup
    private let helper = SMAppService.daemon(plistName: "xyz.arianet.RemoCon.capture.plist")
    @State private var registration = SMAppService.Status.notRegistered
    @State private var phase = "idle"
    @State private var detail = ""
    @State private var busy = false
    @State private var revision = 0

    var body: some View {
        Section("RC003 exclusive input") {
            HStack {
                if ["active", "starting", "stopping"].contains(phase) {
                    Button("Release RC003") { perform(.stop) }
                        .disabled(busy || phase == "stopping")
                } else {
                    Button("Capture RC003") { setup.enable(capture: true) }
                        .disabled(busy || setup.working || !agentEnabled)
                }
            }
            Text(agentEnabled ? phase.capitalized : "Enable the background service to capture.")
            if !detail.isEmpty { Text(detail).textSelection(.enabled) }
        }
        .task(id: agentEnabled) {
            while !Task.isCancelled {
                registration = helper.status
                if agentEnabled, registration == .enabled, !busy {
                    let observed = revision
                    do {
                        let result = try await request(.inspect)
                        if !Task.isCancelled && observed == revision && !busy { (phase, detail) = result }
                    } catch {
                        if !Task.isCancelled && observed == revision && !busy { phase = "unavailable"; detail = error.localizedDescription }
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private enum Action { case inspect, stop }
    private func perform(_ action: Action) {
        revision += 1
        busy = true
        Task {
            defer { busy = false }
            do { (phase, detail) = try await request(action) }
            catch { detail = error.localizedDescription }
        }
    }

    private func request(_ action: Action) async throws -> (String, String) {
        try await setup.agentRequest { agent, done in
            let snapshot = { agent.exclusiveStatus { done(($0, $1)) } }
            switch action {
            case .inspect: snapshot()
            case .stop: agent.stopExclusive(reply: snapshot)
            }
        }
    }
}

#Preview {
    ExclusiveControl(agentEnabled: false, setup: ServiceSetup())
}
