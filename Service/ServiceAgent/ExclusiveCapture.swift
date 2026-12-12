import Foundation
import Core

private actor DeviceCapture {
    private var phase = "idle"
    private var detail = ""
    private var worker: Task<Void, Never>?
    private var connection: NSXPCConnection?

    private let bus: RemoteEventBus

    private let adapters: AdapterHost
    private var voiceStatus = ""

    let identity: CapturedHIDDevice
    private let model: HIDDeviceIdentity
    private let catalog: ProviderCatalog
    private let registryID: UInt64
    private let routing: VoiceRouting

    init(identity: CapturedHIDDevice, model: HIDDeviceIdentity, catalog: ProviderCatalog, registryID: UInt64,
         bus: RemoteEventBus, adapters: AdapterHost, routing: VoiceRouting) {
        self.identity = identity
        self.model = model
        self.catalog = catalog
        self.registryID = registryID
        self.bus = bus
        self.adapters = adapters
        self.routing = routing
    }
    private func showVoice(_ message: String) { voiceStatus = message }

    func status() -> (String, String) { (phase, [detail, voiceStatus].filter { !$0.isEmpty }.joined(separator: " · ")) }

    func start() {
        guard worker == nil else { return }
        phase = "starting"
        detail = ""
        voiceStatus = ""
        worker = Task { await run() }
    }

    func stop() async {
        guard let worker else {
            phase = "idle";
            detail = "";
            return
        }

        phase = "stopping"

        worker.cancel()

        if let connection {
            let _: Bool? = try? await RemoteProviderHost.request(connection, by: .now() + 3) {
                (helper: CaptureProtocol, receive) in
                helper.relinquish { receive(.success(true)) }
            }
            connection.invalidate()
        }

        await worker.value
    }

    private func run() async {
        do {
            try Task.checkCancellation()
            let link = NSXPCConnection(machServiceName: CaptureEndpoint.mach, options: .privileged)
            link.setCodeSigningRequirement(CaptureEndpoint.helperRequirement)
            link.remoteObjectInterface = NSXPCInterface(with: CaptureProtocol.self)
            link.resume()
            connection = link
            defer { link.invalidate(); connection = nil }

            // Only seize once ExtensionKit has opened the matched driver and its
            // XPC handshake has confirmed that it can decode this HID device.
            try await RemoteProviderHost.withDecoder(for: model, catalog: catalog, onDecoderLost: {
                link.invalidate()
            }) { driver, descriptor, decode in
                try Task.checkCancellation()
                let info = try await acquire(using: link)
                try Task.checkCancellation()
                let id = RemoteSessionID(deviceID: info.deviceID)
                bus.publish(.sessionBegan(.init(id: id, name: info.name)))
                var endReason = "Capture stopped."
                defer { bus.publish(.sessionEnded(id, reason: endReason)) }
                bus.publish(.driverReady(id, driver, descriptor))
                phase = "active"
                do { try await readReports(link, info: info, descriptor: descriptor, session: id, decode: decode) }
                catch {
                    if !Task.isCancelled { endReason = error.localizedDescription }
                    throw error
                }
            }
        } catch {
            detail = Task.isCancelled ? "" : error.localizedDescription
        }
        phase = Task.isCancelled ? "idle" : "failed"
        if Task.isCancelled { detail = "" }
        worker = nil
    }

    private func acquire(using link: NSXPCConnection) async throws -> CapturedHIDDevice {
        let info: CapturedHIDDevice = try await RemoteProviderHost.request(link, by: .now() + 8) {
            (helper: CaptureProtocol, receive) in
            helper.acquireSupportedDevice(at: self.registryID, vendorID: Int(self.model.vendorID),
                                          productID: Int(self.model.productID), transport: self.model.transport) { bytes, error in
                guard let bytes else { receive(.failure(RemoteProviderHost.failure(error ?? "Missing HID device."))); return }
                receive(Result { try JSONDecoder().decode(CapturedHIDDevice.self, from: bytes) })
            }
        }
        guard info.registryID == registryID, info.deviceID == identity.deviceID,
              info.serialNumber == identity.serialNumber, info.model == model else {
            throw RemoteProviderHost.failure("The Bluetooth HID device changed during acquisition. Refresh the device list and retry.")
        }
        return info
    }

    private func readReports(_ link: NSXPCConnection, info: CapturedHIDDevice, descriptor: ProviderDescriptor,
                             session id: RemoteSessionID, decode: @escaping RemoteProviderHost.DecodeReport) async throws {
        let input = model == .rc003 && descriptor.capabilities.contains(.microphone) ? ATVVInput(info: info) : nil
        try await withThrowingTaskGroup(of: Void.self) { group in
            if let input {
                group.addTask {
                    await LiveVoice.run(input: input, session: id, adapters: self.adapters, routing: self.routing, decode: decode) {
                        await self.showVoice($0)
                    }
                }
            }
            defer { group.cancelAll(); input?.stop() }
            var edges = 0
            repeat {
                let reports: Data = try await RemoteProviderHost.request(link, by: .now() + 8) {
                    (helper: CaptureProtocol, receive) in
                    helper.readReportBatch { bytes, error in
                        if let bytes { receive(.success(bytes)) }
                        else { receive(.failure(RemoteProviderHost.failure(error ?? "Capture ended."))) }
                    }
                }
                try Task.checkCancellation()
                for report in try HIDReportBatch.unpack(reports) {
                    let events = try await decode(.hid(Int(report.id), report.bytes))
                    try Task.checkCancellation()
                    for case let .button(button, pressed) in events {
                        bus.publish(pressed ? .buttonDown(id, button) : .buttonUp(id, button))
                        edges += 1
                        detail = "\(edges) • \(button.rawValue) \(pressed ? "down" : "up")"
                    }
                }
            } while !Task.isCancelled
        }
    }
}

