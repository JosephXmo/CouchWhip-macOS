import Foundation

/// Each record is an 8-bit HID report ID, a big-endian UInt32 byte count,
/// and exactly the bytes supplied by IOHID. Empty batches are heartbeats.
struct HIDReportBatch {
    static let maxReportBytes = 65_536
    static let maxReports = 256
    static let maxBatchBytes = 256 * 1024

    enum FormatError: Error { case limitExceeded, truncated }
    private(set) var bytes = Data()
    private(set) var count = 0

    mutating func append(id: UInt8, payload: UnsafeBufferPointer<UInt8>) throws {
        guard count < Self.maxReports, payload.count <= Self.maxReportBytes,
              bytes.count + 5 + payload.count <= Self.maxBatchBytes else { throw FormatError.limitExceeded }
        bytes.append(id)
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
        bytes.append(contentsOf: payload)
        count += 1
    }

    struct Report: Equatable {
        let id: UInt8
        let bytes: Data
    }

    static func unpack(_ data: Data) throws -> [Report] {
        guard data.count <= maxBatchBytes else { throw FormatError.limitExceeded }
        var result: [Report] = []
        var index = data.startIndex
        while index < data.endIndex {
            guard result.count < maxReports else { throw FormatError.limitExceeded }
            guard data.endIndex - index >= 5 else { throw FormatError.truncated }
            let id = data[index]
            let length = data[(index + 1)..<(index + 5)].reduce(0) { ($0 << 8) | Int($1) }
            guard length <= maxReportBytes else { throw FormatError.limitExceeded }
            index += 5
            guard length <= data.endIndex - index else { throw FormatError.truncated }
            result.append(Report(id: id, bytes: data.subdata(in: index..<(index + length))))
            index += length
        }
        return result
    }
}
