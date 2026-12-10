import ExtensionFoundation
import Foundation
import Core

@main
struct RC003Remote: AppExtension {
    @AppExtensionPoint.Bind
    var extensionPoint: AppExtensionPoint {
        AppExtensionPoint.Identifier(host: "xyz.arianet.RemoCon-macOS.Service", name: "remote-provider")
    }

    var configuration: some AppExtensionConfiguration {
        ConnectionHandler { (connection: NSXPCConnection) in
            connection.exportedInterface = NSXPCInterface(with: HIDRemoteDecoderProtocol.self)
            connection.exportedObject = Decoder()
            connection.resume()
            return true
        }
    }
}

private final class Decoder: NSObject, HIDRemoteDecoderProtocol {
    private let buttons: [UInt16: RemoteButton] = [
        0x4F: .right, 0x50: .left, 0x51: .down, 0x52: .up, 0x28: .select,
        0xF1: .back, 0x4A: .home, 0x80: .volumeUp, 0x81: .volumeDown,
        0x3E: .voice, 0x65: .menu, 0x35: .tv, 0x66: .power
    ]
    private var voice = ATVVVoiceDecoder()
    private var held: [RemoteButton] = []

    func describe(reply: @escaping (Int, Data) -> Void) {
        let descriptor = ProviderDescriptor(model: "RC003", buttons: Set(buttons.values), capabilities: [.buttons, .microphone])
        reply(1, (try? JSONEncoder().encode(descriptor)) ?? Data())
    }

    func decode(reportID: Int, bytes: Data, reply: @escaping (Data?, String?) -> Void) {
        guard reportID == 1 else {
            respond([], reply)
            return
        }
        // IOHID supplies the report ID separately. Captures on this Mac also include it in the bytes.
        let payload = bytes.count == 7 && bytes.first == 1 ? bytes.dropFirst() : bytes[...]
        guard payload.count == 6 else {
            reply(nil, "Invalid RC003 keyboard report length or prefix.")
            return
        }
        let data = Array(payload)
        var current: [RemoteButton] = []
        for i in stride(from: 0, to: 6, by: 2) {
            let usage = UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
            // HID array error usages do not describe a reliable current key state.
            if (1...3).contains(usage) { respond([], reply); return }
            if let button = buttons[usage], !current.contains(button) { current.append(button) }
        }
        update(current, reply)
    }

    func decodeGATT(characteristic: String, bytes: Data, afterGap: Bool, reply: @escaping (Data?, String?) -> Void) {
        if afterGap { voice.stop() }
        let samples = voice.notification(characteristic, bytes)
        respond(samples.isEmpty ? [] : [.microphone(samples: samples)], reply)
    }

    func endInput(reply: @escaping (Data?, String?) -> Void) {
        voice = ATVVVoiceDecoder()
        update([], reply)
    }

    private func update(_ current: [RemoteButton], _ reply: (Data?, String?) -> Void) {
        let releases = held.filter { !current.contains($0) }.map { RemoteInput.button($0, pressed: false) }
        let presses = current.filter { !held.contains($0) }.map { RemoteInput.button($0, pressed: true) }
        held = current
        respond(releases + presses, reply)
    }

    private func respond(_ events: [RemoteInput], _ reply: (Data?, String?) -> Void) {
        do { reply(try JSONEncoder().encode(events), nil) }
        catch { reply(nil, error.localizedDescription) }
    }
}
