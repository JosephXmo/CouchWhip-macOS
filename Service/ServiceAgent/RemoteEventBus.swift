import Foundation
import Core

final class RemoteEventBus {
    typealias Send = (RemoteEventFrame, @escaping () -> Void) -> Void

    private final class Subscriber {
        let send: Send
        let disconnect: () -> Void
        var pending: [RemoteEventFrame] = []
        var sending = false
        init(send: @escaping Send, disconnect: @escaping () -> Void) {
            self.send = send
            self.disconnect = disconnect
        }
    }

    private let queue = DispatchQueue(label: "xyz.arianet.couchwhip.event-state")
    private let epoch = UUID()
    private let capacity: Int
    private var sequence: UInt64 = 0
    private var devices: [RemoteSessionID: RemoteDeviceState] = [:]
    private var subscribers: [UUID: Subscriber] = [:]

    private let onChange: (RemoteEventFrame.Change) -> Void

    init(capacity: Int = 128, onChange: @escaping (RemoteEventFrame.Change) -> Void = { _ in }) {
        self.capacity = capacity
        self.onChange = onChange
    }

    func subscribe(_ id: UUID, send: @escaping Send, disconnect: @escaping () -> Void) -> Bool {
        queue.sync {
            guard subscribers[id] == nil else { return false }
            let subscriber = Subscriber(send: send, disconnect: disconnect)
            subscribers[id] = subscriber
            enqueue(.init(epoch: epoch, sequence: sequence, change: .snapshot(Array(devices.values))), for: id, subscriber)
            return true
        }
    }

    func remove(_ id: UUID) {
        queue.sync { _ = subscribers.removeValue(forKey: id) }
    }

    func publish(_ change: RemoteEventFrame.Change) {
        queue.sync {
            guard RemoteDeviceView.apply(change, to: &devices) else { return }
            onChange(change)
            sequence += 1
            let frame = RemoteEventFrame(epoch: epoch, sequence: sequence, change: change)
            for (id, subscriber) in subscribers {
                enqueue(frame, for: id, subscriber)
            }
        }
    }

    private func enqueue(_ frame: RemoteEventFrame, for id: UUID, _ subscriber: Subscriber) {
        guard subscriber.pending.count < capacity else {
            subscribers.removeValue(forKey: id)
            DispatchQueue.global().async { subscriber.disconnect() }
            return
        }
        subscriber.pending.append(frame)
        deliverNext(id, subscriber)
    }

    private func deliverNext(_ id: UUID, _ subscriber: Subscriber) {
        guard !subscriber.sending, !subscriber.pending.isEmpty else { return }
        let frame = subscriber.pending.removeFirst()
        subscriber.sending = true
        DispatchQueue.global().async {
            subscriber.send(frame) {
                self.queue.async {
                    guard self.subscribers[id] === subscriber else { return }
                    subscriber.sending = false
                    self.deliverNext(id, subscriber)
                }
            }
        }
    }
}

final class RemoteEventListener: NSObject, NSXPCListenerDelegate {
    let bus: RemoteEventBus
    init(bus: RemoteEventBus) { self.bus = bus }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let subscription = EventSubscription(bus: bus, connection: connection)
        connection.exportedInterface = NSXPCInterface(with: RemoteEventSubscription.self)
        connection.remoteObjectInterface = NSXPCInterface(with: RemoteEventReceiver.self)
        connection.exportedObject = subscription
        connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
        connection.invalidationHandler = { [bus, id = subscription.id] in bus.remove(id) }
        connection.resume()
        return true
    }
}

private final class EventSubscription: NSObject, RemoteEventSubscription {
    let id = UUID()
    let bus: RemoteEventBus
    weak var connection: NSXPCConnection?

    init(bus: RemoteEventBus, connection: NSXPCConnection) {
        self.bus = bus
        self.connection = connection
    }

    func subscribe(version: Int, reply: @escaping (Bool) -> Void) {
        guard version == RemoteEventEndpoint.version, let connection else { reply(false); return }
        let disconnect: () -> Void = { [weak connection] in connection?.invalidate() }
        let accepted = bus.subscribe(id, send: { [weak connection] frame, acknowledge in
            guard let receiver = connection?.remoteObjectProxyWithErrorHandler({ _ in disconnect() }) as? RemoteEventReceiver,
                  let data = try? JSONEncoder().encode(frame) else { disconnect(); return }
            receiver.receive(data, reply: acknowledge)
        }, disconnect: disconnect)
        reply(accepted)
    }
}
