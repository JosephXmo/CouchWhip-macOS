import Foundation
import Core

actor ExclusiveCapture {
    private var phase = "idle"
    private var detail = ""
    private var worker: Task<Void, Never>?
    private var connection: NSXPCConnection?

    func status() -> (String, String) { (phase, detail) }

    func start() {
        guard worker == nil else { return }
        phase = "starting"
        detail = ""
        worker = Task { await run() }
    }

    func stop() async {
        guard let worker else { phase = "idle"; detail = ""; return }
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

            let device: HIDDeviceIdentity = try await RemoteProviderHost.request(link, by: .now() + 8) {
                (helper: CaptureProtocol, receive) in
                helper.acquireDevice { vendor, product, transport, message in
                    if let message { receive(.failure(RemoteProviderHost.failure(message))) }
                    else if let vid = UInt16(exactly: vendor), let pid = UInt16(exactly: product) {
                        receive(.success(HIDDeviceIdentity(vendorID: vid, productID: pid, transport: transport)))
                    } else { receive(.failure(RemoteProviderHost.failure("Invalid HID device identity."))) }
                }
            }
            try Task.checkCancellation()
            try await RemoteProviderHost.withDecoder(for: device, catalog: ProviderCatalog()) { decode in
                try Task.checkCancellation()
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
                        for event in try await decode(Int(report.id), report.bytes) {
                            if case let .button(button, pressed) = event {
                                edges += 1
                                detail = "\(edges) • \(button.rawValue) \(pressed ? "down" : "up")"
                            }
                        }
                    }
                } while !Task.isCancelled
            }
        } catch {
            detail = Task.isCancelled ? "" : error.localizedDescription
        }
        phase = Task.isCancelled ? "idle" : "failed"
        if Task.isCancelled { detail = "" }
        worker = nil
    }
}
