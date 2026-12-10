import AppKit
import Core
import SwiftUI

struct ActionAdapterPanel: View {
    @ObservedObject var setup: ServiceSetup
    let devices: [RemoteDeviceState]
    @State private var status: AdapterStatus?
    @State private var problem: String?
    @State private var busy = false
    @State private var revision = 0
    @State private var refreshError: String?
    @State private var confirmation: String?
    @State private var deviceID = ""
    @State private var button = RemoteButton.tv
    @State private var externalID = ""
    @State private var pairing: Pairing?

    private struct Pairing: Identifiable {
        let id: String
        let path: String
        let key: String
    }

    var body: some View {
        Section("Action adapters") {
            HStack {
                Button("Use Terminal adapter") {
                    load(Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ServiceAgent.app/Contents/Helpers/TerminalAdapter"))
                }
                Button("Launch adapter…", action: choose)
            }.disabled(busy)
            if let status {
                if status.adapters.isEmpty { Text(status.detail) }
                ForEach(status.adapters) { adapter in
                    LabeledContent(adapter.manifest.name) {
                        Text(adapter.detail)
                        Button(adapter.external ? "Disconnect" : "Unload") {
                            perform { agent, done in agent.unloadAdapter(identity: adapter.id) { done(nil) } }
                        }.disabled(busy)
                    }
                }
                deviceMappings(status)
                DisclosureGroup("Externally started adapters") {
                    if let path = status.socketPath {
                        LabeledContent("Socket path") { Text(path).textSelection(.enabled) }
                    }
                    ForEach(status.registrations, id: \.self) { id in
                        LabeledContent(id) {
                            Button("Revoke") { perform { agent, done in agent.revokeExternalAdapter(id: id, reply: done) } }
                        }
                    }
                    HStack {
                        TextField("External adapter ID", text: $externalID)
                        Button("Pair…", action: enroll).disabled(externalID.isEmpty)
                    }
                }.disabled(busy)
            }
            if let confirmation { Text(confirmation).foregroundStyle(.secondary) }
            if let problem = problem ?? refreshError { Text(problem).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        .sheet(item: $pairing) { pair in
            VStack(alignment: .leading, spacing: 12) {
                Text("Connect \(pair.id)").font(.headline)
                Text("Enter these values in the external adapter. The pairing key is shown once.")
                LabeledContent("Socket") { Text(pair.path).textSelection(.enabled) }
                LabeledContent("Pairing key") { Text(pair.key).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
                Button("Done") { pairing = nil }.keyboardShortcut(.defaultAction)
            }.padding(20)
        }
        .task {
            while !Task.isCancelled {
                if !busy { await refresh() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    @ViewBuilder private func deviceMappings(_ status: AdapterStatus) -> some View {
        if let device = devices.first(where: { $0.id.deviceID == deviceID }) ?? devices.first {
            Picker("Remote", selection: Binding(get: { device.id.deviceID }, set: { deviceID = $0 })) {
                ForEach(devices) { Text($0.name ?? $0.id.deviceID).tag($0.id.deviceID) }
            }
            let buttons = (device.descriptor?.buttons ?? []).sorted { $0.rawValue < $1.rawValue }
            if let selected = buttons.contains(button) ? button : buttons.first {
                Picker("Button", selection: Binding(get: { selected }, set: { button = $0 })) {
                    ForEach(buttons, id: \.self) { Text($0.rawValue).tag($0) }
                }
                let mapping = status.mappings[device.id.deviceID]?[selected.rawValue]
                Picker("Action", selection: Binding(get: { mapping }, set: { assign($0, button: selected, device: device.id.deviceID) })) {
                    Text("Unmapped").tag(nil as AdapterMapping?)
                    if let mapping, !status.adapters.contains(where: { $0.id == mapping.adapter }) {
                        Text("Offline · \(mapping.action)").tag(Optional(mapping))
                    }
                    ForEach(status.adapters) { adapter in
                        ForEach(adapter.manifest.actions.filter { $0.microphone != true || selected == .voice }) { action in
                            Text("\(adapter.manifest.name) · \(action.name)")
                                .tag(Optional(AdapterMapping(adapter: adapter.id, action: action.id)))
                        }
                    }
                }.disabled(busy)
            }
        }
    }

    private func refresh() async {
        let observed = revision
        do {
            let data: Data? = try await setup.agentRequest { agent, done in agent.adapterStatus(reply: done) }
            guard !Task.isCancelled, observed == revision else { return }
            guard let data else { throw CocoaError(.coderReadCorrupt) }
            status = try JSONDecoder().decode(AdapterStatus.self, from: data)
            refreshError = nil
        } catch {
            guard !Task.isCancelled, observed == revision else { return }
            status = nil
            refreshError = error.localizedDescription
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.prompt = "Launch adapter"
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        load(url)
    }

    private func load(_ url: URL) {
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            perform { agent, done in agent.loadAdapter(bookmark: bookmark, reply: done) }
        } catch { problem = error.localizedDescription }
    }

    private func enroll() {
        let id = externalID.trimmingCharacters(in: .whitespacesAndNewlines)
        revision += 1
        busy = true
        confirmation = nil
        Task {
            defer { busy = false }
            do {
                let result: (String?, String?, String?) = try await setup.agentRequest { agent, done in
                    agent.enrollExternalAdapter(id: id) { path, key, reason in done((path, key, reason)) }
                }
                problem = result.2
                if let path = result.0, let key = result.1 {
                    externalID = ""
                    pairing = Pairing(id: id, path: path, key: key)
                }
            } catch { problem = error.localizedDescription }
            await refresh()
        }
    }

    private func assign(_ mapping: AdapterMapping?, button: RemoteButton, device: String) {
        perform(success: "Mapping saved for " + button.rawValue + ". Applies on the next press.") { agent, done in
            agent.mapAdapterAction(device: device, button: button.rawValue, adapter: mapping?.adapter, action: mapping?.action, reply: done)
        }
    }

    private func perform(success: String? = nil, _ operation: @escaping (RemoConAgentProtocol, @escaping (String?) -> Void) -> Void) {
        confirmation = nil
        revision += 1
        busy = true
        Task {
            defer { busy = false }
            do {
                problem = try await setup.agentRequest(operation)
                if problem == nil { confirmation = success }
            } catch { problem = error.localizedDescription }
            await refresh()
        }
    }
}
