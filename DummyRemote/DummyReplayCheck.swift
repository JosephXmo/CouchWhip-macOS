import Foundation
import Core

/// Checks the diagnostic fixture only. Real remotes may expose any subset of the capabilities.
struct DummyReplayCheck {
    static let buttons: [RemoteButton] = [.up, .down, .left, .right, .select, .back, .home, .playPause, .volumeUp, .volumeDown, .mute, .voice]
    let buttonPairs: Int
    let samples: Int
    let touchEvents: Int
    let motionEvents: Int
    let infraredEvents: Int

    init(descriptor: ProviderDescriptor, events: [RemoteInput]) throws {
        func require(_ condition: Bool, _ reason: String) throws {
            guard condition else { throw CocoaError(.coderReadCorrupt, userInfo: [NSLocalizedDescriptionKey: reason]) }
        }
        try require(descriptor.buttons == Set(DummyReplayCheck.buttons) &&
                    descriptor.capabilities == [.buttons, .microphone, .touchpad, .imu, .infraredReceive],
                    "Unexpected dummy capabilities.")

        var pressed: Set<RemoteButton> = []
        var released: Set<RemoteButton> = []
        var sampleCount = 0
        var touches: [RemoteInput] = []
        var motion: [RemoteInput] = []
        var infrared: [RemoteInput] = []
        for event in events {
            switch event {
            case let .button(button, down):
                if down {
                    try require(pressed.insert(button).inserted && !released.contains(button), "Duplicate button press.")
                } else {
                    try require(pressed.remove(button) != nil, "Release without a press.")
                    released.insert(button)
                }
            case let .microphone(frame):
                try require(pressed.contains(.voice) && frame.count == 160, "Unexpected microphone frame.")
                for sample in frame {
                    try require(sample == (sampleCount % 40 < 20 ? 4096 : -4096), "Unexpected PCM waveform.")
                    sampleCount += 1
                }
            case .touch: touches.append(event)
            case .motion: motion.append(event)
            case .infrared: infrared.append(event)
            @unknown default:
                throw CocoaError(.coderReadCorrupt, userInfo: [NSLocalizedDescriptionKey: "Unsupported input in the dummy replay."])
            }
        }
        try require(pressed.isEmpty && released == descriptor.buttons && sampleCount == 1600, "Incomplete button or microphone replay.")
        try require(touches == [.touch(contact: 0, phase: .began, x: 0.25, y: 0.5),
                                .touch(contact: 0, phase: .moved, x: 0.75, y: 0.5),
                                .touch(contact: 0, phase: .ended, x: 0.75, y: 0.5)], "Invalid touch gesture.")
        try require(motion == [.motion(acceleration: Vector3(0, 0, 9.81), angularVelocity: Vector3(0, 0.5, 0))], "Invalid IMU sample.")
        try require(infrared == [.infrared(pulsesMicroseconds: [2400, 600, 1200, 600, 600])], "Invalid IR envelope.")
        buttonPairs = released.count
        samples = sampleCount
        touchEvents = touches.count
        motionEvents = motion.count
        infraredEvents = infrared.count
    }
}
