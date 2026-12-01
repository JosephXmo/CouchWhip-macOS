import Foundation
import XCTest

final class HIDReportBatchTests: XCTestCase {
    func testMixedIDsLengthsAndUnmodifiedPrefixes() throws {
        let reports: [HIDReportBatch.Report] = [
            .init(id: 1, bytes: Data([1, 0, 0, 0x52, 0, 0, 0])),
            .init(id: 6, bytes: Data(repeating: 0xfe, count: 120)),
            .init(id: 0, bytes: Data()),
            .init(id: 1, bytes: Data(repeating: 0, count: 6)),
            .init(id: 8, bytes: Data([8, 8, 1])),
        ]
        var batch = HIDReportBatch()
        for report in reports {
            try Array(report.bytes).withUnsafeBufferPointer { try batch.append(id: report.id, payload: $0) }
        }
        XCTAssertEqual(batch.bytes.prefix(5), Data([1, 0, 0, 0, 7]))
        XCTAssertEqual(try HIDReportBatch.unpack(batch.bytes), reports)
        XCTAssertEqual(try HIDReportBatch.unpack(Data()), [])
    }

    func testRejectsInvalidLengthsAndBounds() throws {
        for malformed in [Data([1, 0]), Data([1, 0, 0, 0, 2, 7]), Data([3, 0xff, 0xff, 0xff, 0xff])] {
            XCTAssertThrowsError(try HIDReportBatch.unpack(malformed))
        }
        var full = HIDReportBatch()
        for _ in 0..<HIDReportBatch.maxReports {
            try full.append(id: 1, payload: .init(start: nil, count: 0))
        }
        let original = full.bytes
        XCTAssertThrowsError(try full.append(id: 2, payload: .init(start: nil, count: 0)))
        XCTAssertEqual(full.bytes, original)
        XCTAssertThrowsError(try HIDReportBatch.unpack(original + Data(repeating: 0, count: 5)))
        var large = HIDReportBatch()
        let payload = [UInt8](repeating: 9, count: HIDReportBatch.maxReportBytes)
        for _ in 0..<3 {
            try payload.withUnsafeBufferPointer { try large.append(id: 255, payload: $0) }
        }
        XCTAssertThrowsError(try payload.withUnsafeBufferPointer { try large.append(id: 255, payload: $0) })
        XCTAssertEqual(try HIDReportBatch.unpack(large.bytes).last?.bytes.count, payload.count)
    }
}
