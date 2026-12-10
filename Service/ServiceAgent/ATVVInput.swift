import CoreBluetooth
import Foundation

/// A round compares every connected ATVV candidate before accepting a serial-number match.
struct ATVVIdentityRound {
    let candidates: Set<UUID>
    private(set) var serials: [UUID: String] = [:]

    init(candidates: Set<UUID>) { self.candidates = candidates }

    static func exact(_ deviceID: String, among candidates: Set<UUID>) -> UUID? {
        guard deviceID.hasPrefix("hid:"), let uuid = UUID(uuidString: String(deviceID.dropFirst(4))),
              candidates.contains(uuid) else { return nil }
        return uuid
    }

    static func serial(_ string: String?) -> String? {
        let padding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0"))
        guard let value = string?.trimmingCharacters(in: padding), !value.isEmpty else { return nil }
        return value
    }

    mutating func record(_ id: UUID, serial: String?) {
        if candidates.contains(id) { serials[id] = Self.serial(serial) ?? "" }
    }

    var complete: Bool { serials.count == candidates.count }

    func match(_ serial: String?, connected: Set<UUID>) -> UUID? {
        guard connected == candidates, complete, !serials.values.contains(""),
              let serial = Self.serial(serial) else { return nil }
        let matches = serials.filter { $0.value == serial }
        return matches.count == 1 ? matches.first?.key : nil
    }
}

/// Avoid duplicate delivery when two independent HID leases are resolving concurrently.
final class ATVVPeerClaims {
    private let lock = NSLock()
    private var owners: [UUID: UUID] = [:]

    func claim(_ peer: UUID, for lease: UUID) -> Bool {
        lock.withLock {
            if let owner = owners[peer], owner != lease { return false }
            owners[peer] = lease
            return true
        }
    }

    func release(_ peer: UUID, for lease: UUID) {
        lock.withLock { if owners[peer] == lease { owners.removeValue(forKey: peer) } }
    }
}

