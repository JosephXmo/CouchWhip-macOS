// Compile with Service/ServiceAgent/ATVVInput.swift and Service/ServiceDaemon/IPC/CaptureProtocol.swift.
import Foundation

@main
struct ATVVIdentityCheck {
    static func main() throws {
        let a = UUID(), b = UUID(), unrelated = UUID()
        let connected: Set<UUID> = [a, b]
        precondition(ATVVIdentityRound.exact("hid:" + b.uuidString.lowercased(), among: connected) == b)
        precondition(ATVVIdentityRound.exact("ioreg:42", among: connected) == nil)
        precondition(ATVVIdentityRound.exact("hid:" + unrelated.uuidString, among: connected) == nil)

        var round = ATVVIdentityRound(candidates: connected)
        round.record(a, serial: "A\0")
        round.record(unrelated, serial: "A")
        precondition(round.match("A", connected: connected) == nil)
        round.record(b, serial: nil)
        precondition(round.complete && round.match("A", connected: connected) == nil)
        round.record(b, serial: "B")
        precondition(round.match("A", connected: connected) == a)
        precondition(round.match("B", connected: connected) == b)
        precondition(round.match("A", connected: [a, b, unrelated]) == nil)
        precondition(round.match("A", connected: [a]) == nil)
        precondition(round.match("", connected: connected) == nil)
        round.record(b, serial: "A")
        precondition(round.match("A", connected: connected) == nil)

        let claims = ATVVPeerClaims()
        let first = UUID(), second = UUID()
        precondition(claims.claim(a, for: first))
        precondition(!claims.claim(a, for: second))
        precondition(claims.claim(b, for: second))
        claims.release(a, for: second)
        precondition(!claims.claim(a, for: second))
        claims.release(a, for: first)
        precondition(claims.claim(a, for: second))

        let old = Data(#"{"vendorID":10007,"productID":12984,"transport":"Bluetooth Low Energy","deviceID":"ioreg:42","name":"PonyBoy"}"#.utf8)
        let previous = try JSONDecoder().decode(CapturedHIDDevice.self, from: old)
        precondition(previous.serialNumber == nil)
        print("ATVV identity: exact IDs, serial uniqueness, incomplete/changing inventory, competing leases and older metadata verified")
    }
}
