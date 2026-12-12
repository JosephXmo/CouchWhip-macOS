import AVFAudio
import AudioToolbox
import CoreAudio
import Foundation
import Core

/// Output-only graph explicitly bound to the HAL loopback device.
final class MicrophoneOutput: VoiceAudioOutput {
    enum Feed: String {
        case mixed = "xyz.arianet.CouchWhip.AgentFeed"
        case selected = "xyz.arianet.CouchWhip.SelectedVoice.AgentFeed"
    }
    private let feed: Feed
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    private var device = AudioDeviceID(kAudioObjectUnknown)
    private var queuedFrames = 0
    private var tailFrames: UInt32 = 0

    init(feed: Feed = .mixed) {
        self.feed = feed
        engine.attach(player)
    }

    // Core Audio applies this gain to queued as well as newly arriving samples.
    func setAudible(_ enabled: Bool) { player.volume = enabled ? 1 : 0 }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    func begin() throws {
        abort()
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var uid: CFString = feed.rawValue as CFString
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        try withUnsafePointer(to: &uid) {
            try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), $0, &size, &device))
        }
        guard device != kAudioObjectUnknown else {
            throw NSError(domain: "CW.Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing CW audio device: " + feed.rawValue])
        }
        try engine.outputNode.withAudioUnit { output in
            guard let output else { throw CocoaError(.featureUnsupported) }
            try check(AudioUnitSetProperty(output, kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global, 0, &device, size))
        }
        func frames(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) throws -> UInt32 {
            var property = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var result: UInt32 = 0, count: UInt32 = 4
            try check(AudioObjectGetPropertyData(device, &property, 0, nil, &count, &result))
            return result
        }
        // The paired input reports a fixed 2048-frame loopback delay.
        tailFrames = 2048 + (try frames(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal))
        try engine.connectNode(player, to: engine.mainMixerNode, format: format)
        try engine.start()
    }

    func write(_ samples: [Int16]) throws {
        guard !samples.isEmpty else { return }
        guard engine.isRunning, let count = UInt32(exactly: samples.count),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let data = buffer.floatChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
        buffer.frameLength = count
        for (i, value) in samples.enumerated() { data[i] = Float(value) / 32768 }
        player.scheduleBuffer(buffer)
        queuedFrames += samples.count
        if !player.isPlaying && queuedFrames >= 960 { try player.playAudio() }
    }

    func finish() async throws {
        defer { abort() }
        guard engine.isRunning else { throw CocoaError(.fileWriteUnknown) }
        guard queuedFrames > 0 else { return }
        let count = max(1, tailFrames)
        guard let tail = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let data = tail.floatChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
        tail.frameLength = count
        data.update(repeating: 0, count: Int(count))
        let (events, signal) = AsyncStream<Bool>.makeStream()
        player.scheduleBuffer(tail, completionCallbackType: .dataPlayedBack) { _ in
            signal.yield(true)
            signal.finish()
        }
        if !player.isPlaying { try player.playAudio() }
        let timeout = DispatchWorkItem { signal.finish() }
        let played = player.lastRenderTime.flatMap { player.playerTime(forNodeTime: $0) }?.sampleTime ?? 0
        let remaining = max(0, Int64(queuedFrames) - played) + Int64(tailFrames)
        DispatchQueue.global().asyncAfter(deadline: .now() + Double(remaining) / 16_000 + 2, execute: timeout)
        defer { timeout.cancel() }
        for await _ in events { return }
        throw CocoaError(.fileWriteUnknown)
    }

    func abort() {
        player.stop()
        engine.stop()
        queuedFrames = 0
    }
}
