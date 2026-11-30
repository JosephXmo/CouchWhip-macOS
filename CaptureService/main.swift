import Foundation
import IOKit.hidsystem
import IOKit.hid
import SystemConfiguration

// Device matching, all HID callbacks, and all lease changes run on this serial queue.
private let captureQueue = DispatchQueue(label: "xyz.arianet.remocon.capture")

private final class Lease: NSObject, CaptureProtocol {
    private static weak var owner: Lease?
    private let uid: uid_t
    private var device: IOHIDDevice?
    private var lastRead = ContinuousClock.now
    private var reports = Data()
    private var reader: ((Data?, String?) -> Void)?
    private var watchdog: DispatchSourceTimer?
    private var failure: String?

    init(uid: uid_t) { self.uid = uid }

    private var isConsoleUser: Bool {
        var active: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &active, nil) != nil else { return false }
        return active == uid && uid != 0
    }

    func acquire(reply: @escaping (String?) -> Void) {
        captureQueue.async {
            if let failure = self.failure { reply(failure); return }
            guard self.isConsoleUser else { reply("Only the active login session can capture RC003."); return }
            guard Self.owner == nil else { reply("RC003 is already in use."); return }

            let manager = IOHIDManagerCreate(nil, 0)
            let match: [String: Any] = [kIOHIDVendorIDKey: 0x2717, kIOHIDProductIDKey: 0x32B8,
                                        kIOHIDTransportKey: "Bluetooth Low Energy"]
            IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
            let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? []
            guard devices.count == 1, let device = devices.first else {
                reply("Expected one connected RC003. Found \(devices.count).")
                return
            }
            guard let capacity = IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? Int,
                  (7...65536).contains(capacity) else { reply("Invalid RC003 report descriptor."); return }
            let status = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
            guard status == kIOReturnSuccess else {
                reply(String(format: "Exclusive open failed (0x%08x), ListenEvent access %d. Check Input Monitoring and HID device access for RemoConCapture.", status, IOHIDCheckAccess(kIOHIDRequestTypeListenEvent).rawValue))
                return
            }
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            self.device = device
            self.lastRead = .now
            Self.owner = self
            let context = Unmanaged.passUnretained(self).toOpaque()
            IOHIDDeviceRegisterInputReportCallback(device, buffer, capacity, { ctx, result, _, type, id, bytes, length in
                guard let ctx else { return }
                let lease = Unmanaged<Lease>.fromOpaque(ctx).takeUnretainedValue()
                guard result == kIOReturnSuccess else { lease.close("RC003 report delivery failed."); return }
                guard type == kIOHIDReportTypeInput, id == 1 else { return }
                var packet = Data(bytes: bytes, count: length)
                if length == 6 { packet.insert(1, at: 0) }
                guard packet.count == 7, packet.first == 1 else { lease.close("Malformed RC003 input."); return }
                guard lease.reports.count < 7 * 256 else { lease.close("RC003 report queue overflow."); return }
                lease.reports.append(packet)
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
            reply(nil)
        }
    }

    func readReports(reply: @escaping (Data?, String?) -> Void) {
        captureQueue.async {
            guard self.device != nil else { reply(nil, self.failure ?? "Capture has stopped."); return }
            guard self.reader == nil else { reply(nil, "A read is already pending."); return }
            self.lastRead = .now
            self.reader = reply
            if !self.reports.isEmpty { self.flush() }
        }
    }

    private func flush() {
        guard let reply = reader else { return }
        reader = nil
        let data = reports
        reports = Data()
        reply(data, nil)
    }

    func relinquish(reply: @escaping () -> Void) {
        captureQueue.async { self.close("Capture stopped."); reply() }
    }

    func invalidate() { captureQueue.async { self.close("Agent disconnected.") } }

    private func close(_ reason: String) {
        failure = reason
        watchdog?.cancel()
        watchdog = nil
        if let device {
            self.device = nil
            IOHIDDeviceCancel(device)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        }
        if Self.owner === self { Self.owner = nil }
        reports.removeAll()
        reader?(nil, reason)
        reader = nil
    }
}

private final class Service: NSObject, NSXPCListenerDelegate {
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

private let service = Service()
let listener = NSXPCListener(machServiceName: CaptureEndpoint.mach)
listener.setConnectionCodeSigningRequirement(CaptureEndpoint.agentRequirement)
listener.delegate = service
listener.resume()
dispatchMain()
