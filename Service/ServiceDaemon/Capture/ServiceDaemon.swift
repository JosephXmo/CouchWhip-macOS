import Foundation
import IOKit.hidsystem
import IOKit.hid
import SystemConfiguration

// Device matching, all HID callbacks, and all lease changes run on this serial queue.
private let captureQueue = DispatchQueue(label: "xyz.arianet.remocon.capture")

private final class Lease: NSObject, CaptureProtocol {
    private static var owners = Set<UInt64>()
    private var ownedID: UInt64?
    private let uid: uid_t
    private var device: IOHIDDevice?
    private var bufferCapacity = 0
    private var lastRead = ContinuousClock.now
    private var reports = HIDReportBatch()
    private var reader: ((Data?, String?) -> Void)?
    private var watchdog: DispatchSourceTimer?
    private var failure: String?

    init(uid: uid_t) { self.uid = uid }

    private var isConsoleUser: Bool {
        var active: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &active, nil) != nil else { return false }
        return active == uid && uid != 0
    }

    private var refreshOnDisconnect = false

    func checkInputAccess(reply: @escaping (Bool, String?) -> Void) {
        captureQueue.async {
            guard self.isConsoleUser else { reply(false, "Only the active console user can check capture access."); return }
            let allowed = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
            self.refreshOnDisconnect = !allowed
            reply(allowed, nil)
        }
    }

    func acquireDevice(reply: @escaping (Int, Int, String, String?) -> Void) {
        acquire { device, error in
            reply(Int(device?.vendorID ?? 0), Int(device?.productID ?? 0), device?.transport ?? "", error)
        }
    }

    private static func connected() -> [(IOHIDDevice, CapturedHIDDevice)] {
        let manager = IOHIDManagerCreate(nil, 0)
        let match: [String: Any] = [kIOHIDVendorIDKey: 0x2717, kIOHIDProductIDKey: 0x32B8,
                                    kIOHIDTransportKey: "Bluetooth Low Energy"]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? []
        let found: [(IOHIDDevice, CapturedHIDDevice)] = devices.compactMap { device in
            var registryID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &registryID) == KERN_SUCCESS else { return nil }
            let physical = IOHIDDeviceGetProperty(device, kIOHIDPhysicalDeviceUniqueIDKey as CFString) as? String
            let identity = physical.flatMap { $0.isEmpty ? nil : "hid:" + $0 } ?? "ioreg:" + String(registryID)
            let serial = (IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let info = CapturedHIDDevice(vendorID: 0x2717, productID: 0x32B8, transport: "Bluetooth Low Energy",
                                         deviceID: identity, name: IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String,
                                         registryID: registryID, serialNumber: serial.flatMap { $0.isEmpty ? nil : $0 })
            return (device, info)
        }
        let counts = Dictionary(grouping: found.compactMap { $0.1.serialNumber }, by: { $0 }).mapValues(\.count)
        let identityCounts = Dictionary(grouping: found, by: { $0.1.deviceID }).mapValues(\.count)
        return found.map { device, entry in
            var info = entry
            if identityCounts[entry.deviceID, default: 0] > 1, let registry = entry.registryID {
                info.deviceID = "ioreg:" + String(registry)
            }
            if let serial = info.serialNumber, counts[serial] != 1 { info.serialNumber = nil }
            return (device, info)
        }
    }

    func connectedDevices(reply: @escaping (Data?, String?) -> Void) {
        captureQueue.async {
            guard self.isConsoleUser else { reply(nil, "Only the active login session can enumerate remotes."); return }
            do { reply(try JSONEncoder().encode(Self.connected().map { $0.1 }), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    func acquireDeviceInfo(reply: @escaping (Data?, String?) -> Void) {
        acquireInfo(nil, reply: reply)
    }

    func acquireDevice(at registryID: UInt64, reply: @escaping (Data?, String?) -> Void) {
        acquireInfo(registryID, reply: reply)
    }

    private func acquireInfo(_ id: UInt64?, reply: @escaping (Data?, String?) -> Void) {
        acquire(at: id) { device, error in
            do { reply(try device.map { try JSONEncoder().encode($0) }, error) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    private func acquire(at requested: UInt64? = nil, _ reply: @escaping (CapturedHIDDevice?, String?) -> Void) {
        captureQueue.async {
            func reject(_ message: String) { reply(nil, message) }
            if let failure = self.failure { reject(failure); return }
            guard self.isConsoleUser else { reject("Only the active login session can capture RC003."); return }
            let candidates = Self.connected().filter { requested == nil || $0.1.registryID == requested }
            guard candidates.count == 1, let (device, info) = candidates.first, let registryID = info.registryID else {
                reject("Expected one matching RC003. Found \(candidates.count)."); return
            }
            guard self.device == nil, !Self.owners.contains(registryID) else { reject("RC003 is already in use."); return }
            guard let capacity = IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? Int,
                  (1...HIDReportBatch.maxReportBytes).contains(capacity) else { reject("Invalid RC003 report descriptor."); return }
            let status = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
            guard status == kIOReturnSuccess else {
                self.refreshOnDisconnect = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted
                reject(String(format: "Exclusive open failed (0x%08x), ListenEvent access %d. Check Input Monitoring and HID device access for ServiceDaemon.", status, IOHIDCheckAccess(kIOHIDRequestTypeListenEvent).rawValue))
                return
            }
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            self.bufferCapacity = capacity
            self.device = device
            self.lastRead = .now
            self.ownedID = registryID
            Self.owners.insert(registryID)
            let context = Unmanaged.passUnretained(self).toOpaque()
            IOHIDDeviceRegisterInputReportCallback(device, buffer, capacity, { ctx, result, _, type, id, bytes, length in
                guard let ctx else { return }
                let lease = Unmanaged<Lease>.fromOpaque(ctx).takeUnretainedValue()
                guard lease.device != nil else { return }
                guard result == kIOReturnSuccess else { lease.close("RC003 report delivery failed."); return }
                guard type == kIOHIDReportTypeInput else { return }
                guard let reportID = UInt8(exactly: id), length >= 0, length <= lease.bufferCapacity else {
                    lease.close("Invalid HID input report metadata.")
                    return
                }
                do {
                    try lease.reports.append(id: reportID, payload: UnsafeBufferPointer(start: bytes, count: length))
                } catch {
                    lease.close("HID report queue capacity exceeded.")
                    return
                }
                lease.flush()
            }, context)
            IOHIDDeviceRegisterRemovalCallback(device, { ctx, _, _ in
                if let ctx { Unmanaged<Lease>.fromOpaque(ctx).takeUnretainedValue().close("RC003 disconnected.") }
            }, context)
            IOHIDDeviceSetDispatchQueue(device, captureQueue)
            // Cancellation completes after all queued C callbacks have returned.
            IOHIDDeviceSetCancelHandler(device) { [self] in
                buffer.deallocate()
                withExtendedLifetime(self) {}
            }
            IOHIDDeviceActivate(device)
            let timer = DispatchSource.makeTimerSource(queue: captureQueue)
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { [self] in
                if !self.isConsoleUser { self.close("The console user changed."); return }
                if self.lastRead.duration(to: .now) > .seconds(15) {
                    self.close("The Agent stopped reading RC003 reports.")
                    return
                }
                self.flush() // Empty heartbeat allows the Agent to check the connection.
            }
            self.watchdog = timer
            timer.resume()
            reply(info, nil)
        }
    }

    func readReportBatch(reply: @escaping (Data?, String?) -> Void) {
        captureQueue.async {
            guard self.device != nil else { reply(nil, self.failure ?? "Capture has stopped."); return }
            guard self.reader == nil else { reply(nil, "A read is already pending."); return }
            self.lastRead = .now
            self.reader = reply
            if self.reports.count > 0 { self.flush() }
        }
    }

    private func flush() {
        guard let reply = reader else { return }
        // Reports may arrive between watchdog ticks during a fast user switch.
        guard isConsoleUser else { close("The console user changed."); return }
        reader = nil
        let data = reports.bytes
        reports = HIDReportBatch()
        reply(data, nil)
    }

    func relinquish(reply: @escaping () -> Void) {
        captureQueue.async { self.close("Capture stopped."); reply() }
    }

    func invalidate() {
        captureQueue.async {
            self.close("Agent disconnected.")
            if self.refreshOnDisconnect && Self.owners.isEmpty { exit(EXIT_SUCCESS) }
        }
    }

    private func close(_ reason: String) {
        // Preserve the cause when removal, watchdog and XPC invalidation race.
        guard failure == nil else { return }
        failure = reason
        watchdog?.cancel()
        watchdog = nil
        if let device {
            self.device = nil
            IOHIDDeviceCancel(device)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        }
        if let ownedID { Self.owners.remove(ownedID); self.ownedID = nil }
        reports = HIDReportBatch()
        reader?(nil, reason)
        reader = nil
    }
}

@main
private final class ServiceDaemon: NSObject, NSXPCListenerDelegate {
    static func main() {
        if geteuid() != 0 {
            if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
                _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            }
            return
        }
        let delegate = ServiceDaemon()
        let listener = NSXPCListener(machServiceName: CaptureEndpoint.mach)
        listener.setConnectionCodeSigningRequirement(CaptureEndpoint.agentRequirement)
        listener.delegate = delegate
        listener.resume()
        withExtendedLifetime((delegate, listener)) { dispatchMain() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let lease = Lease(uid: connection.effectiveUserIdentifier)
        connection.exportedInterface = NSXPCInterface(with: CaptureProtocol.self)
        connection.exportedObject = lease
        connection.interruptionHandler = { lease.invalidate() }
        connection.invalidationHandler = { lease.invalidate() }
        connection.resume()
        return true
    }
}
