import Foundation

/// Keyboard/Keypad usage page. Eight modifiers, a reserved byte and six simultaneous keys.
public struct HIDKeyboardReport: Equatable, Sendable {
    public static let descriptor = Data([
        0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, // Generic Desktop / Keyboard application
        0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, // Left Control through Right GUI
        0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
        0x75, 0x08, 0x95, 0x01, 0x81, 0x01, // One byte of constant padding
        0x19, 0x00, 0x29, 0xDF, 0x26, 0xDF, 0x00,
        0x75, 0x08, 0x95, 0x06, 0x81, 0x00, 0xC0 // Six 8-bit usage selectors
    ])

    private var modifiers: UInt8 = 0
    private var keys: Set<UInt8> = []

    public init() {}

    public mutating func set(_ usage: UInt8, pressed: Bool) throws {
        switch usage {
        case 0x04...0xDF:
            if pressed { keys.insert(usage) } else { keys.remove(usage) }
        case 0xE0...0xE7:
            let mask = UInt8(1) << (usage - 0xE0)
            if pressed { modifiers |= mask } else { modifiers &= ~mask }
        default:
            throw SessionError.invalidKey
        }
    }

    public var bytes: Data {
        // The HID keyboard convention reports ErrorRollOver in every slot on overflow.
        let slots = keys.count > 6
            ? Array(repeating: UInt8(1), count: 6)
            : keys.sorted() + Array(repeating: 0, count: 6 - keys.count)
        return Data([modifiers, 0] + slots)
    }
}
