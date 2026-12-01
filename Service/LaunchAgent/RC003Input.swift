import ExtensionFoundation
import Foundation
import Core

extension RemoteProviderHost {
    /// Accepts the capture tool's JSONL from stdin, either live or from a fixture.
    static func decodeRC003() async throws {
        try await withRC003Decoder { exchange in
            func output(_ id: Int?, _ bytes: Data) async throws {
                for event in try await exchange(id, bytes) {
                    if case let .button(button, pressed) = event {
                        print("\(button.rawValue) \(pressed ? "down" : "up")")
                        fflush(stdout)
                    }
                }
            }
            var ready = false
            while let line = readLine() {
                let row = try JSONDecoder().decode(CaptureRow.self, from: Data(line.utf8))
                switch row.event {
                case "ready":
                    guard !ready, row.vid == 0x2717, row.pid == 0x32b8 else { throw failure("Unexpected capture source.") }
                    ready = true
                case "report":
                    guard ready, let id = row.id, UInt8(exactly: id) != nil, let hex = row.hex, let bytes = CaptureRow.bytes(hex) else {
                        throw failure("Invalid HID capture record.")
                    }
                    try await output(id, bytes)
                case "disconnected", "end":
                    try await output(nil, Data())
                    return
                default: continue
                }
            }
            guard ready else { throw failure("Missing RC003 capture header.") }
            try await output(nil, Data())
        }
    }

    typealias DecodeReport = (Int?, Data) async throws -> [RemoteInput]

    static func withRC003Decoder(_ body: (DecodeReport) async throws -> Void) async throws {
        let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .remoteProvider)
        guard let identity = monitor.identities.first(where: {
            $0.bundleIdentifier == "xyz.arianet.RemoCon-macOS.Service.RC003Remote"
        }) else { throw failure("RC003 extension unavailable.") }
        let process = try await AppExtensionProcess(configuration: .init(appExtensionIdentity: identity))
        defer { process.invalidate() }
        let connection = try process.makeXPCConnection()
        defer { connection.invalidate() }
        connection.remoteObjectInterface = NSXPCInterface(with: HIDRemoteDecoderProtocol.self)
        connection.resume()
        let (version, metadata): (Int, Data) = try await request(connection, by: .now() + 5) {
            (provider: HIDRemoteDecoderProtocol, receive) in
            provider.describe { receive(.success(($0, $1))) }
        }
        let descriptor = try JSONDecoder().decode(ProviderDescriptor.self, from: metadata)
        guard version == 1, descriptor.model == "RC003", descriptor.capabilities.contains(.buttons) else {
            throw failure("Incompatible RC003 decoder.")
        }

        func exchange(_ id: Int?, bytes: Data) async throws -> [RemoteInput] {
            let data: Data = try await request(connection, by: .now() + 5) {
                (provider: HIDRemoteDecoderProtocol, receive) in
                let reply: (Data?, String?) -> Void = { result, error in
                    if let result, error == nil { receive(.success(result)) }
                    else { receive(.failure(failure(error ?? "Missing RC003 reply."))) }
                }
                if let id { provider.decode(reportID: id, bytes: bytes, reply: reply) }
                else { provider.endInput(reply: reply) }
            }
            return try JSONDecoder().decode([RemoteInput].self, from: data)
        }
        try await body(exchange)
    }
}

private struct CaptureRow: Decodable {
    let event: String
    let vid: Int?
    let pid: Int?
    let id: Int?
    let hex: String?

    static func bytes(_ hex: String) -> Data? {
        guard hex.utf8.count <= HIDReportBatch.maxReportBytes * 2, hex.utf8.count.isMultiple(of: 2), hex.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        var cursor = hex.startIndex
        var result = Data()
        while cursor < hex.endIndex {
            let end = hex.index(cursor, offsetBy: 2)
            guard let byte = UInt8(hex[cursor..<end], radix: 16) else { return nil }
            result.append(byte)
            cursor = end
        }
        return result
    }
}
