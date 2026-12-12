import Core
import SwiftUI

struct PrimaryRemotePanel: View {
    @ObservedObject var setup: ServiceSetup
    let devices: [RemoteDeviceState]
    @State private var selected = ""
    @State private var saving = false
    @State private var loaded = false
    @State private var revision = 0
    @State private var error: String?

    var body: some View {
        Section("Voice routing") {
            Picker("Primary control device", selection: Binding(get: { selected }, set: save)) {
                Text("None").tag("")
                if !selected.isEmpty && !devices.contains(where: { $0.id.deviceID == selected }) {
                    Text("Offline · \(selected)").tag(selected)
                }
                ForEach(devices) { device in
                    let name = device.name ?? device.descriptor?.model ?? "Remote"
                    Text("\(name) · \(device.id.deviceID)").tag(device.id.deviceID)
                }
            }.disabled(!loaded || saving)
            if let error { Text(error).foregroundStyle(.secondary) }
        }.task {
            while !Task.isCancelled {
                let observed = revision
                if !saving {
                    do {
                        let id: String? = try await setup.agentRequest { agent, done in agent.primaryRemote(reply: done) }
                        if observed == revision && !saving {
                            selected = id ?? ""
                            loaded = true
                            error = nil
                        }
                    } catch {
                        if Task.isCancelled { return }
                        if observed == revision { self.error = error.localizedDescription }
                    }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func save(_ id: String) {
        revision += 1
        saving = true
        Task {
            defer { saving = false }
            do {
                let _: Bool = try await setup.agentRequest { agent, done in
                    agent.selectPrimaryRemote(id.isEmpty ? nil : id) { done(true) }
                }
                selected = id
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}
