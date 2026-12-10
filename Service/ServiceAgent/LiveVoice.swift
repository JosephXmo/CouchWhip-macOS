import Core
import CoreBluetooth
import Foundation

enum LiveVoice {
    static func run(input: ATVVInput, session: RemoteSessionID, adapters: AdapterHost, routing: VoiceRouting,
                    decode: RemoteProviderHost.DecodeReport, status: @escaping (String) async -> Void) async {
        let mixed = MicrophoneOutput(feed: .mixed)
        var selected: SelectedVoiceDelivery?
        var active = false
        func abort() async {
            mixed.abort()
            adapters.closeMicrophoneGesture(session)
            await selected?.stop()
            selected = nil
            active = false
        }

        func sendSelected(_ event: SelectedVoiceDelivery.Event) async {
            if let delivery = selected, !delivery.send(event) {
                await delivery.stop()
                selected = nil
                await status("Selected voice queue overflow; waiting for the next utterance.")
            }
        }

        var capable = false
        var frames = 0
        for await event in input.events {
            if Task.isCancelled { break }
            do {
                switch event {
                case let .status(text): await status(text)
                case let .reset(text):
                    await abort()
                    capable = false
                    _ = try await decode(.gatt("", Data(), gap: true))
                    await status(text)
                case let .value(uuid, bytes):
                    let events = try await decode(.gatt(uuid, bytes, gap: false))
                    if uuid == ATVVInput.control.uuidString {
                        let packet = Array(bytes)
                        switch packet.first {
                        case 0x0b:
                            capable = packet.count >= 7 && packet[1] == 1 && packet[4] & 2 != 0 &&
                                (packet[5] != 0 || packet[6] != 0)
                            await status(capable ? "Voice ready" : "Unsupported audio format")
                        case 0x04:
                            if active { await abort() }
                            guard capable, packet.count >= 3, packet[2] == 2 else { continue }
                            try mixed.begin()
                            if selected == nil {
                                selected = SelectedVoiceDelivery(output: SelectedVoiceOutput(session: session, routing: routing),
                                                                 status: status)
                            }
                            let plan = adapters.prepareMicrophone(session)
                            await sendSelected(.begin(start: plan.begin, finish: plan.finish))
                            active = true
                            frames = 0
                            await status("Receiving voice")
                        case 0x00 where active:
                            adapters.closeMicrophoneGesture(session)
                            await sendSelected(.end)
                            try await mixed.finish()
                            active = false
                            await status("Mixed delivered · \(frames) samples")
                        case 0x0a: await abort()
                        default: break
                        }
                    } else if active {
                        for case let .microphone(samples) in events {
                            try mixed.write(samples)
                            await sendSelected(.samples(samples))
                            frames += samples.count
                        }
                    }
                }
            } catch { await abort(); await status("Voice: " + error.localizedDescription) }
        }
        await abort()
        input.stop()
    }
}
