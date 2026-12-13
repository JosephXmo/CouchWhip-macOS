import Foundation
import Core

extension RemoteProviderHost {
    /// Accepts the capture tool's JSONL from stdin, either live or from a fixture.
    static func decodeHID(catalog: ProviderCatalog, exportPCM: Bool = false) async throws {
        guard let header = readLine() else { throw failure("Missing HID capture header.") }
        let source = try JSONDecoder().decode(CaptureRow.self, from: Data(header.utf8))
        guard source.event == "ready", let vendorID = source.vid.flatMap(UInt16.init(exactly:)),
              let productID = source.pid.flatMap(UInt16.init(exactly:)) else { throw failure("Invalid HID capture header.") }
        // The original capture tool recorded BLE devices exclusively and omitted transport.
        let device = HIDDeviceIdentity(vendorID: vendorID, productID: productID, transport: source.transport ?? "Bluetooth Low Energy")
        try await withDecoder(for: device, catalog: catalog) { _, descriptor, exchange in
            if exportPCM && !descriptor.capabilities.contains(.microphone) { throw failure("Decoder has no microphone.") }
            func output(_ packet: DecoderPacket) async throws {
                for event in try await exchange(packet) {
                    if exportPCM {
                        if case let .microphone(samples) = event {
                            let pcm = samples.map { $0.littleEndian }
                            try pcm.withUnsafeBytes { try FileHandle.standardOutput.write(contentsOf: Data($0)) }
                        }
                        continue
                    }
                    if case let .button(button, pressed) = event {
                        print("\(button.rawValue) \(pressed ? "down" : "up")")
                        fflush(stdout)
                    }
                }
            }
            while let line = readLine() {
                let row = try JSONDecoder().decode(CaptureRow.self, from: Data(line.utf8))
                switch row.event {
                case "ready" where exportPCM && row.vid == nil: continue
                case "ready": throw failure("Duplicate capture header.")
                case "notification" where exportPCM:
                    // CoreBluetooth may retain its previous value after a failed read.
                    // Only a subsequent successful callback may restart a stream.
                    if let error = row.error, !error.isEmpty {
                        try await output(.gatt("", Data(), gap: true))
                        continue
                    }
                    guard let uuid = row.uuid, let hex = row.hex, let bytes = CaptureRow.bytes(hex) else {
                        throw failure("Invalid GATT capture record.")
                    }
                    try await output(.gatt(uuid, bytes, gap: false))
                case "gap" where exportPCM:
                    try await output(.gatt("", Data(), gap: true))
                case "report":
                    guard let id = row.id, UInt8(exactly: id) != nil, let hex = row.hex, let bytes = CaptureRow.bytes(hex) else {
                        throw failure("Invalid HID capture record.")
                    }
                    try await output(.hid(id, bytes))
                case "disconnected", "disconnect", "end":
                    try await output(.end)
                    return
                default: continue
                }
            }
            try await output(.end)
        }
    }

    enum DecoderPacket {
        case hid(Int, Data)
        case gatt(String, Data, gap: Bool)
        case end
    }

    typealias DecodeReport = (DecoderPacket) async throws -> [RemoteInput]

    static func withDecoder(for device: HIDDeviceIdentity, catalog: ProviderCatalog,
                            _ body: (String, ProviderDescriptor, @escaping DecodeReport) async throws -> Void) async throws {
        let entry = try catalog.select(.hidDecoder, device: device)
        var driver: NSObject? = try ModelDriverRuntime.load(entry)
        var caught: Error?
        do {
            guard let provider = driver as? HIDRemoteDecoderProtocol else {
                throw diagnostics(for: entry).failure("The model driver principal class does not implement HID decoding.")
            }
            let version: Int
            let metadata: Data
            do {
                (version, metadata) = try await invoke(provider, by: .now() + 5) { decoder, receive in
                    decoder.describe { receive(.success(($0, $1))) }
                }
            } catch { throw diagnostics(for: entry).failure("The driver did not complete its handshake.", cause: error) }
            let descriptor = try JSONDecoder().decode(ProviderDescriptor.self, from: metadata)
            guard version == 1, descriptor.capabilities.contains(.buttons) else {
                throw self.failure("Incompatible HID decoder.")
            }
            func exchange(_ packet: DecoderPacket) async throws -> [RemoteInput] {
                let data: Data = try await invoke(provider, by: .now() + 5) { decoder, receive in
                    let reply: (Data?, String?) -> Void = { result, error in
                        if let result, error == nil { receive(.success(result)) }
                        else { receive(.failure(self.failure(error ?? "Missing HID decoder reply."))) }
                    }
                    switch packet {
                    case let .hid(id, bytes): decoder.decode(reportID: id, bytes: bytes, reply: reply)
                    case let .gatt(uuid, bytes, gap):
                        guard let decode = decoder.decodeGATT else {
                            receive(.failure(self.failure("Provider does not implement GATT decoding.")))
                            return
                        }
                        decode(uuid, bytes, gap, reply)
                    case .end: decoder.endInput(reply: reply)
                    }
                }
                return try JSONDecoder().decode([RemoteInput].self, from: data)
            }
            try await body(entry.identifier, descriptor, exchange)
        } catch {
            caught = error
        }
        driver = nil
        _ = ModelDriverRuntime.unload(entry)
        if let caught { throw caught }
    }
}

private struct CaptureRow: Decodable {
    let event: String
    let transport: String?
    let vid: Int?
    let pid: Int?
    let id: Int?
    let uuid: String?
    let error: String?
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
