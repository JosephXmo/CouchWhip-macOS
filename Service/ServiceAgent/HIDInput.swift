import ExtensionFoundation
import Foundation
import Core

extension RemoteProviderHost {
    /// Accepts the capture tool's JSONL from stdin, either live or from a fixture.
    static func decodeHID(catalog: ProviderCatalog) async throws {
        guard let header = readLine() else { throw failure("Missing HID capture header.") }
        let source = try JSONDecoder().decode(CaptureRow.self, from: Data(header.utf8))
        guard source.event == "ready", let vendorID = source.vid.flatMap(UInt16.init(exactly:)),
              let productID = source.pid.flatMap(UInt16.init(exactly:)) else { throw failure("Invalid HID capture header.") }
        // The original capture tool recorded BLE devices exclusively and omitted transport.
        let device = HIDDeviceIdentity(vendorID: vendorID, productID: productID, transport: source.transport ?? "Bluetooth Low Energy")
        try await withDecoder(for: device, catalog: catalog) { _, _, exchange in
            func output(_ id: Int?, _ bytes: Data) async throws {
                for event in try await exchange(id, bytes) {
                    if case let .button(button, pressed) = event {
                        print("\(button.rawValue) \(pressed ? "down" : "up")")
                        fflush(stdout)
                    }
                }
            }
            while let line = readLine() {
                let row = try JSONDecoder().decode(CaptureRow.self, from: Data(line.utf8))
                switch row.event {
                case "ready": throw failure("Duplicate capture header.")
                case "report":
                    guard let id = row.id, UInt8(exactly: id) != nil, let hex = row.hex, let bytes = CaptureRow.bytes(hex) else {
                        throw failure("Invalid HID capture record.")
                    }
                    try await output(id, bytes)
                case "disconnected", "end":
                    try await output(nil, Data())
                    return
                default: continue
                }
            }
            try await output(nil, Data())
        }
    }

    typealias DecodeReport = (Int?, Data) async throws -> [RemoteInput]

    static func withDecoder(for device: HIDDeviceIdentity, catalog: ProviderCatalog, onDecoderLost: @escaping () -> Void = {},
                            _ body: (String, ProviderDescriptor, DecodeReport) async throws -> Void) async throws {
        let entry = try catalog.select(.hidDecoder, device: device)
        let identity = try await identity(for: entry)
        let process = try await AppExtensionProcess(configuration: .init(appExtensionIdentity: identity))
        defer { process.invalidate() }
        let connection = try process.makeXPCConnection()
        defer { connection.invalidate() }
        connection.remoteObjectInterface = NSXPCInterface(with: HIDRemoteDecoderProtocol.self)
        connection.interruptionHandler = onDecoderLost
        connection.invalidationHandler = onDecoderLost
        connection.resume()
        let (version, metadata): (Int, Data) = try await request(connection, by: .now() + 5) {
            (provider: HIDRemoteDecoderProtocol, receive) in
            provider.describe { receive(.success(($0, $1))) }
        }
        let descriptor = try JSONDecoder().decode(ProviderDescriptor.self, from: metadata)
        guard version == 1, descriptor.capabilities.contains(.buttons) else {
            throw failure("Incompatible HID decoder.")
        }

        func exchange(_ id: Int?, bytes: Data) async throws -> [RemoteInput] {
            let data: Data = try await request(connection, by: .now() + 5) {
                (provider: HIDRemoteDecoderProtocol, receive) in
                let reply: (Data?, String?) -> Void = { result, error in
                    if let result, error == nil { receive(.success(result)) }
                    else { receive(.failure(failure(error ?? "Missing HID decoder reply."))) }
                }
                if let id { provider.decode(reportID: id, bytes: bytes, reply: reply) }
                else { provider.endInput(reply: reply) }
            }
            return try JSONDecoder().decode([RemoteInput].self, from: data)
        }
        try await body(entry.identifier, descriptor, exchange)
    }
}

private struct CaptureRow: Decodable {
    let event: String
    let transport: String?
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
