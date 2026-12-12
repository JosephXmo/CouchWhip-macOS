import Core
import CoreAudio
import Foundation

/// Two independent synthetic remote sessions feeding the production audio graph.
@main
struct RouteAudioFixture {
    static func tone(_ frequency: Double) -> [Int16] {
        // Both tones contain whole cycles in a 20 ms chunk.
        (0..<320).map { Int16((6000 * sin(2 * .pi * frequency * Double($0) / 16000)).rounded()) }
    }

    static func inputGain(_ uid: String) throws -> Float {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var name: CFString = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        let status = withUnsafePointer(to: &name) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size),
                                       $0, &size, &device)
        }
        guard status == noErr, device != kAudioObjectUnknown else {
            throw NSError(domain: "CW.AudioFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing input device \(uid)"])
        }
        address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeInput, mElement: 0)
        var gain: Float = 0
        size = UInt32(MemoryLayout.size(ofValue: gain))
        let result = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &gain)
        guard result == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(result)) }
        guard gain > 0 else {
            throw NSError(domain: "CW.AudioFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(uid) is muted"])
        }
        return gain
    }

    static func run() async throws {
        let gains = try [inputGain("xyz.arianet.CouchWhip.Microphone"), inputGain("xyz.arianet.CouchWhip.SelectedVoice")]
        let suite = "CW.AudioFixture." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.featureUnsupported) }
        defer { defaults.removePersistentDomain(forName: suite) }
        let routing = VoiceRouting(defaults: defaults)
        let a = RemoteSessionID(deviceID: "fixture-A")
        let b = RemoteSessionID(deviceID: "fixture-B")
        let mixedA = MicrophoneOutput(feed: .mixed)
        let selectedA = SelectedVoiceOutput(session: a, routing: routing)
        let mixedB = MicrophoneOutput(feed: .mixed)
        let selectedB = SelectedVoiceOutput(session: b, routing: routing)
        let toneA = tone(400)
        let toneB = tone(1000)
        defer { mixedA.abort(); selectedA.abort(); mixedB.abort(); selectedB.abort() }
        routing.select(a.deviceID)
        try mixedA.begin(); try selectedA.begin()
        try mixedB.begin(); try selectedB.begin()
        let clock = ContinuousClock()
        let origin = clock.now
        for block in 0..<450 {
            try await clock.sleep(until: origin.advanced(by: .milliseconds(block * 20)), tolerance: .milliseconds(1))
            switch block {
            case 75: routing.select(b.deviceID)
            case 150: routing.select(nil)
            case 225: routing.select(a.deviceID)
            case 300: mixedA.abort(); selectedA.abort() // A disconnects while B remains active.
            case 375: routing.select(b.deviceID)
            default: break
            }
            if block < 300 { try mixedA.write(toneA); try selectedA.write(toneA) }
            try mixedB.write(toneB); try selectedB.write(toneB)
        }
        async let mixedEnd: Void = mixedB.finish()
        async let selectedEnd: Void = selectedB.finish()
        _ = try await (mixedEnd, selectedEnd)
        let report = try JSONEncoder().encode(gains)
        print(String(decoding: report, as: UTF8.self))
    }

    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
