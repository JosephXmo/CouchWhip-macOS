import Core
import ServiceManagement
import SwiftUI

struct ContentView: View {
    @ObservedObject var setup: ServiceSetup
    @ObservedObject var hal: HALManagement
    @StateObject private var monitor = RemoteEventMonitor()
    @StateObject private var inventory = DeviceInventory()
    @State private var selection: String?
    @State private var changingCapture = false

    private var selectedDevice: DeviceInventory.Row? {
        inventory.rows.first { $0.id == selection }
    }

    private var capturedDevices: [RemoteDeviceState] {
        monitor.state.devices.values.sorted { $0.id.deviceID < $1.id.deviceID }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 242)
                .background(.regularMaterial)
            Divider()
            VStack(spacing: 0) {
                if let device = selectedDevice {
                    deviceHeader(device)
                }
                if selectedDevice != nil || setup.agentStatus == .enabled {
                    controls
                } else {
                    emptyDetail
                }
                if !setup.message.isEmpty || !hal.message.isEmpty || setup.working || hal.working || hal.requiresRestart {
                    notice
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 720, minHeight: 490)
        .task {
            setup.resumePending()
            while !Task.isCancelled {
                setup.refresh()
                hal.refresh()
                await inventory.refresh(using: setup)
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onChange(of: setup.driverRevision) { _, _ in
            Task { await inventory.refresh(using: setup) }
        }
        .onChange(of: inventory.rows) { _, rows in
            if !rows.contains(where: { $0.id == selection }) { selection = rows.first?.id }
        }
        .onChange(of: setup.agentStatus, initial: true) { _, status in
            if status == .enabled { monitor.start() }
            else { monitor.stop() }
        }
        .onDisappear { monitor.stop() }
        .alert(
            setup.permissionPrompt?.title ?? "",
            isPresented: Binding(
                get: { setup.permissionPrompt != nil },
                set: { if !$0 { setup.dismissPermissionPrompt() } }
            ),
            presenting: setup.permissionPrompt
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { prompt in
            Text(prompt.explanation)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 40)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .accessibilityHidden(true)
            HStack {
                Text("Bluetooth Devices")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    Task { await inventory.refresh(using: setup) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh connected devices")
                .accessibilityLabel("Refresh connected devices")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            if inventory.rows.isEmpty {
                ContentUnavailableView("No Connected Devices", systemImage: "antenna.radiowaves.left.and.right")
                    .frame(maxHeight: .infinity)
            } else {
                List(inventory.rows, selection: $selection) { device in
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(device.name)
                                .lineLimit(1)
                            Text(status(for: device))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.vertical, 1)
                    } icon: {
                        Image(systemName: device.remote?.driverID == nil ? "antenna.radiowaves.left.and.right" : "appletvremote.gen4")
                    }
                    .tag(device.id)
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .accessibilityIdentifier("ConnectedBluetoothDevices")
            }

            Divider()
            Label(setup.servicesReady ? "Background services ready" : "Background services inactive",
                  systemImage: setup.servicesReady ? "checkmark.circle" : "circle.dashed")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
    }

    private func deviceHeader(_ device: DeviceInventory.Row) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: device.remote?.driverID == nil ? "antenna.radiowaves.left.and.right" : "appletvremote.gen4")
                .font(.system(size: 25, weight: .medium))
                .frame(width: 48, height: 48)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(device.name).font(.title2.weight(.semibold))
                Text(status(for: device)).foregroundStyle(.secondary)
            }
            Spacer()
            if let remote = device.remote {
                captureButton(for: remote)
            }
        }
        .padding(.top, 24)
        .padding(.bottom, 16)
        .padding(.horizontal, 24)
        .background {
            Rectangle().fill(.clear)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
        }
    }

    private var controls: some View {
        Form {
            if let remote = selectedDevice?.remote {
                Section("Device") {
                    if let driver = remote.driverID {
                        LabeledContent("Model Driver", value: driver)
                    }
                    if let identity = remote.identity {
                        LabeledContent("Transport", value: identity.transport)
                    }
                    if let detail = remote.detail, !detail.isEmpty {
                        Text(detail).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let state = capturedDevices.first(where: { $0.id.deviceID == remote.deviceID }), state.descriptor != nil {
                        LabeledContent("Buttons held", value: state.pressedButtons.isEmpty ? "None" :
                            state.pressedButtons.map(\.rawValue).sorted().joined(separator: ", "))
                    }
                }
            }
            if !setup.servicesReady {
                Section {
                    Text("Register the background services from the CouchWhip menu to detect and capture supported remotes.")
                        .foregroundStyle(.secondary)
                }
            }
            if setup.agentStatus == .enabled {
                PrimaryRemotePanel(setup: setup, devices: capturedDevices)
                ActionAdapterPanel(setup: setup, devices: capturedDevices)
            }
            if let error = inventory.error { Text(error).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        .formStyle(.grouped)
    }

    private var emptyDetail: some View {
        ContentUnavailableView {
            Label("No Device Selected", systemImage: "appletvremote.gen4")
        } description: {
            Text("Register the background services from the CouchWhip menu to detect and capture supported remotes.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var notice: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                if setup.working || hal.working { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 4) {
                    if !setup.message.isEmpty { Text(setup.message) }
                    if !hal.message.isEmpty { Text(hal.message) }
                    if hal.requiresRestart { Text("Core Audio has not picked up the driver change. In Terminal, run sudo killall coreaudiod.") }
                }
                .font(.callout)
                .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder private func captureButton(for remote: ConnectedRemote) -> some View {
        switch remote.captureState {
        case .starting, .stopping:
            ProgressView().controlSize(.small)
        case .active, .available, .failed:
            let capturing = remote.captureState != .active
            Button(capturing ? "Capture" : "Release") {
                changingCapture = true
                Task {
                    defer { changingCapture = false }
                    await setup.changeCapture(for: remote, capture: capturing)
                    await inventory.refresh(using: setup)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(changingCapture || !setup.servicesReady || setup.working)
        case .unavailable: EmptyView()
        @unknown default: EmptyView()
        }
    }

    private func status(for device: DeviceInventory.Row) -> String {
        guard let remote = device.remote else {
            return setup.servicesReady ? "No compatible model driver" : "Connected"
        }
        switch remote.captureState {
        case .unavailable:
            if !setup.servicesReady { return "Services required" }
            return remote.driverID == nil ? "No compatible model driver" : "Driver unavailable"
        case .available: return setup.servicesReady ? "Available for capture" : "Compatible · Services required"
        case .starting: return "Capturing…"
        case .active: return "Captured"
        case .stopping: return "Releasing…"
        case .failed: return "Capture failed"
        @unknown default: return "Connected"
        }
    }
}

#Preview {
    ContentView(setup: ServiceSetup(), hal: HALManagement())
}
