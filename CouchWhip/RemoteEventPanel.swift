import Combine
import Core
import SwiftUI

@MainActor
final class RemoteEventMonitor: ObservableObject {
    @Published private(set) var state = RemoteDeviceView()
    private var generation: UUID?
    private var connection: NSXPCConnection?
    private var retry: Task<Void, Never>?
    private var handshake: Task<Void, Never>?
    private var observing = false

    func start() {
        guard !observing else { return }
        observing = true
        connect()
    }

    func stop() {
        observing = false
        retry?.cancel()
        reset()
    }

    private func reset() {
        generation = nil
        handshake?.cancel()
        connection?.invalidate()
        connection = nil
        state = RemoteDeviceView()
    }

    private func reconnect(_ id: UUID) {
        guard generation == id else { return }
        reset()
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            if let self, self.observing { self.connect() }
        }
    }

    private func connect() {
        let id = UUID()
        generation = id
        let link = NSXPCConnection(machServiceName: RemoteEventEndpoint.machServiceName)
        connection = link
        link.setCodeSigningRequirement(AgentEndpoint.agentRequirement)
        link.remoteObjectInterface = NSXPCInterface(with: RemoteEventSubscription.self)
        link.exportedInterface = NSXPCInterface(with: RemoteEventReceiver.self)
        link.exportedObject = PanelReceiver { [weak self] bytes in
            guard let self, self.generation == id else { return }
            do {
                try self.state.apply(JSONDecoder().decode(RemoteEventFrame.self, from: bytes))
                self.handshake?.cancel()
            } catch { self.reconnect(id) }
        }
        let lost: @Sendable () -> Void = { [weak self] in Task { @MainActor [weak self] in self?.reconnect(id) } }
        link.invalidationHandler = lost
        link.interruptionHandler = lost
        link.resume()
        handshake = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.reconnect(id)
        }
        guard let proxy = link.remoteObjectProxyWithErrorHandler({ _ in lost() }) as? RemoteEventSubscription else {
            reconnect(id)
            return
        }
        proxy.subscribe(version: RemoteEventEndpoint.version) { accepted in
            if !accepted { lost() }
        }
    }
}

private final class PanelReceiver: NSObject, RemoteEventReceiver {
    let applyFrame: @MainActor (Data) -> Void
    init(_ applyFrame: @escaping @MainActor (Data) -> Void) { self.applyFrame = applyFrame }

    nonisolated func receive(_ frame: Data, reply: @escaping () -> Void) {
        Task { @MainActor in
            applyFrame(frame)
            reply()
        }
    }
}

struct RemoteEventPanel: View {
    @ObservedObject var monitor: RemoteEventMonitor

    var body: some View {
        Section("Remote buttons") {
            if monitor.state.epoch == nil {
                Text("Connecting to ServiceAgent…")
            } else if monitor.state.devices.isEmpty {
                Text("No remote captured")
            } else {
                ForEach(monitor.state.devices.values.sorted { $0.id.deviceID < $1.id.deviceID }) { device in
                    LabeledContent(device.name ?? device.descriptor?.model ?? device.id.deviceID) {
                        if device.descriptor == nil {
                            Text("Connecting driver…")
                        } else if device.pressedButtons.isEmpty {
                            Text("No buttons held")
                        } else {
                            Text(device.pressedButtons.map(\.rawValue).sorted().joined(separator: ", "))
                        }
                    }
                }
            }
        }
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }
}

#Preview {
    RemoteEventPanel(monitor: RemoteEventMonitor())
}
