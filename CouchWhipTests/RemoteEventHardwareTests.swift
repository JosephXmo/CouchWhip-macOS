import AppKit
import Combine
import Core
import ServiceManagement
import SwiftUI
import XCTest
@testable import CouchWhip

/// Interactive acceptance. The two clients use the production panel subscription and signed Mach service.
@MainActor
final class RemoteEventHardwareTests: XCTestCase {
    func testVoiceSnapshotDisconnectAndAgentRestart() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CW_TEST_EVENT_HARDWARE"] == "1")
        let setup = ServiceSetup()
        let existingAgent = setup.agent.status == .enabled || setup.agent.status == .requiresApproval
        let existingDaemon = setup.daemon.status == .enabled || setup.daemon.status == .requiresApproval
        let first = RemoteEventMonitor()
        let late = RemoteEventMonitor()
        var history: [RemoteDeviceView] = []
        let observations = late.$state.sink { history.append($0) }
        let instructions = NSTextField(wrappingLabelWithString: "")
        instructions.font = .preferredFont(forTextStyle: .headline)
        let stack = NSStackView(views: [instructions])
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "CouchWhip · RC003 真机验收"
        window.isReleasedWhenClosed = false
        window.contentView = stack
        window.isMovable = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        func pinToBottomRight(of screen: NSScreen?) {
            guard let bounds = screen?.visibleFrame else { return }
            window.setFrameOrigin(NSPoint(x: bounds.maxX - window.frame.width, y: bounds.minY))
        }
        pinToBottomRight(of: NSScreen.main)
        let screenChanges = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { pinToBottomRight(of: window.screen ?? NSScreen.main) }
        }
        defer { NotificationCenter.default.removeObserver(screenChanges) }
        window.makeKeyAndOrderFront(nil)
        if let bounds = window.screen?.visibleFrame {
            XCTAssertEqual(window.frame.maxX, bounds.maxX, accuracy: 1)
            XCTAssertEqual(window.frame.minY, bounds.minY, accuracy: 1)
        }
        NSApp.activate()
        func prompt(_ message: String) {
            instructions.stringValue = message
            print("RC003-TEST " + message)
            fflush(stdout)
        }
        func held(_ view: RemoteDeviceView) -> Bool {
            view.devices.values.contains { $0.pressedButtons.contains(.voice) }
        }
        func wait(_ description: String, seconds: Int = 180, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !condition() {
                guard ContinuousClock.now < deadline else { throw failure("Timed out: " + description) }
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        func acquire() async throws {
            let deadline = ContinuousClock.now + .seconds(150)
            while ContinuousClock.now < deadline {
                let _: Bool = try await setup.agentRequest { agent, done in agent.startExclusive { done(true) } }
                try await Task.sleep(for: .milliseconds(500))
                if late.state.devices.values.contains(where: { $0.descriptor != nil }) { return }
            }
            throw failure("Could not reacquire the remote.")
        }
        func verifyPair() async throws {
            let start = history.count
            prompt("请轻按并松开一次语音键。")
            try await wait("fresh press and release") {
                let states = history.dropFirst(start)
                return states.count >= 2 && states.contains(where: held) && states.last.map { !held($0) } == true
            }
            let states = Array(history.dropFirst(start))
            XCTAssertEqual(states.map(held), [true, false])
            XCTAssertEqual(states.last?.sequence, states.first.map { $0.sequence + 1 })
        }
        func cleanup() async {
            first.stop()
            late.stop()
            observations.cancel()
            window.close()
            setup.cancel()
            if setup.agent.status == .enabled {
                let _: Bool? = try? await setup.agentRequest { agent, done in agent.stopExclusive { done(true) } }
            }
            if !existingDaemon, setup.daemon.status == .enabled { try? await setup.daemon.unregister() }
            if !existingAgent, setup.agent.status == .enabled { try? await setup.agent.unregister() }
        }
        do {
            if existingAgent, setup.agent.status == .enabled {
                let phase: String = try await setup.agentRequest { agent, done in agent.exclusiveStatus { phase, _ in done(phase) } }
                try XCTSkipIf(["starting", "active", "stopping"].contains(phase), "An existing capture is in use.")
            }
        } catch {
            window.close()
            throw error
        }
        do {
            prompt("正在注册后台服务。如果系统通知要求允许登录项，请从通知打开系统设置。")
            setup.enable()
            var lastMessage = ""
            try await wait("service setup") {
                if lastMessage != setup.message {
                    lastMessage = setup.message
                    print("RC003-SETUP " + lastMessage)
                    fflush(stdout)
                }
                return !setup.working && setup.servicesReady
            }
            prompt("正在检查输入监控。如果出现授权，请允许 ServiceDaemon。")
            try await setup.beginExclusiveCapture()
            guard setup.message == "RC003 is captured." else { throw failure(setup.message) }
            first.start()
            try await wait("initial signed subscription", seconds: 15) { first.state.devices.values.first?.descriptor != nil }
            prompt("① 请按住语音键，看到松手提示后再松开。")
            try await wait("initial hold") { held(first.state) }
            let original = try XCTUnwrap(first.state.devices.values.first?.id)
            let heldSequence = first.state.sequence
            // Open the actual SwiftUI panel only after A sees the physical down edge.
            let panel = NSHostingView(rootView: Form { RemoteEventPanel(monitor: late) }.formStyle(.grouped))
            stack.addArrangedSubview(panel)
            try await wait("late panel snapshot", seconds: 12) { late.state.epoch != nil }
            XCTAssertTrue(held(late.state))
            XCTAssertEqual(late.state.sequence, heldSequence)
            XCTAssertEqual(late.state.devices[original]?.pressedButtons, [.voice])
            prompt("② 面板已收到按住快照。请松开语音键。")
            try await wait("both releases") { !held(first.state) && !held(late.state) }
            XCTAssertEqual(first.state.sequence, heldSequence + 1)
            XCTAssertEqual(late.state.sequence, heldSequence + 1)
            prompt("③ 再次按住语音键，同时在 macOS 蓝牙设置里断开 PonyBoy，保留配对。")
            try await wait("hold before disconnect") { held(late.state) || history.contains { $0.sequence == heldSequence + 2 && held($0) } }
            try await wait("remote disconnected") { late.state.epoch != nil && late.state.devices.isEmpty }
            prompt("④ 已确认旧会话清除。现在松手，在蓝牙设置里重新连接 PonyBoy，必要时按方向键唤醒。")
            try await acquire()
            XCTAssertNotEqual(original, late.state.devices.values.first?.id)
            try await verifyPair()
            let epoch = late.state.epoch
            prompt("⑤ 请再次按住语音键。验证程序将重启 ServiceAgent，看到提示后再松开。")
            try await wait("held before Agent restart") { held(late.state) }
            let beforeRestart = history.count
            try await setup.agent.unregister()
            try await wait("panel cleared on XPC loss", seconds: 15) {
                history.dropFirst(beforeRestart).contains { $0.epoch == nil && $0.devices.isEmpty }
            }
            try setup.agent.register()
            try await wait("new Agent snapshot", seconds: 25) { late.state.epoch != nil && late.state.epoch != epoch }
            XCTAssertTrue(late.state.devices.isEmpty)
            prompt("⑥ Agent 已重启。请松开语音键，稍候将验证最后一次按下和松开。")
            try await Task.sleep(for: .seconds(3))
            try await acquire()
            try await verifyPair()
            print("RC003-TEST PASS snapshot S=\(heldSequence), release S=\(heldSequence + 1), device reconnect and epoch replacement verified")
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "CouchWhip.HardwareTest", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
