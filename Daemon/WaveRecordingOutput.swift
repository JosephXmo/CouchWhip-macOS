import AVFAudio
import Foundation
import RemoConCore

/// The caller owns the URL. Each probe uses a fresh file in the agent's temporary directory.
final class WaveRecordingOutput: VoiceAudioOutput {
    private let url: URL
    private let format: AVAudioFormat
    private var file: AVAudioFile?

    init(url: URL) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: false) else {
            throw CocoaError(.fileWriteUnknown)
        }
        self.url = url
        self.format = format
    }

    func begin() throws {
        file = try AVAudioFile(forWriting: url, settings: format.settings,
                               commonFormat: .pcmFormatInt16, interleaved: false)
    }

    func write(_ samples: [Int16]) throws {
        guard let file, let count = AVAudioFrameCount(exactly: samples.count),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let channel = buffer.int16ChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
        buffer.frameLength = count
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { channel.update(from: base, count: source.count) }
        }
        try file.write(from: buffer)
    }

    func finish() {
        file?.close()
        file = nil
    }

    func verify(frames: Int) throws {
        let wave = try AVAudioFile(forReading: url)
        let format = wave.fileFormat
        guard file == nil, wave.length == frames, format.sampleRate == 16_000,
              format.channelCount == 1, format.commonFormat == .pcmFormatInt16 else {
            throw CocoaError(.coderReadCorrupt, userInfo: [
                NSLocalizedDescriptionKey: "Incomplete 16 kHz mono PCM recording."
            ])
        }
    }

    func abort() {
        finish()
        try? FileManager.default.removeItem(at: url)
    }
}
