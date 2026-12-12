import Foundation

public enum RemoteEventEndpoint {
    public static let machServiceName = "9SC32G83UR.xyz.arianet.couchwhip.events"
    public static let version = 1
}

@objc(CouchWhipEventSubscription)
public protocol RemoteEventSubscription {
    func subscribe(version: Int, reply: @escaping (Bool) -> Void)
}

@objc(CouchWhipEventReceiver)
public protocol RemoteEventReceiver {
    /// Acknowledge after applying the frame. At most one frame is in flight.
    func receive(_ frame: Data, reply: @escaping () -> Void)
}

public struct RemoteDeviceState: Codable, Equatable, Identifiable, Sendable {
    public let id: RemoteSessionID
    public let name: String?
    public var driverID: String?
    public var descriptor: ProviderDescriptor?
    public var pressedButtons: Set<RemoteButton> = []

    public init(id: RemoteSessionID, name: String?) {
        self.id = id
        self.name = name
    }
}

public struct RemoteEventFrame: Codable, Equatable, Sendable {
    public enum Change: Codable, Equatable, Sendable {
        case snapshot([RemoteDeviceState])
        case sessionBegan(RemoteDeviceState)
        case driverReady(RemoteSessionID, String, ProviderDescriptor)
        case buttonDown(RemoteSessionID, RemoteButton)
        case buttonUp(RemoteSessionID, RemoteButton)
        case sessionEnded(RemoteSessionID, reason: String)
    }

    public let epoch: UUID
    public let sequence: UInt64
    public let change: Change

    public init(epoch: UUID, sequence: UInt64, change: Change) {
        self.epoch = epoch
        self.sequence = sequence
        self.change = change
    }
}

/// One replica per connection. A new subscription always starts with a fresh replica.
public struct RemoteDeviceView: Sendable {
    public private(set) var epoch: UUID?
    public private(set) var sequence: UInt64 = 0
    public private(set) var devices: [RemoteSessionID: RemoteDeviceState] = [:]

    public init() {}

    public mutating func apply(_ frame: RemoteEventFrame) throws {
        switch frame.change {
        case .snapshot(let states):
            guard epoch == nil else { throw CocoaError(.coderInvalidValue) }
            var initial: [RemoteSessionID: RemoteDeviceState] = [:]
            for state in states {
                guard initial.updateValue(state, forKey: state.id) == nil else { throw CocoaError(.coderInvalidValue) }
            }
            devices = initial
        default:
            guard frame.epoch == epoch, sequence < UInt64.max, frame.sequence == sequence + 1,
                  Self.apply(frame.change, to: &devices) else { throw CocoaError(.coderInvalidValue) }
        }
        epoch = frame.epoch
        sequence = frame.sequence
    }

    /// Agent and panel use identical state transitions. Duplicate edges and stale sessions do not advance the bus.
    @discardableResult
    public static func apply(_ change: RemoteEventFrame.Change, to devices: inout [RemoteSessionID: RemoteDeviceState]) -> Bool {
        switch change {
        case let .sessionBegan(state):
            guard devices[state.id] == nil else { return false }
            devices[state.id] = state
        case let .driverReady(id, driver, descriptor):
            guard var device = devices[id], device.driverID != driver || device.descriptor != descriptor else { return false }
            device.driverID = driver
            device.descriptor = descriptor
            device.pressedButtons.formIntersection(descriptor.buttons)
            devices[id] = device
        case let .buttonDown(id, button):
            return devices[id]?.descriptor?.buttons.contains(button) == true && devices[id]?.pressedButtons.insert(button).inserted == true
        case let .buttonUp(id, button):
            return devices[id]?.pressedButtons.remove(button) != nil
        case let .sessionEnded(id, _):
            return devices.removeValue(forKey: id) != nil
        case .snapshot: return false
        }
        return true
    }
}
