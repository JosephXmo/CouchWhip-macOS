import Foundation
import RemoConCore
import XCTest

final class DummyProviderTests: XCTestCase {
    private let descriptor = ProviderDescriptor(
        model: "test", buttons: Set(DummyReplayCheck.buttons),
        capabilities: [.buttons, .microphone, .touchpad, .imu, .infraredReceive]
    )

    func testRejectsReleaseWithoutPress() {
        XCTAssertThrowsError(try DummyReplayCheck(descriptor: descriptor, events: [.button(.back, pressed: false)])) {
            XCTAssertEqual($0.localizedDescription, "Release without a press.")
        }
    }

    func testRejectsSilenceDuringVoicePress() {
        let events: [RemoteInput] = [.button(.voice, pressed: true), .microphone(samples: Array(repeating: 0, count: 160))]
        XCTAssertThrowsError(try DummyReplayCheck(descriptor: descriptor, events: events)) {
            XCTAssertEqual($0.localizedDescription, "Unexpected PCM waveform.")
        }
    }
}
