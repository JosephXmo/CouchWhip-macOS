// Build alongside AdapterConnection.swift, ExternalAdapterListener.swift and ExternalAdapterTrust.swift.
import Darwin
import Foundation

@main
private enum AdapterTransportCheck {
    static func main() throws {
        let id = "org.example.player"
        let key = Data(0..<32)
        let client = Data(32..<64).base64EncodedString()
        let server = Data(64..<96).base64EncodedString()
        let challenge = ExternalAdapterTrust.transcript(role: "server", id: id, client: client, server: server)
        let response = ExternalAdapterTrust.transcript(role: "client", id: id, client: client, server: server)
        precondition(ExternalAdapterTrust.verify("gMLUDsx0AKQmXqdRISnC8Z23bZE579J0PodoZgbPTb8=", key: key, message: challenge))
        precondition(ExternalAdapterTrust.verify("Plh/udZbU8HzQdt+Ui2naK7Fu0KiESKKnocVYhDnCAI=", key: key, message: response))
        precondition(ExternalAdapterTrust.identity(id: id, key: key) != ExternalAdapterTrust.identity(id: id, key: Data(1...32)))

        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw ExternalAdapterListener.posixError() }
        let sender = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let recipient = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        var sendLimit: Int32 = 2_048
        guard setsockopt(sender.fileDescriptor, SOL_SOCKET, SO_SNDBUF, &sendLimit,
                         socklen_t(MemoryLayout.size(ofValue: sendLimit))) == 0 else { throw ExternalAdapterListener.posixError() }
        let queue = DispatchQueue(label: "cw.test.adapter-close")
        let link = try AdapterConnection(endpoint: sender, queue: queue, receive: { _ in }, lost: { _ in })
        let cancels = (0..<64).map {
            ["type": "cancel", "invocation": String($0), "action": String(repeating: "x", count: 700)]
        }
        queue.sync { link.close(cancelling: cancels) }
        // The peer starts reading after close() returns, forcing at least one short write or EAGAIN.
        let bytes = try recipient.readToEnd() ?? Data()
        let received = try bytes.split(separator: 10).map { try JSONDecoder().decode([String:String].self, from: $0) }
        precondition(received == cancels)
        print("Adapter HMAC vectors, enrollment identity and ordered cancellation under backpressure passed.")
    }
}
