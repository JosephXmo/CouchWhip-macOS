import Foundation
import RemoConCore
import Testing

struct HIDKeyboardReportTests {
    @Test func voiceAndModifierEdgesProduceEightByteReports() throws {
        var report = HIDKeyboardReport()
        try report.set(0xE1, pressed: true)
        try report.set(0x68, pressed: true)
        try report.set(0x68, pressed: true)
        #expect(report.bytes == Data([2, 0, 0x68, 0, 0, 0, 0, 0]))
        try report.set(0x68, pressed: false)
        #expect(report.bytes == Data([2, 0, 0, 0, 0, 0, 0, 0]))
        try report.set(0xE1, pressed: false)
        #expect(report.bytes == Data(repeating: 0, count: 8))
    }

    @Test func seventhKeyRollsOverAndRecoversWithoutLosingHeldKeys() throws {
        var report = HIDKeyboardReport()
        for key: UInt8 in 4...10 { try report.set(key, pressed: true) }
        #expect(report.bytes == Data([0, 0, 1, 1, 1, 1, 1, 1]))
        try report.set(5, pressed: false)
        #expect(report.bytes == Data([0, 0, 4, 6, 7, 8, 9, 10]))
        #expect(throws: SessionError.invalidKey) { try report.set(0xFF, pressed: true) }
    }
}
