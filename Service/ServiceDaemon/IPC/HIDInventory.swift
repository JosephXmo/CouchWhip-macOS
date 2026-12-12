import Foundation
import IOKit.hid

/// Enumeration reads the registry without opening devices or claiming input reports.
nonisolated enum HIDInventory {
    static func connected() -> [(IOHIDDevice, CapturedHIDDevice)] {
        let manager = IOHIDManagerCreate(nil, 0)
        let transports = ["Bluetooth", "Bluetooth Low Energy"]
        IOHIDManagerSetDeviceMatchingMultiple(manager, transports.map { [kIOHIDTransportKey: $0] } as CFArray)
        let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? []
        let found: [(IOHIDDevice, CapturedHIDDevice)] = devices.compactMap { device in
            var registryID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &registryID) == KERN_SUCCESS,
                  let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String,
                  transports.contains(transport) else { return nil }
            let vendorID = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int).flatMap(UInt16.init(exactly:))
            let productID = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int).flatMap(UInt16.init(exactly:))
            let physical = IOHIDDeviceGetProperty(device, kIOHIDPhysicalDeviceUniqueIDKey as CFString) as? String
            let identity = physical.flatMap { $0.isEmpty ? nil : "hid:" + $0 } ?? "ioreg:" + String(registryID)
            let serial = (IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let address = IOHIDDeviceGetProperty(device, "DeviceAddress" as CFString) as? String
            let info = CapturedHIDDevice(vendorID: vendorID, productID: productID, transport: transport,
                                         deviceID: identity, name: IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String,
                                         registryID: registryID, serialNumber: serial.flatMap { $0.isEmpty ? nil : $0 },
                                         bluetoothAddress: address)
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
}
