import AppKit
import Combine
import Core
import CoreServices
import OSLog
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ServiceSetup: ObservableObject {
    enum BackgroundService: String {
        case agent = "ServiceAgent"
        case daemon = "ServiceDaemon"
    }

    let agent = AgentRegistration.service
    let daemon = SMAppService.daemon(plistName: "xyz.arianet.CouchWhip.capture.plist")
    @Published private(set) var message = ""
    @Published private(set) var working = false
    @Published private(set) var verified = false
    @Published private(set) var installed = false
    @Published private(set) var agentStatus: SMAppService.Status = .notRegistered
    @Published private(set) var daemonStatus: SMAppService.Status = .notRegistered
    @Published private(set) var driverRevision = 0
    private let log = Logger(subsystem: "xyz.arianet.CouchWhip", category: "Setup")
    private var task: Task<Void, Never>?
    private let pendingKey = "CouchWhip.pendingServiceSetup"

    var servicesReady: Bool { agentStatus == .enabled && daemonStatus == .enabled }
    var canCancel: Bool { working && task != nil }

    func resumePending() {
        guard task == nil, let intent = UserDefaults.standard.string(forKey: pendingKey) else { return }
        enable(capture: intent == "capture")
    }

    func refresh() {
        let agentState = agent.status
        let daemonState = daemon.status
        if agentState != agentStatus { agentStatus = agentState }
        if daemonState != daemonStatus { daemonStatus = daemonState }
        let hasJobs = [agentState, daemonState].contains { [.enabled, .requiresApproval].contains($0) }
        if installed != hasJobs { installed = hasJobs }
        if !servicesReady && verified { verified = false }
    }

    func status(of service: BackgroundService) -> SMAppService.Status {
        service == .agent ? agentStatus : daemonStatus
    }

    func changeRegistration(for service: BackgroundService, register: Bool) {
        guard !working else { return }
        working = true
        task = Task {
            defer { task = nil; working = false; refresh() }
            let job = service == .agent ? agent : daemon
            do {
                if register {
                    let plist = service == .agent ? AgentEndpoint.plistName : "xyz.arianet.CouchWhip.capture.plist"
                    let folder = service == .agent ? "LaunchAgents" : "LaunchDaemons"
                    let bundle = try jobBundle(plistName: plist, folder: folder)
                    _ = LSRegisterURL(bundle as CFURL, true)
                    do { try job.register() }
                    catch { if job.status != .requiresApproval { throw error } }
                    if job.status == .requiresApproval {
                        message = "Approve \(service.rawValue) in Login Items."
                        SMAppService.openSystemSettingsLoginItems()
                    } else if job.status == .enabled {
                        message = "\(service.rawValue) registered."
                    } else {
                        throw setupError("\(service.rawValue) registration did not complete.")
                    }
                } else {
                    try await job.unregister()
                    message = "\(service.rawValue) unregistered."
                }
            } catch { message = error.localizedDescription }
        }
    }

    func chooseModelDriver() {
        guard !working else { return }
        let picker = NSOpenPanel()
        picker.title = "Import Model Driver"
        picker.prompt = "Open"
        picker.allowedContentTypes = [.application]
        if let extensionType = UTType("com.apple.application-and-system-extension") {
            picker.allowedContentTypes.append(extensionType)
        }
        picker.treatsFilePackagesAsDirectories = false
        picker.message = "Select a signed app to import its model driver. A standalone .appex can only be validated."
        guard picker.runModal() == .OK, let url = picker.url else { return }
        if url.pathExtension.lowercased() == "appex" {
            inspectModelDriver(at: url)
            return
        }
        working = true
        message = "Importing model driver…"
        Task {
            defer { working = false }
            do {
                let identifier = try await Task.detached(priority: .userInitiated) {
                    try ModelDriverStore.install(from: url).identifier
                }.value
                driverRevision += 1
                message = "Imported \(identifier). macOS may require enabling it in Login Items & Extensions."
            } catch { message = error.localizedDescription }
        }
    }

    func inspectModelDriver(at url: URL) {
        Task {
            do {
                message = try await Task.detached(priority: .userInitiated) {
                    let entry = try ModelDriverStore.inspectExtension(at: url)
                    return "\(entry.identifier) passed validation. To import this driver, select the signed app that contains it."
                }.value
            } catch {
                message = "\(url.lastPathComponent) · \(error.localizedDescription)"
            }
        }
    }

    func chooseAdapter() {
        guard !working else { return }
        let picker = NSOpenPanel()
        picker.title = "Launch Action Adapter"
        picker.prompt = "Launch"
        guard picker.runModal() == .OK, let url = picker.url else { return }
        loadAdapter(at: url)
    }

    func runDiagnostic(dummy: Bool) {
        guard !working else { return }
        working = true
        task = Task {
            defer { task = nil; working = false }
            do {
                message = try await agentRequest(minimumVersion: dummy ? 2 : 1) { proxy, done in
                    if dummy {
                        proxy.testDummyRemote { result, error in
                            done(error ?? result ?? "Empty reply from the background service.")
                        }
                    } else {
                        proxy.runSimulation { downs, ups, samples, error in
                            done(error ?? "Key down \(downs)  •  Key up \(ups)  •  PCM samples \(samples)")
                        }
                    }
                }
            } catch { message = error.localizedDescription }
        }
    }

    private func loadAdapter(at url: URL) {
        guard !working else { return }
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            working = true
            task = Task {
                defer { task = nil; working = false }
                do {
                    let problem: String? = try await agentRequest { agent, done in
                        agent.loadAdapter(bookmark: bookmark, reply: done)
                    }
                    message = problem ?? "Adapter loaded."
                } catch { message = error.localizedDescription }
            }
        } catch { message = error.localizedDescription }
    }

    func changeCapture(for device: ConnectedRemote, capture: Bool) async {
        guard !working else { return }
        do {
            if capture && !verified {
                guard try await checkRootWithRetry() else {
                    let helper = try jobBundle(plistName: "xyz.arianet.CouchWhip.capture.plist", folder: "LaunchDaemons")
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.createsNewApplicationInstance = true
                    configuration.activates = false
                    _ = try await NSWorkspace.shared.openApplication(at: helper, configuration: configuration)
                    message = "Allow ServiceDaemon in Privacy & Security → Input Monitoring, then try Capture again."
                    return
                }
                verified = true
            }
            let problem: String? = try await agentRequest { agent, done in
                if capture { agent.captureRemote(registryID: device.id, reply: done) }
                else { agent.releaseRemote(registryID: device.id, reply: done) }
            }
            message = problem ?? ""
        } catch {
            message = error.localizedDescription
        }
    }

    func enable(capture: Bool = false) {
        guard task == nil, !working else { return }
        UserDefaults.standard.set(capture ? "capture" : "register", forKey: pendingKey)
        working = true
        verified = false
        task = Task {
            defer { working = false; task = nil; refresh() }
            do {
                let host = try jobBundle(plistName: AgentEndpoint.plistName, folder: "LaunchAgents")
                let helper = try jobBundle(plistName: "xyz.arianet.CouchWhip.capture.plist", folder: "LaunchDaemons")
                _ = LSRegisterURL(helper as CFURL, true)
                _ = LSRegisterURL(host as CFURL, true)
                for job in [agent, daemon] {
                    try Task.checkCancellation()
                    if job.status != .enabled && job.status != .requiresApproval {
                        do { try job.register() }
                        catch { if job.status != .requiresApproval { throw error } }
                    }
                }
                try await waitForApproval()

                message = "Connecting to ServiceAgent…"
                try await connectToAgent()

                message = "Checking input monitoring for ServiceDaemon…"
                var allowed: Bool
                do {
                    allowed = try await checkRootWithRetry()
                } catch let error as NSError where error.domain == Self.daemonTransportError {
                    // BTM can mark a newly approved job enabled before launchd publishes its Mach service.
                    // Repair that specific missing path once using the owning app's SMAppService.
                    message = "Restoring the approved ServiceDaemon registration…"
                    try Task.checkCancellation()
                    try await daemon.unregister()
                    do { try daemon.register() }
                    catch { if daemon.status != .requiresApproval { throw error } }
                    try await waitForApproval()
                    allowed = try await checkRootWithRetry()
                }
                log.notice("Daemon preflight granted=\(allowed)")
                if !allowed {
                    // Launch the actual daemon bundle once as the console user so TCC
                    // can present its own consent UI. Do not send privileged arguments.
                    let config = NSWorkspace.OpenConfiguration()
                    config.createsNewApplicationInstance = true
                    config.activates = false
                    _ = try await NSWorkspace.shared.openApplication(at: helper, configuration: config)
                    _ = LSRegisterURL(helper as CFURL, true)
                    message = "Allow ServiceDaemon to monitor input in the macOS prompt. Setup will continue automatically."
                    try await Task.sleep(for: .seconds(12))
                    allowed = try await checkRootWithRetry()
                    if !allowed, let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                        message = "Enable ServiceDaemon in Input Monitoring. CouchWhip will verify the permission automatically."
                        NSWorkspace.shared.open(pane)
                    }
                }
                while !allowed {
                    try await Task.sleep(for: .seconds(12))
                    allowed = try await checkRootWithRetry()
                }
                try Task.checkCancellation()
                verified = true
                if capture {
                    message = "Opening RC003 and connecting its decoder…"
                    try await acquireAndConfirm()
                    log.notice("Real RC003 exclusive acquire succeeded")
                    message = "RC003 is captured."
                } else {
                    message = "Services registered. ServiceDaemon has input monitoring access."
                }
                UserDefaults.standard.removeObject(forKey: pendingKey)
            } catch is CancellationError {
                message = "Setup cancelled."
            } catch {
                UserDefaults.standard.removeObject(forKey: pendingKey)
                message = error.localizedDescription
                log.error("Setup or capture failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func cancel() {
        UserDefaults.standard.removeObject(forKey: pendingKey)
        task?.cancel()
    }

    func unregister() async {
        guard !working else { return }
        working = true
        defer { working = false; refresh() }
        UserDefaults.standard.removeObject(forKey: pendingKey)
        var failures: [String] = []
        for job in [agent, daemon] where [.enabled, .requiresApproval].contains(job.status) {
            do { try await job.unregister() } catch { failures.append(error.localizedDescription) }
        }
        verified = false
        message = failures.joined(separator: "\n")
    }

    private func acquireAndConfirm() async throws {
        let _: Bool = try await agentRequest { agent, done in agent.startExclusive { done(true) } }
        do {
            let deadline = ContinuousClock.now + .seconds(20)
            var lastDetail = ""
            repeat {
                try Task.checkCancellation()
                let (phase, detail): (String, String) = try await agentRequest { agent, done in
                    agent.exclusiveStatus { done(($0, $1)) }
                }
                if !detail.isEmpty { lastDetail = detail }
                switch phase {
                case "active": return
                case "starting": try await Task.sleep(for: .milliseconds(150))
                default: throw setupError(detail.isEmpty ? "Capture stopped (\(phase))." : detail)
                }
            } while ContinuousClock.now < deadline
            let context = lastDetail.isEmpty ? "" : "\n" + lastDetail
            throw setupError("Timed out waiting for RC003 capture." + context)
        } catch {
            let _: Bool? = try? await agentRequest { agent, done in agent.stopExclusive { done(true) } }
            throw error
        }
    }

    private func waitForApproval() async throws {
        if [agent, daemon].contains(where: { $0.status == .requiresApproval }) {
            message = "Approve CouchWhip in Login Items. Setup will continue automatically."
            SMAppService.openSystemSettingsLoginItems()
            while [agent, daemon].contains(where: { $0.status == .requiresApproval }) {
                try await Task.sleep(for: .seconds(1))
            }
        }
        guard agent.status == .enabled && daemon.status == .enabled else {
            throw setupError("Background service registration did not complete.")
        }
    }

    nonisolated private static let agentTransportError = "CouchWhip.PanelToServiceAgent"

    func connectToAgent() async throws {
        // An enabled job left behind by an incomplete Debug build may still be in EX_CONFIG.
        do {
            let _: Bool = try await agentRequest(timeout: 8) { _, done in done(true) }
        } catch let error as NSError where error.domain == Self.agentTransportError {
            try Task.checkCancellation()
            message = "Restoring the ServiceAgent registration…"
            try await agent.unregister()
            do { try agent.register() }
            catch { if agent.status != .requiresApproval { throw error } }
            try await waitForApproval()
            let _: Bool = try await agentRequest(timeout: 8) { _, done in done(true) }
        }
    }

    private(set) lazy var hasDummyFixture: Bool = {
        guard let url = try? jobBundle(plistName: AgentEndpoint.plistName, folder: "LaunchAgents"),
              let host = Bundle(url: url), let catalog = try? ProviderCatalog(host: host) else { return false }
        return (try? catalog.select(.voiceFixture)) != nil
    }()

    private static let daemonTransportError = "CouchWhip.ServiceAgentToDaemon"

    private func checkRootWithRetry() async throws -> Bool {
        for delay in [200, 600, 1200] {
            do { return try await checkRoot() }
            catch let error as NSError where error.domain == Self.daemonTransportError {
                try await Task.sleep(for: .milliseconds(delay))
            }
        }
        return try await checkRoot()
    }

    private func checkRoot() async throws -> Bool {
        let result: (Bool, NSError?) = try await agentRequest { proxy, done in
            proxy.checkCaptureAccess { done(($0, $1)) }
        }
        if let error = result.1 {
            if error.domain == NSCocoaErrorDomain && [4097, 4099].contains(error.code) {
                throw NSError(domain: Self.daemonTransportError, code: error.code, userInfo: [
                    NSLocalizedDescriptionKey: "ServiceAgent could not reach ServiceDaemon (XPC \(error.code))."
                ])
            }
            throw error
        }
        return result.0
    }

    private func jobBundle(plistName: String, folder: String) throws -> URL {
        let app = Bundle.main.bundleURL
        let plist = app.appendingPathComponent("Contents/Library/\(folder)/\(plistName)")
        let job = try PropertyListDecoder().decode(EmbeddedJob.self, from: Data(contentsOf: plist))
        let executable = app.appendingPathComponent(job.BundleProgram)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw setupError("Missing service executable: \(executable.path). Rebuild the CouchWhip target.")
        }
        return executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private struct EmbeddedJob: Decodable {
        let BundleProgram: String
    }

    func agentRequest<T: Sendable>(timeout: TimeInterval = 20, minimumVersion: Int = AgentEndpoint.protocolVersion,
                                   _ send: @escaping (CouchWhipAgentProtocol, @escaping (T) -> Void) -> Void) async throws -> T {
        try Task.checkCancellation()
        let link = NSXPCConnection(machServiceName: AgentEndpoint.machServiceName)
        link.setCodeSigningRequirement(AgentEndpoint.agentRequirement)
        link.remoteObjectInterface = NSXPCInterface(with: CouchWhipAgentProtocol.self)
        let (results, sink) = AsyncThrowingStream<T, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let disconnected = Self.agentConnectionError("Lost connection to ServiceAgent.")
        link.interruptionHandler = { sink.finish(throwing: disconnected) }
        link.invalidationHandler = { sink.finish(throwing: disconnected) }
        let deadline = DispatchWorkItem {
            sink.finish(throwing: Self.agentConnectionError("ServiceAgent did not reply within \(Int(timeout)) seconds."))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        link.resume()
        defer { deadline.cancel(); link.invalidate() }
        guard let proxy = link.remoteObjectProxyWithErrorHandler({
            sink.finish(throwing: Self.agentConnectionError("The panel could not reach ServiceAgent: \($0.localizedDescription)"))
        }) as? CouchWhipAgentProtocol else { throw CocoaError(.xpcConnectionInvalid) }
        proxy.status { version, _ in
            guard (minimumVersion...AgentEndpoint.protocolVersion).contains(version) else {
                sink.finish(throwing: self.setupError("ServiceAgent has an incompatible protocol version."))
                return
            }
            send(proxy) { value in sink.yield(value); sink.finish() }
        }
        for try await value in results { return value }
        throw CancellationError()
    }

    nonisolated private static func agentConnectionError(_ description: String) -> NSError {
        NSError(domain: agentTransportError, code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }

    nonisolated private func setupError(_ description: String) -> NSError {
        NSError(domain: "CouchWhip.Setup", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }
}
