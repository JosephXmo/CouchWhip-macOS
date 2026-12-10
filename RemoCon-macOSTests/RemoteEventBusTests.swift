import Core
import XCTest

final class RemoteEventBusTests: XCTestCase {
    private let id = RemoteSessionID(deviceID: "fixture")
    private let descriptor = ProviderDescriptor(model: "RC003", buttons: [.voice, .home], capabilities: [.buttons])

    func testReleaseDuringInitialSnapshotAndStaleDecoder() async throws {
        let bus = RemoteEventBus()
        func reader() -> AsyncStream<(RemoteEventFrame, () -> Void)>.Iterator {
            let (stream, output) = AsyncStream<(RemoteEventFrame, () -> Void)>.makeStream()
            XCTAssertTrue(bus.subscribe(UUID(), send: { output.yield(($0, $1)) }, disconnect: { output.finish() }))
            return stream.makeAsyncIterator()
        }
        var first = reader()
        let empty = await first.next()
        XCTAssertEqual(empty?.0.change, .snapshot([]))
        empty?.1()
        bus.publish(.sessionBegan(.init(id: id, name: "PonyBoy")))
        bus.publish(.driverReady(id, "driver", descriptor))
        bus.publish(.buttonDown(id, .voice))
        bus.publish(.buttonDown(id, .voice))
        var late = reader()
        let snapshot = await late.next()
        guard case .snapshot(let devices) = snapshot?.0.change else { return XCTFail("Missing snapshot") }
        XCTAssertEqual(devices.first?.pressedButtons, [.voice])
        XCTAssertEqual(snapshot?.0.sequence, 3)
        bus.publish(.buttonUp(id, .voice))
        bus.publish(.buttonUp(id, .voice))
        snapshot?.1()
        let release = await late.next()
        XCTAssertEqual(release?.0.change, .buttonUp(id, .voice))
        XCTAssertEqual(release?.0.sequence, 4)
        release?.1()
        for sequence in 1...4 {
            let frame = await first.next()
            XCTAssertEqual(frame?.0.sequence, UInt64(sequence))
            if sequence == 4 { XCTAssertEqual(frame?.0, release?.0) }
            frame?.1()
        }
        bus.publish(.sessionEnded(id, reason: "disconnected"))
        let newID = RemoteSessionID(deviceID: id.deviceID)
        bus.publish(.sessionBegan(.init(id: newID, name: nil)))
        bus.publish(.buttonDown(id, .voice))
        var reconnected = reader()
        let fresh = await reconnected.next()
        XCTAssertEqual(fresh?.0.sequence, 6)
        XCTAssertEqual(fresh?.0.change, .snapshot([.init(id: newID, name: nil)]))
    }

    func testOverflowDropsOnlySlowSubscriber() async throws {
        let bus = RemoteEventBus(capacity: 1)
        bus.publish(.sessionBegan(.init(id: id, name: nil)))
        bus.publish(.driverReady(id, "driver", descriptor))
        bus.publish(.buttonDown(id, .voice))
        let (fast, frames) = AsyncStream<(RemoteEventFrame, () -> Void)>.makeStream()
        let fastID = UUID()
        XCTAssertTrue(bus.subscribe(fastID, send: { frames.yield(($0, $1)) }, disconnect: { frames.finish() }))
        var iterator = fast.makeAsyncIterator()
        let start = await iterator.next()
        start?.1()
        let overflow = expectation(description: "stalled client disconnected")
        XCTAssertTrue(bus.subscribe(UUID(), send: { _, _ in }, disconnect: { overflow.fulfill() }))
        for pressed in [true, false] {
            bus.publish(pressed ? .buttonDown(id, .home) : .buttonUp(id, .home))
            let frame = await iterator.next()
            XCTAssertEqual(frame?.0.change, pressed ? .buttonDown(id, .home) : .buttonUp(id, .home))
            frame?.1()
        }
        await fulfillment(of: [overflow], timeout: 3)
        let (late, sink) = AsyncStream<(RemoteEventFrame, () -> Void)>.makeStream()
        XCTAssertTrue(bus.subscribe(UUID(), send: { sink.yield(($0, $1)) }, disconnect: { sink.finish() }))
        var restored = late.makeAsyncIterator()
        let snapshot = await restored.next()
        guard case .snapshot(let states) = snapshot?.0.change else { return XCTFail("Missing recovery snapshot") }
        XCTAssertEqual(states.first?.pressedButtons, [.voice])
        snapshot?.1()
        bus.publish(.buttonUp(id, .voice))
        let a = await iterator.next()
        let b = await restored.next()
        XCTAssertEqual(a?.0, b?.0)
        XCTAssertEqual(b?.0.sequence, 6)
    }

    func testMalformedSnapshotLeavesReplicaReadyForValidSnapshot() throws {
        let state = RemoteDeviceState(id: id, name: "PonyBoy")
        var replica = RemoteDeviceView()
        XCTAssertThrowsError(try replica.apply(.init(epoch: UUID(), sequence: 3, change: .snapshot([state, state]))))
        XCTAssertTrue(replica.devices.isEmpty)
        XCTAssertNil(replica.epoch)
        try replica.apply(.init(epoch: UUID(), sequence: 5, change: .snapshot([state])))
        XCTAssertEqual(replica.devices[id], state)
    }

    func testPanelRejectsGapAndNewEpochUntilResubscribed() throws {
        let epoch = UUID()
        let snapshot = RemoteEventFrame(epoch: epoch, sequence: 18, change: .snapshot([.init(id: id, name: nil)]))
        for invalid in [RemoteEventFrame(epoch: UUID(), sequence: 19, change: .sessionEnded(id, reason: "closed")),
                        RemoteEventFrame(epoch: epoch, sequence: 20, change: .sessionEnded(id, reason: "closed"))] {
            var replica = RemoteDeviceView()
            try replica.apply(snapshot)
            XCTAssertThrowsError(try replica.apply(invalid))
        }
    }
}
