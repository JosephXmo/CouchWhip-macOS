import CoreHID
import Foundation
import IOKit
import RemoConCore

/// One serial RemoteSession owns the device and awaits each write before sending the next edge.
final class VirtualKeyboard: KeyboardOutput {
    private let device: HIDVirtualDevice
    private let delegate = KeyboardDelegate()
    private var report = HIDKeyboardReport()
    var registryID: UInt64 { device.deviceReference.deviceID }

    init() async throws {
        let properties = HIDVirtualDevice.Properties(
            descriptor: HIDKeyboardReport.descriptor, vendorID: 1, productID: 1,
            transport: .virtual, product: "RemoCon Virtual Keyboard", manufacturer: "RemoCon"
        )
        guard let device = HIDVirtualDevice(properties: properties) else {
            throw NSError(domain: "RemoCon.VirtualKeyboard", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "CoreHID could not create the virtual keyboard. Check the Agent's signed com.apple.developer.hid.virtual.device entitlement and provisioning profile."
            ])
        }
        self.device = device
        await device.activate(delegate: delegate)
    }

    /// Look up this device's registry ID, independent of the report sender.
    func verifyEnumeration() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        repeat {
            let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(registryID))
            if entry != IO_OBJECT_NULL {
                defer { IOObjectRelease(entry) }
                let name = IORegistryEntryCreateCFProperty(entry, "Product" as CFString, kCFAllocatorDefault, 0)
                if (name?.takeRetainedValue() as? String) == "RemoCon Virtual Keyboard" { return }
            }
            try await Task.sleep(for: .milliseconds(30))
        } while clock.now < deadline
        throw NSError(domain: "RemoCon.VirtualKeyboard", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "RemoCon Virtual Keyboard did not appear in the I/O Registry."
        ])
    }

    func setKey(_ usage: UInt8, pressed: Bool) async throws {
        var next = report
        try next.set(usage, pressed: pressed)
        guard next != report else { return }
        try await send(next)
    }

    /// Also send neutral after an ambiguous dispatch failure.
    func releaseAll() async throws { try await send(HIDKeyboardReport()) }

    private func send(_ next: HIDKeyboardReport) async throws {
        let bytes = next.bytes
        try await device.dispatchInputReport(data: bytes, timestamp: .now)
        report = next
        await delegate.remember(bytes)
    }
}

/// The descriptor has one unnumbered input report and declares no output or feature reports.
private actor KeyboardDelegate: HIDVirtualDeviceDelegate {
    private var current = HIDKeyboardReport().bytes

    func remember(_ bytes: Data) { current = bytes }

    func hidVirtualDevice(_ device: HIDVirtualDevice,
                          receivedGetReportRequestOfType type: HIDReportType,
                          id: HIDReportID?, maxSize: Int) throws -> Data {
        guard type == .input, (id?.rawValue ?? 0) == 0, maxSize >= current.count else {
            throw CocoaError(.featureUnsupported)
        }
        return current
    }

    func hidVirtualDevice(_ device: HIDVirtualDevice, receivedSetReportRequestOfType type: HIDReportType,
                          id: HIDReportID?, data: Data) throws {
        throw CocoaError(.featureUnsupported)
    }
}
