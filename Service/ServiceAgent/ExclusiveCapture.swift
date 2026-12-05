import Foundation
import Core

actor ExclusiveCapture {
    private var phase = "idle"
    private var detail = ""
    private var worker: Task<Void, Never>?
    private var connection: NSXPCConnection?

    private let bus: RemoteEventBus

    init(bus: RemoteEventBus) { self.bus = bus }

    func status() -> (String, String) { (phase, detail) }

    func start() {
        guard worker == nil else { return }
        phase = "starting"
        detail = ""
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
                helper.acquireDeviceInfo { bytes, error in
                    guard let bytes else { receive(.failure(RemoteProviderHost.failure(error ?? "Missing HID device."))); return }
                    receive(Result { try JSONDecoder().decode(CapturedHIDDevice.self, from: bytes) })
                }
            }
            try Task.checkCancellation()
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
                            let events = try await decode(Int(report.id), report.bytes)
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
