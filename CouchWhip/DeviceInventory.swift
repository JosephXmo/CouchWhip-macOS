import Combine
import Core
import IOBluetooth
import ServiceManagement

@MainActor
final class DeviceInventory: ObservableObject {
    struct Row: Identifiable, Equatable {
        let id: String
        let name: String
        let remote: ConnectedRemote?
    }

    @Published private(set) var rows: [Row] = []
    @Published private(set) var error: String?
    private var revision = 0
    private var remotes: [ConnectedRemote] = []
    private var localHID: [ConnectedRemote] = []
    private var usedAgent = false
    private var bluetooth: [String: String] = [:]
    private var bluetoothScan: Task<Void, Never>?
    private var hidScan: Task<Void, Never>?

    func refresh(using setup: ServiceSetup) async {
        revision += 1
        let request = revision
        scanBluetooth()
        scanHID()
        var remotes: [ConnectedRemote] = []
        var failure: String?
        var usedAgent = false
        if setup.agentStatus == .enabled {
            do {
                let (data, message): (Data?, String?) = try await setup.agentRequest(timeout: 6) { agent, reply in
                    agent.connectedRemotes { reply(($0, $1)) }
                }
                if let data {
                    remotes = try JSONDecoder().decode([ConnectedRemote].self, from: data)
                    usedAgent = true
                }
                failure = message
            } catch { failure = error.localizedDescription }
        }
        guard revision == request, !Task.isCancelled else { return }
        if error != failure { error = failure }
        self.remotes = remotes
        self.usedAgent = usedAgent
        updateRows()
    }

    private func scanBluetooth() {
        guard bluetoothScan == nil else { return }
        bluetoothScan = Task { [weak self] in
            // System Bluetooth IPC can be waiting on a permission prompt.
            let devices = await Task.detached(priority: .utility) { Self.connectedBluetooth() }.value
            guard let self else { return }
            self.bluetoothScan = nil
            self.bluetooth = devices
            self.updateRows()
        }
    }

    private func scanHID() {
        guard hidScan == nil else { return }
        hidScan = Task { [weak self] in
            let devices = await Task.detached(priority: .utility) { Self.connectedHID() }.value
            guard let self else { return }
            self.hidScan = nil
            self.localHID = devices
            self.updateRows()
        }
    }

    nonisolated private static func connectedHID() -> [ConnectedRemote] {
        let hostURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ServiceAgent.app")
        let catalog = Bundle(url: hostURL).flatMap { try? ProviderCatalog(host: $0) }
        return HIDInventory.connected().compactMap { _, info in
            guard let id = info.registryID else { return nil }
            let identity: HIDDeviceIdentity?
            if let vendor = info.vendorID, let product = info.productID {
                identity = HIDDeviceIdentity(vendorID: vendor, productID: product, transport: info.transport)
            } else { identity = nil }
            let driver = identity.flatMap { try? catalog?.select(.hidDecoder, device: $0) }
            return ConnectedRemote(id: id, deviceID: info.deviceID, name: info.name, identity: identity,
                                   driverID: driver?.identifier, captureState: .unavailable, detail: nil,
                                   bluetoothAddress: info.bluetoothAddress)
        }
    }

    private func updateRows() {
        var addresses: Set<String> = []
        var devices: [Row] = (usedAgent ? remotes : localHID).map { remote in
            if let address = Self.normalizedAddress(remote.bluetoothAddress) { addresses.insert(address) }
            return Row(id: "hid:\(remote.id)", name: remote.name ?? "Bluetooth HID device", remote: remote)
        }
        for (address, name) in bluetooth where addresses.insert(address).inserted {
            devices.append(Row(id: "bluetooth:\(address)", name: name, remote: nil))
        }
        let sorted = devices.sorted { left, right in
            let lhs = left.remote?.driverID != nil
            let rhs = right.remote?.driverID != nil
            if lhs != rhs { return lhs }
            let order = left.name.localizedStandardCompare(right.name)
            if order != .orderedSame { return order == .orderedAscending }
            return left.id < right.id
        }
        if rows != sorted { rows = sorted }
    }

    nonisolated private static func connectedBluetooth() -> [String: String] {
        let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        var connected: [String: String] = [:]
        for device in paired where device.isConnected() {
            guard let address = normalizedAddress(device.addressString) else { continue }
            connected[address] = device.name ?? "Bluetooth device"
        }
        return connected
    }

    nonisolated private static func normalizedAddress(_ address: String?) -> String? {
        let normalized = address?.lowercased().filter { $0 != ":" && $0 != "-" }
        guard let normalized, normalized.count == 12, normalized.allSatisfy(\.isHexDigit) else { return nil }
        return normalized
    }
}
