import AppKit
import ApplicationServices
import Foundation

struct AdapterError: LocalizedError {
    var errorDescription: String?
    let notStarted: Bool
    init(_ description: String, notStarted: Bool = false) {
        errorDescription = description
        self.notStarted = notStarted
    }
}

func list(_ item: AXUIElement, _ attribute: CFString) -> [AXUIElement] {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(item, attribute, &result) == .success else { return [] }
    return result as? [AXUIElement] ?? []
}

func text(_ item: AXUIElement, _ attribute: CFString) -> String? {
    var result: CFTypeRef?
    AXUIElementCopyAttributeValue(item, attribute, &result)
    return result as? String
}

func dictationItem(pid: pid_t, starting: Bool) async throws -> AXUIElement {
    guard AXIsProcessTrusted() else {
        throw AdapterError("Allow CW’s ServiceAgent in Privacy & Security → Accessibility to control Dictation.", notStarted: starting)
    }
    let app = AXUIElementCreateApplication(pid)
    var raw: CFTypeRef?
    var result = AXError.noValue
    // Launch Services can return before the newly focused app publishes its menu.
    for attempt in 0..<5 {
        result = AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &raw)
        if result != .cannotComplete && result != .noValue { break }
        if attempt < 4 { try await Task.sleep(for: .milliseconds(100)) }
    }
    guard result == .success,
          let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else {
        throw AdapterError("Terminal’s menu bar is unavailable (AX \(result.rawValue)).", notStarted: starting)
    }
    let menus = list(raw as! AXUIElement, kAXChildrenAttribute as CFString)
    let titles = starting ? ["Start Dictation", "开始听写", "開始聽寫"] : ["Stop Dictation", "End Dictation", "停止听写", "结束听写", "停止聽寫", "結束聽寫"]
    for entry in menus {
        for menu in list(entry, kAXChildrenAttribute as CFString) {
            for item in list(menu, kAXChildrenAttribute as CFString) {
                let title = text(item, kAXTitleAttribute as CFString) ?? ""
                if titles.contains(where: { title == $0 || title == $0 + "…" || title == $0 + "..." }) {
                    return item
                }
            }
        }
    }
    throw AdapterError("Terminal’s \(starting ? "Start" : "Stop") Dictation menu item is unavailable. Check System Settings → Keyboard → Dictation.", notStarted: starting)
}

func activateTerminal() async throws -> NSRunningApplication {
    let id = "com.apple.Terminal"
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
        throw AdapterError("Terminal is unavailable.")
    }
    return try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
}

final class TerminalActions {
    private var holds: [String: NSRunningApplication] = [:]

    func perform(_ message: [String:String]) async throws {
        guard let invocation = message["invocation"] else { throw AdapterError("Missing invocation") }
        switch (message["action"], message["type"]) {
        case ("activate", "invoke"):
            _ = try await activateTerminal()
        case ("dictate", "begin"):
            guard holds.isEmpty else { throw AdapterError("Dictation is already active", notStarted: true) }
            let target = try await activateTerminal()
            guard target.isActive else { throw AdapterError("Terminal did not receive focus", notStarted: true) }
            let item = try await dictationItem(pid: target.processIdentifier, starting: true)
            guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else {
                throw AdapterError("Terminal could not start Dictation")
            }
            holds[invocation] = target
        case ("dictate", "end"), ("dictate", "cancel"):
            try await stop(invocation)
        default: throw AdapterError("Unknown Terminal action")
        }
    }

    private func stop(_ invocation: String) async throws {
        guard let target = holds[invocation] else { return }
        guard !target.isTerminated else { holds[invocation] = nil; return }
        // Address the original process, even when the foreground application has changed.
        let item = try await dictationItem(pid: target.processIdentifier, starting: false)
        guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else {
            throw AdapterError("Terminal could not finish Dictation")
        }
        holds[invocation] = nil
    }

    func cancelAll() async { for id in Array(holds.keys) { try? await stop(id) } }
}

func run() async throws {
    guard ProcessInfo.processInfo.environment["CW_ADAPTER_FD"] == "0" else { throw AdapterError("Launch from CouchWhip") }
    let socket = FileHandle.standardInput
    func send(_ object: [String:Any]) throws {
        try socket.write(contentsOf: JSONSerialization.data(withJSONObject: object) + Data([10]))
    }
    let actions = TerminalActions()

    guard let hello = readLine(), let request = try? JSONDecoder().decode([String:String].self, from: Data(hello.utf8)),
          request["type"] == "hello", request["version"] == "1" else { throw AdapterError("Invalid handshake") }
    try send(["type":"ready", "version":"1", "adapter":["id":"xyz.arianet.CW.Terminal", "name":"macOS Terminal",
             "actions":[["id":"activate","name":"Show Terminal","kind":"instant"],
                        ["id":"dictate","name":"Dictate in Terminal","kind":"hold","microphone":true]]]])
    do {
        while let line = readLine() {
            let message = try JSONDecoder().decode([String:String].self, from: Data(line.utf8))
            guard let id = message["request"] else { throw AdapterError("Missing request ID") }
            var reply = ["type":"result", "request":id]
            do { try await actions.perform(message) }
            catch {
                reply["error"] = error.localizedDescription
                if (error as? AdapterError)?.notStarted == true { reply["outcome"] = "notStarted" }
            }
            try send(reply)
        }
    } catch {
        await actions.cancelAll()
        throw error
    }
    await actions.cancelAll()
}

signal(SIGPIPE, SIG_IGN)
do { try await run() }
catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