/// One peripheral per acquired HID session; callbacks and teardown share one queue.
final class ATVVInput: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    enum Event { case value(String, Data), reset(String), status(String) }
    static let suffix = "-5A21-4F05-BC7D-AF01F617B664"
    static let service = CBUUID(string: "AB5E0001" + suffix)
    static let command = CBUUID(string: "AB5E0002" + suffix)
    static let audio = CBUUID(string: "AB5E0003" + suffix)
    static let control = CBUUID(string: "AB5E0004" + suffix)
    private static let deviceInformation = CBUUID(string: "180A")
    private static let serialNumber = CBUUID(string: "2A25")
    private static let claims = ATVVPeerClaims()

    let events: AsyncStream<Event>
    private let output: AsyncStream<Event>.Continuation
    private let queue = DispatchQueue(label: "CW.ATVV")
    private let info: CapturedHIDDevice
    private let lease = UUID()
    private var central: CBCentralManager?
    private var peer: CBPeripheral?
    /// Once verified, all reconnects of this HID lease target this same BLE peer.
    private var verifiedID: UUID?
    private var probes: [UUID: CBPeripheral] = [:]
    private var round: ATVVIdentityRound?
    private var command: CBCharacteristic?
    private var subscriptions: Set<CBUUID> = []
    private var requested = false
    private var stopped = false
    private var timer: DispatchWorkItem?

    init(info: CapturedHIDDevice) {
        self.info = info
        (events, output) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(512))
        super.init()
        queue.async { self.startCentral() }
    }

    private func startCentral() {
        guard !stopped else { return }
        central = CBCentralManager(delegate: self, queue: queue)
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.clearLinks()
            self.output.finish()
        }
    }

    private func clearLinks() {
        timer?.cancel()
        timer = nil
        central?.delegate = nil
        if let peer {
            Self.claims.release(peer.identifier, for: lease)
            detach(peer)
        }
        for p in probes.values { detach(p) }
        probes.removeAll()
        round = nil
        peer = nil
        command = nil
        central = nil
        subscriptions.removeAll()
        requested = false
    }

    private func detach(_ p: CBPeripheral) {
        p.delegate = nil
        if central?.state == .poweredOn, p.state != .disconnected { central?.cancelPeripheralConnection(p) }
    }

    private func later(_ seconds: Double, _ body: @escaping () -> Void) {
        timer?.cancel()
        let work = DispatchWorkItem(block: body)
        timer = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func emit(_ event: Event) {
        if case .dropped = output.yield(event) { reset("ATVV event buffer overrun") }
    }

    private func reset(_ reason: String) {
        clearLinks()
        enqueueReset(reason)
    }

    private func enqueueReset(_ reason: String) {
        guard !stopped else { return }
        // The retained prefix is contiguous. Never enqueue new audio before its reset marker.
        switch output.yield(.reset(reason)) {
        case .dropped: later(0.1) { [weak self] in self?.enqueueReset(reason) }
        case .enqueued: later(2) { [weak self] in self?.startCentral() }
        case .terminated: stopped = true
        @unknown default: stopped = true
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard !stopped, central === self.central else { return }
        if central.state == .poweredOn { find() }
        else if peer != nil || round != nil { reset("Bluetooth unavailable (\(central.state.rawValue))") }
        else { emit(.status("Waiting for Bluetooth (\(central.state.rawValue))")) }
    }

    private func find() {
        guard !stopped, let central, central.state == .poweredOn, peer == nil, round == nil else { return }
        let candidates = central.retrieveConnectedPeripherals(withServices: [Self.service])
        let ids = Set(candidates.map(\.identifier))
        if let exact = verifiedID ?? ATVVIdentityRound.exact(info.deviceID, among: ids) {
            if let target = candidates.first(where: { $0.identifier == exact }) {
                bind(target, connected: false)
            } else {
                later(2) { [weak self] in self?.find() }
                emit(.status("Waiting for the verified ATVV peripheral"))
            }
            return
        }
        guard !ids.isEmpty, ATVVIdentityRound.serial(info.serialNumber) != nil else {
            later(2) { [weak self] in self?.find() }
            emit(.status("Waiting for a verified ATVV peer identity"))
            return
        }
        round = ATVVIdentityRound(candidates: ids)
        later(8) { [weak self] in self?.reset("ATVV serial verification timed out") }
        for target in candidates {
            probes[target.identifier] = target
            target.delegate = self
            central.connect(target)
        }
    }

    private func recordSerial(_ p: CBPeripheral, _ serial: String?) {
        guard probes[p.identifier] === p, let central else { return }
        round?.record(p.identifier, serial: serial)
        guard let round, round.complete else { return }
        let connected = Set(central.retrieveConnectedPeripherals(withServices: [Self.service]).map(\.identifier))
        guard let id = round.match(info.serialNumber, connected: connected), let target = probes.removeValue(forKey: id) else {
            reset("No unique ATVV serial match for this HID source"); return
        }
        for other in probes.values { detach(other) }
        probes.removeAll()
        self.round = nil
        bind(target, connected: true)
    }

    private func bind(_ p: CBPeripheral, connected: Bool) {
        guard Self.claims.claim(p.identifier, for: lease) else {
            detach(p)
            reset("ATVV peripheral belongs to another device session"); return
        }
        verifiedID = p.identifier
        peer = p
        p.delegate = self
        later(8) { [weak self] in self?.reset("ATVV capability handshake timed out") }
        if connected { p.discoverServices([Self.service]) }
        else { central?.connect(p) }
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard central === self.central else { return }
        if p === peer { p.discoverServices([Self.service]) }
        else if probes[p.identifier] === p { p.discoverServices([Self.deviceInformation]) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard central === self.central else { return }
        if p === peer || probes[p.identifier] === p { reset(error?.localizedDescription ?? "Audio disconnected") }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard central === self.central else { return }
        if p === peer || probes[p.identifier] === p { reset(error?.localizedDescription ?? "Audio connection failed") }
    }

    func peripheral(_ p: CBPeripheral, didModifyServices services: [CBService]) {
        if p === peer, services.contains(where: { $0.uuid == Self.service }) { reset("ATVV service changed") }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        if probes[p.identifier] === p {
            guard error == nil, let service = p.services?.first(where: { $0.uuid == Self.deviceInformation }) else {
                recordSerial(p, nil); return
            }
            p.discoverCharacteristics([Self.serialNumber], for: service)
            return
        }
        guard p === peer else { return }
        guard error == nil, let service = p.services?.first(where: { $0.uuid == Self.service }) else {
            reset("ATVV service unavailable"); return
        }
        p.discoverCharacteristics([Self.command, Self.audio, Self.control], for: service)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        if probes[p.identifier] === p, service.uuid == Self.deviceInformation {
            guard error == nil, let serial = chars.first(where: { $0.uuid == Self.serialNumber && $0.properties.contains(.read) }) else {
                recordSerial(p, nil); return
            }
            p.readValue(for: serial)
            return
        }
        guard p === peer, service.uuid == Self.service else { return }
        command = chars.first { $0.uuid == Self.command && $0.properties.contains(.write) }
        let notify = chars.filter { ($0.uuid == Self.audio || $0.uuid == Self.control) && $0.properties.contains(.notify) }
        guard error == nil, command != nil, Set(notify.map(\.uuid)).count == 2 else { reset("Incomplete ATVV service"); return }
        for ch in notify { p.setNotifyValue(true, for: ch) }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard p === peer, ch.service?.uuid == Self.service else { return }
        guard error == nil, ch.isNotifying else { reset("ATVV subscription failed"); return }
        subscriptions.insert(ch.uuid)
        if subscriptions.count == 2, !requested, let command {
            requested = true
            p.writeValue(Data([0x0a, 1, 0, 0, 3, 3]), for: command, type: .withResponse)
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        if p === peer, let error { reset(error.localizedDescription) }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        if probes[p.identifier] === p, ch.service?.uuid == Self.deviceInformation, ch.uuid == Self.serialNumber {
            recordSerial(p, error == nil ? ch.value.flatMap { String(data: $0, encoding: .utf8) } : nil)
            return
        }
        guard p === peer, ch.service?.uuid == Self.service, ch.uuid == Self.control || ch.uuid == Self.audio else { return }
        guard error == nil, let data = ch.value else { reset("ATVV notification lost"); return }
        if ch.uuid == Self.control, data.first == 0x0b { timer?.cancel(); timer = nil }
        emit(.value(ch.uuid.uuidString, data))
        if ch.uuid == Self.control, data.first == 8, let command {
            p.writeValue(Data([0x0c, 0]), for: command, type: .withResponse)
        }
    }
}
