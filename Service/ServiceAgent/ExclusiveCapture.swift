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
    private let registryID: UInt64
    private let routing: VoiceRouting

    init(identity: CapturedHIDDevice, registryID: UInt64, bus: RemoteEventBus, adapters: AdapterHost, routing: VoiceRouting) {
        self.identity = identity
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

            let info: CapturedHIDDevice = try await RemoteProviderHost.request(link, by: .now() + 8) {
                (helper: CaptureProtocol, receive) in
                helper.acquireDevice(at: self.registryID) { bytes, error in
                    guard let bytes else { receive(.failure(RemoteProviderHost.failure(error ?? "Missing HID device."))); return }
                    receive(Result { try JSONDecoder().decode(CapturedHIDDevice.self, from: bytes) })
                }
            }
            try Task.checkCancellation()
            guard info.registryID == registryID, info.deviceID == identity.deviceID,
                  info.serialNumber == identity.serialNumber else {
                throw RemoteProviderHost.failure("RC003 identity changed during acquisition. Rediscovering the remote.")
            }
            let id = RemoteSessionID(deviceID: info.deviceID)
            let device = HIDDeviceIdentity(vendorID: info.vendorID, productID: info.productID, transport: info.transport)
            bus.publish(.sessionBegan(.init(id: id, name: info.name)))
            var endReason = "Capture stopped."
            defer { bus.publish(.sessionEnded(id, reason: endReason)) }
            do {
                try await RemoteProviderHost.withDecoder(for: device, catalog: ProviderCatalog(), onDecoderLost: {
                    link.invalidate()
                }) { driver, descriptor, decode in
                    try Task.checkCancellation()
                    bus.publish(.driverReady(id, driver, descriptor))
                    phase = "active"
                    let input = descriptor.capabilities.contains(.microphone) ? ATVVInput(info: info) : nil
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
                                for event in events {
                                    if case let .button(button, pressed) = event {
                                        bus.publish(pressed ? .buttonDown(id, button) : .buttonUp(id, button))
                                        edges += 1
                                        detail = "\(edges) • \(button.rawValue) \(pressed ? "down" : "up")"
                                    }
                                }
                            }
                        } while !Task.isCancelled
                    }
                }
            } catch {
                if !Task.isCancelled { endReason = error.localizedDescription }
                throw error
            }
        } catch {
            detail = Task.isCancelled ? "" : error.localizedDescription
        }
        phase = Task.isCancelled ? "idle" : "failed"
        if Task.isCancelled { detail = "" }
        worker = nil
    }
}

// One inventory connection and one independent capture/decoder lease per HID
// instance. Registry IDs distinguish attachment lifetimes; deviceID stores user choices.
actor ExclusiveCapture {
    private let bus: RemoteEventBus
    private let adapters: AdapterHost
    private let routing: VoiceRouting
    private var inventory: Task<Void, Never>?
    private var link: NSXPCConnection?
    private var devices: [UInt64: DeviceCapture] = [:]
    private var failures: [UInt64: (detail: String, retryAfter: ContinuousClock.Instant)] = [:]
    private var phase = "idle"
    private var message = ""

    init(bus: RemoteEventBus, adapters: AdapterHost, routing: VoiceRouting) {
        self.bus = bus
        self.adapters = adapters
        self.routing = routing
    }

    func status() async -> (String, String) {
        guard phase == "starting" || phase == "active" else { return (phase, message) }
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
        guard phase == "starting" || phase == "active" else { return (phase, message) }
        let state = active ? "active" : (failed && !starting ? "failed" : phase)
        return (state, details.isEmpty ? message : details.joined(separator: " · "))
    }

    func start() {
        guard inventory == nil else {
            // An explicit retry can re-attempt a failed device on the next inventory pass.
            failures.removeAll()
            return
        }
        phase = "starting"
        message = "Discovering RC003 remotes…"
        inventory = Task { await monitor() }
    }

    func stop() async {
        guard let inventory else { phase = "idle"; message = ""; return }
        phase = "stopping"
        inventory.cancel()
        link?.invalidate()
        await inventory.value
    }

    private func monitor() async {
        let session = NSXPCConnection(machServiceName: CaptureEndpoint.mach, options: .privileged)
        session.setCodeSigningRequirement(CaptureEndpoint.helperRequirement)
        session.remoteObjectInterface = NSXPCInterface(with: CaptureProtocol.self)
        session.resume()
        link = session
        do {
            while !Task.isCancelled {
                let list: [CapturedHIDDevice] = try await RemoteProviderHost.request(session, by: .now() + 5) {
                    (helper: CaptureProtocol, receive) in
                    helper.connectedDevices { data, error in
                        guard let data else { receive(.failure(RemoteProviderHost.failure(error ?? "Missing HID inventory"))); return }
                        receive(Result { try JSONDecoder().decode([CapturedHIDDevice].self, from: data) })
                    }
                }
                try Task.checkCancellation()
                let inventoryByID = Dictionary(list.compactMap { info in info.registryID.map { ($0, info) } },
                                               uniquingKeysWith: { first, _ in first })
                let present = Set(inventoryByID.keys)
                for (id, old) in devices where inventoryByID[id]?.deviceID != old.identity.deviceID ||
                    inventoryByID[id]?.serialNumber != old.identity.serialNumber {
                    if let device = devices.removeValue(forKey: id) { await device.stop() }
                }
                failures = failures.filter { present.contains($0.key) }
                for id in present.sorted() {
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
                    guard let info = inventoryByID[id] else { continue }
                    let device = DeviceCapture(identity: info, registryID: id, bus: bus, adapters: adapters, routing: routing)
                    devices[id] = device
                    await device.start()
                }
                if present.isEmpty { message = "Waiting for connected RC003 remotes…" }
                try await Task.sleep(for: .seconds(1))
            }
        } catch { if !Task.isCancelled { message = error.localizedDescription } }
        session.invalidate()
        link = nil
        let remaining = Array(devices.values)
        devices.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for device in remaining { group.addTask { await device.stop() } }
        }
        failures.removeAll()
        phase = Task.isCancelled ? "idle" : "failed"
        if Task.isCancelled { message = "" }
        inventory = nil
    }
}
