import Foundation
import RemoConCore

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
            try await RemoteProviderHost.withRC003Decoder { decode in
                try Task.checkCancellation()
                let link = NSXPCConnection(machServiceName: CaptureEndpoint.mach, options: .privileged)
                link.setCodeSigningRequirement(CaptureEndpoint.helperRequirement)
                link.remoteObjectInterface = NSXPCInterface(with: CaptureProtocol.self)
                link.resume()
                connection = link
                defer { link.invalidate(); connection = nil }

                let _: Bool = try await RemoteProviderHost.request(link, by: .now() + 8) {
                    (helper: CaptureProtocol, receive) in
                    helper.acquire { message in
                        if let message { receive(.failure(RemoteProviderHost.failure(message))) }
                        else { receive(.success(true)) }
                    }
                }
                try Task.checkCancellation()
                phase = "active"
                var edges = 0
                repeat {
                    let reports: Data = try await RemoteProviderHost.request(link, by: .now() + 8) {
                        (helper: CaptureProtocol, receive) in
                        helper.readReports { bytes, error in
                            if let bytes { receive(.success(bytes)) }
                            else { receive(.failure(RemoteProviderHost.failure(error ?? "Capture ended."))) }
                        }
                    }
                    try Task.checkCancellation()
                    guard reports.count <= 7 * 256, reports.count.isMultiple(of: 7) else {
                        throw RemoteProviderHost.failure("Invalid capture packet size.")
                    }
                    for offset in stride(from: 0, to: reports.count, by: 7) {
                        let bytes = reports.subdata(in: offset..<offset + 7)
                        for event in try await decode(1, bytes) {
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