private extension HIDDeviceIdentity {
    static let rc003 = HIDDeviceIdentity(vendorID: 0x2717, productID: 0x32B8, transport: "Bluetooth Low Energy")
}

private extension CapturedHIDDevice {
    var model: HIDDeviceIdentity? {
        guard let vendorID, let productID else { return nil }
        return HIDDeviceIdentity(vendorID: vendorID, productID: productID, transport: transport)
    }
}

// One inventory connection and one independent capture/decoder lease per HID
// instance. Registry IDs distinguish attachment lifetimes; deviceID stores user choices.
actor ExclusiveCapture {
    private static let inventoryFailure = "CouchWhip.HIDInventory"
    private let bus: RemoteEventBus
    private let adapters: AdapterHost
    private let routing: VoiceRouting
    private var inventory: Task<Void, Never>?
    private var stopping: Task<Void, Never>?
    private var link: NSXPCConnection?
    private var devices: [UInt64: DeviceCapture] = [:]
    private var requests: [UInt64: UUID] = [:]
    private var failures: [UInt64: (detail: String, retryAfter: ContinuousClock.Instant)] = [:]
    private var excludedFromAutomaticCapture: Set<UInt64> = []
    private var phase = "idle"
    private var message = ""

    init(bus: RemoteEventBus, adapters: AdapterHost, routing: VoiceRouting) {
        self.bus = bus
        self.adapters = adapters
        self.routing = routing
    }

    func status() async -> (String, String) {
        guard phase != "stopping" else { return (phase, message) }
        var details: [String] = failures.sorted { $0.key < $1.key }.map { $0.value.detail }
        var active = false
        var starting = false
        var failed = !failures.isEmpty
        for (key, device) in devices.sorted(by: { $0.key < $1.key }) {
            let (state, detail) = await device.status()
            active = active || state == "active"
            starting = starting || state == "starting" || state == "idle"
            failed = failed || state == "failed"
            if !detail.isEmpty { details.append(devices.count > 1 ? "\(key): \(detail)" : detail) }
        }
        // The panel polls this endpoint while waiting for the first decoder. A
        // terminal driver error must reach it before its setup timeout expires.
        guard phase != "stopping" else { return (phase, message) }
        let state = active ? "active" : (starting ? "starting" : (failed ? "failed" : phase))
        return (state, details.isEmpty ? message : details.joined(separator: " · "))
    }

    func connectedRemotes() async throws -> [ConnectedRemote] {
        let connected = try await bluetoothHIDDevices()
        let present = Set(connected.compactMap(\.registryID))
        for (id, device) in devices where !present.contains(id) {
            let (state, _) = await device.status()
            if (state == "failed" || state == "idle"), devices[id] === device {
                devices.removeValue(forKey: id)
            }
        }
        let catalog = try ProviderCatalog()
        let matched = connected.map { device -> [ProviderCatalog.Entry] in
            guard let model = device.model else { return [] }
            return catalog.entries.filter { $0.manifest.role == .hidDecoder && $0.manifest.device == model }
        }
        let candidates = matched.compactMap { $0.count == 1 ? $0.first : nil }
        let unavailable = await RemoteProviderHost.driverAvailability(for: candidates)
        var result: [ConnectedRemote] = []
        for (device, matches) in zip(connected, matched) {
            guard let id = device.registryID else { continue }
            let driver = matches.count == 1 ? matches.first : nil
            var detail: String?
            if device.model == nil {
                detail = "The device does not report a Bluetooth HID model identifier."
            } else if matches.isEmpty {
                detail = "No installed model driver matches the device."
            } else if matches.count > 1 {
                detail = "More than one installed model driver matches the device."
            } else if let driver {
                detail = unavailable[driver.identifier]
            }
            var state: ConnectedRemote.CaptureState = detail == nil ? .available : .unavailable
            if let active = devices[id] {
                let (phase, message) = await active.status()
                if let captureState = ConnectedRemote.CaptureState(rawValue: phase) {
                    state = captureState
                    detail = message.isEmpty ? detail : message
                }
            }
            result.append(.init(id: id, deviceID: device.deviceID, name: device.name, identity: device.model,
                                driverID: driver?.identifier, captureState: state, detail: detail,
                                bluetoothAddress: device.bluetoothAddress))
        }
        return result.sorted { ($0.name ?? "", $0.id) < ($1.name ?? "", $1.id) }
    }

    func capture(registryID: UInt64) async throws {
        guard phase != "stopping" else { throw RemoteProviderHost.failure("Capture is stopping. Retry when it has finished.") }
        guard requests[registryID] == nil else { return }
        let request = UUID()
        requests[registryID] = request
        defer {
            if requests[registryID] == request { requests.removeValue(forKey: registryID) }
        }
        let available = try await bluetoothHIDDevices()
        guard requests[registryID] == request else { return }
        guard let device = available.first(where: { $0.registryID == registryID }), let model = device.model else {
            throw RemoteProviderHost.failure("The selected Bluetooth HID device is no longer available.")
        }
        let catalog = try ProviderCatalog()
        _ = try catalog.select(.hidDecoder, device: model)
        if let current = devices[registryID] {
            let (state, _) = await current.status()
            guard requests[registryID] == request, devices[registryID] === current, state == "idle" || state == "failed" else { return }
        }
        excludedFromAutomaticCapture.remove(registryID)
        failures.removeValue(forKey: registryID)
        let capture = DeviceCapture(identity: device, model: model, catalog: catalog, registryID: registryID,
                                    bus: bus, adapters: adapters, routing: routing)
        devices[registryID] = capture
        await capture.start()
    }

    func release(registryID: UInt64) async {
        requests.removeValue(forKey: registryID)
        if inventory != nil { excludedFromAutomaticCapture.insert(registryID) }
        guard let device = devices[registryID] else { return }
        await device.stop()
        if devices[registryID] === device { devices.removeValue(forKey: registryID) }
    }

    func start() {
        guard phase != "stopping" else { return }
        guard inventory == nil else {
            // An explicit retry can re-attempt a failed device on the next inventory pass.
            failures.removeAll()
            return
        }
        phase = "starting"
        message = "Discovering supported Bluetooth remotes…"
        inventory = Task { await monitor() }
    }

    func stop() async {
        if let stopping {
            await stopping.value
            return
        }
        phase = "stopping"
        requests.removeAll()
        let task = Task {
            if let inventory {
                inventory.cancel()
                link?.invalidate()
                await inventory.value
            } else {
                await stopAllDevices()
            }
            phase = "idle"
            message = ""
            stopping = nil
        }
        stopping = task
        await task.value
    }

    private func helperConnection() -> NSXPCConnection {
        let session = NSXPCConnection(machServiceName: CaptureEndpoint.mach, options: .privileged)
        session.setCodeSigningRequirement(CaptureEndpoint.helperRequirement)
        session.remoteObjectInterface = NSXPCInterface(with: CaptureProtocol.self)
        session.resume()
        return session
    }

    private func bluetoothHIDDevices() async throws -> [CapturedHIDDevice] {
        let session = helperConnection()
        defer { session.invalidate() }
        do { return try await readInventory(using: session, timeout: 2) }
        catch let error as NSError where error.domain != Self.inventoryFailure {
            try Task.checkCancellation()
            return HIDInventory.connected().map(\.1)
        }
    }

    private func readInventory(using session: NSXPCConnection, timeout: TimeInterval = 5) async throws -> [CapturedHIDDevice] {
        try await RemoteProviderHost.request(session, by: .now() + timeout) {
            (helper: CaptureProtocol, receive) in
            helper.connectedDevices { data, error in
                guard let data else {
                    receive(.failure(NSError(domain: Self.inventoryFailure, code: 1, userInfo: [
                        NSLocalizedDescriptionKey: error ?? "Missing HID inventory"
                    ])))
                    return
                }
                receive(Result { try JSONDecoder().decode([CapturedHIDDevice].self, from: data) })
            }
        }
    }

    private func monitor() async {
        let session = helperConnection()
        link = session
        do {
            while !Task.isCancelled {
                let list = try await readInventory(using: session)
                let catalog = try ProviderCatalog()
                try Task.checkCancellation()
                let inventoryByID = Dictionary(list.compactMap { info in info.registryID.map { ($0, info) } },
                                               uniquingKeysWith: { first, _ in first })
                let present = Set(inventoryByID.keys)
                for (id, old) in devices where inventoryByID[id]?.deviceID != old.identity.deviceID ||
                    inventoryByID[id]?.serialNumber != old.identity.serialNumber {
                    if let device = devices.removeValue(forKey: id) { await device.stop() }
                }
                failures = failures.filter { present.contains($0.key) }
                excludedFromAutomaticCapture.formIntersection(present)
                for id in present.sorted() {
                    guard requests[id] == nil, !excludedFromAutomaticCapture.contains(id) else { continue }
                    if let current = devices[id] {
                        let (state, detail) = await current.status()
                        if state == "failed" {
                            devices.removeValue(forKey: id)
                            failures[id] = (detail, .now + .seconds(3))
                        }
                        continue
                    }
                    guard failures[id].map({ $0.retryAfter <= .now }) ?? true else { continue }
                    failures.removeValue(forKey: id)
                    try Task.checkCancellation()
                    guard let info = inventoryByID[id], let model = info.model,
                          (try? catalog.select(.hidDecoder, device: model)) != nil else { continue }
                    let device = DeviceCapture(identity: info, model: model, catalog: catalog, registryID: id,
                                               bus: bus, adapters: adapters, routing: routing)
                    devices[id] = device
                    await device.start()
                }
                if devices.isEmpty { message = "Waiting for supported Bluetooth remotes…" }
                try await Task.sleep(for: .seconds(1))
            }
        } catch { if !Task.isCancelled { message = error.localizedDescription } }
        session.invalidate()
        link = nil
        await stopAllDevices()
        phase = Task.isCancelled ? "idle" : "failed"
        if Task.isCancelled { message = "" }
        inventory = nil
    }

    private func stopAllDevices() async {
        let remaining = Array(devices.values)
        devices.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for device in remaining { group.addTask { await device.stop() } }
        }
        failures.removeAll()
        excludedFromAutomaticCapture.removeAll()
    }
}
