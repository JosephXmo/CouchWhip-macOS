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

    enum PermissionPrompt: String, Identifiable {
        case loginItems
        case inputMonitoring

        var id: String { rawValue }

        var title: String {
            switch self {
            case .loginItems: "Allow CouchWhip in the Background"
            case .inputMonitoring: "Allow Input Monitoring"
            }
        }

        var explanation: String {
            switch self {
            case .loginItems:
                "CouchWhip registered ServiceAgent and ServiceDaemon so they can run in the background. macOS shows a notification for Login Items. Open System Settings from that notification and allow CouchWhip. Input Monitoring is requested only when a remote needs it."
            case .inputMonitoring:
                "Capturing a remote needs ServiceDaemon to monitor input. System Settings is open to Privacy & Security → Input Monitoring. Turn ServiceDaemon on, then try Capture again."
            }
        }
    }

    let agent = AgentRegistration.service
    let daemon = SMAppService.daemon(plistName: CaptureEndpoint.plistName)
    @Published private(set) var message = ""
    @Published private(set) var working = false
    @Published private(set) var permissionPrompt: PermissionPrompt?
    @Published private(set) var installed = false
    @Published private(set) var agentStatus: SMAppService.Status = .notRegistered
    @Published private(set) var daemonStatus: SMAppService.Status = .notRegistered
    @Published private(set) var driverRevision = 0
    private let log = Logger(subsystem: "xyz.arianet.CouchWhip", category: "Setup")
    private var task: Task<Void, Never>?
    private let pendingKey = "CouchWhip.pendingServiceSetup"
    var openSettingsURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    var servicesReady: Bool { agentStatus == .enabled && daemonStatus == .enabled }
    var canCancel: Bool { working && task != nil }

    func resumePending() {
        guard task == nil, UserDefaults.standard.string(forKey: pendingKey) != nil else { return }
        enable()
    }

    func refresh() {
        let agentState = agent.status
        let daemonState = daemon.status
        if agentState != agentStatus { agentStatus = agentState }
        if daemonState != daemonStatus { daemonStatus = daemonState }
        let hasJobs = [agentState, daemonState].contains { [.enabled, .requiresApproval].contains($0) }
        if installed != hasJobs { installed = hasJobs }
    }

    func dismissPermissionPrompt() { permissionPrompt = nil }

    func presentLoginItemsAuthorization() {
        permissionPrompt = .loginItems
        message = "Allow CouchWhip to run in the background. Use the system notification to open Login Items settings."
    }

    func presentInputMonitoringAuthorization() {
        permissionPrompt = .inputMonitoring
        message = "Allow ServiceDaemon in Privacy & Security → Input Monitoring, then try Capture again."
        if let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            openSettingsURL(pane)
        }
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
                    let plist = service == .agent ? AgentEndpoint.plistName : CaptureEndpoint.plistName
                    let folder = service == .agent ? "LaunchAgents" : "LaunchDaemons"
                    let bundle = try jobBundle(plistName: plist, folder: folder)
                    _ = LSRegisterURL(bundle as CFURL, true)
                    do { try job.register() }
                    catch { if job.status != .requiresApproval { throw error } }
                    if job.status == .requiresApproval {
                        presentLoginItemsAuthorization()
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
        let delegate = ModelDriverOpenDelegate()
        ModelDriverOpenPanel.configure(picker)
        picker.delegate = delegate
        picker.title = "Import Model Driver"
        picker.prompt = "Import"
        picker.message = "Select a signed model driver bundle."
        if let directory = ProcessInfo.processInfo.environment["CW_MODEL_DRIVER_PANEL_DIRECTORY"], !directory.isEmpty {
            picker.directoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        }
        guard picker.runModal() == .OK, let url = picker.url else { return }
        importModelDriver(at: url)
    }

    func inspectModelDriver(at url: URL) {
        importModelDriver(at: url)
    }

    private func importModelDriver(at url: URL) {
        guard !working else { return }
        working = true
        message = "Importing model driver…"
        Task {
            defer { working = false }
            do {
                let identifier = try await Task.detached(priority: .userInitiated) {
                    try ModelDriverStore.install(from: url).identifier
                }.value
                driverRevision += 1
                message = "Imported \(identifier)."
            } catch { message = "\(url.lastPathComponent) · \(error.localizedDescription)" }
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
            if capture {
                guard try await authorizeInputMonitoring() else { return }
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

    func enable() {
        guard task == nil, !working else { return }
        UserDefaults.standard.set("register", forKey: pendingKey)
        working = true
        task = Task {
            defer { working = false; task = nil; refresh() }
            do {
                try await registerBackgroundServices()
                if agent.status == .requiresApproval || daemon.status == .requiresApproval {
                    presentLoginItemsAuthorization()
                    try await waitForApproval()
                }
                guard agent.status == .enabled && daemon.status == .enabled else {
                    throw setupError("Background service registration did not complete.")
                }
                message = "Connecting to ServiceAgent…"
                try await connectToAgent()
                message = "ServiceAgent and ServiceDaemon are registered to run in the background."
                UserDefaults.standard.removeObject(forKey: pendingKey)
            } catch is CancellationError {
                message = "Setup cancelled."
            } catch {
                UserDefaults.standard.removeObject(forKey: pendingKey)
                message = error.localizedDescription
                log.error("Setup failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Used by the hardware acceptance test after background registration. Capture checks Input Monitoring on its own.
    func beginExclusiveCapture() async throws {
        guard try await authorizeInputMonitoring() else {
            throw setupError(message.isEmpty ? "Input Monitoring is not authorized." : message)
        }
        message = "Opening RC003 and connecting its decoder…"
        try await acquireAndConfirm()
        log.notice("Real RC003 exclusive acquire succeeded")
        message = "RC003 is captured."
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
        // The root daemon and the agent container are unreachable once the jobs are gone.
        if daemon.status == .enabled {
            do { try await HALManagement.uninstallInstalledDriver() }
            catch { failures.append(error.localizedDescription) }
        }
        if agent.status == .enabled {
            do {
                let problem: String? = try await agentRequest(timeout: 8, minimumVersion: 8) { proxy, done in
                    proxy.discardServiceFiles { done($0) }
                }
                if let problem { failures.append(problem) }
            } catch let error as NSError where error.domain == Self.agentTransportError || error.localizedDescription.contains("incompatible protocol") {
                // An agent that is already gone, or older than the file-removal call, is still unregistered below.
            } catch { failures.append(error.localizedDescription) }
        }
        for job in [agent, daemon] where [.enabled, .requiresApproval].contains(job.status) {
            do { try await job.unregister() } catch { failures.append(error.localizedDescription) }
        }
        do { try Self.removeAdapterSocketAfterBootout() }
        catch { failures.append(error.localizedDescription) }
        permissionPrompt = nil
        message = failures.joined(separator: "\n")
    }

    /// The agent creates this directory in the shared app group. Imported drivers live in the sibling `Model Drivers` directory and stay.
    static func removeAdapterSocket(in group: URL) throws {
        let root = group.standardizedFileURL.resolvingSymlinksInPath()
        let socket = root.appendingPathComponent("cw", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        guard socket.deletingLastPathComponent().path == root.path, socket.lastPathComponent == "cw" else {
            throw NSError(domain: "CouchWhip.Setup", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Refusing to remove \(socket.path)."
            ])
        }
        var directory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: socket.path, isDirectory: &directory), directory.boolValue else { return }
        try FileManager.default.removeItem(at: socket)
    }

    private static func removeAdapterSocketAfterBootout() throws {
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "9SC32G83UR.xyz.arianet.couchwhip") else {
            return
        }
        try removeAdapterSocket(in: group)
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
        while agent.status == .requiresApproval || daemon.status == .requiresApproval {
            try await Task.sleep(for: .seconds(1))
        }
    }

    private func registerBackgroundServices() async throws {
        let host = try jobBundle(plistName: AgentEndpoint.plistName, folder: "LaunchAgents")
        let helper = try jobBundle(plistName: CaptureEndpoint.plistName, folder: "LaunchDaemons")
        _ = LSRegisterURL(helper as CFURL, true)
        _ = LSRegisterURL(host as CFURL, true)
        for job in [agent, daemon] {
            try Task.checkCancellation()
            try await register(job)
        }
    }

    private func register(_ job: SMAppService) async throws {
        guard job.status != .enabled && job.status != .requiresApproval else { return }
        do { try job.register() }
        catch {
            if job.status == .requiresApproval { return }
            try await Task.sleep(for: .milliseconds(400))
            guard job.status != .enabled && job.status != .requiresApproval else { return }
            do { try job.register() }
            catch {
                if job.status == .requiresApproval { return }
                throw Self.registrationFailure(error)
            }
        }
    }

    /// SMAppService logs this as `Register error: 1`. It is EPERM, not a TCC denial.
    static func registrationFailure(_ error: Error) -> NSError {
        let ns = error as NSError
        let denied = ns.domain == NSPOSIXErrorDomain && ns.code == Int(EPERM)
            || ns.localizedDescription.localizedCaseInsensitiveContains("not permitted")
        let text = denied
            ? "SMAppService.register() returned Operation not permitted (error 1). macOS still has a ServiceDaemon record with an empty app path from the CouchWhip.app in the Trash, so that old job cannot be replaced."
            : ns.localizedDescription
        return NSError(domain: "CouchWhip.Setup", code: Int(EPERM), userInfo: [
            NSLocalizedDescriptionKey: text,
            NSUnderlyingErrorKey: ns
        ])
    }

    /// Input Monitoring is checked only when capture needs it. Login Items approval is not a prerequisite for this prompt.
    private func authorizeInputMonitoring() async throws -> Bool {
        let allowed: Bool
        do {
            allowed = try await checkRootWithRetry()
        } catch let error as NSError where error.domain == Self.daemonTransportError {
            // The stored daemon item can keep an empty container URL (fullPath is nil, spawn EX_CONFIG)
            // after the app bundle moves. Register again from this copy so launchd can resolve it.
            message = "Restoring the approved ServiceDaemon registration…"
            try await daemon.unregister()
            try await register(daemon)
            if daemon.status == .requiresApproval {
                presentLoginItemsAuthorization()
                return false
            }
            guard daemon.status == .enabled else {
                throw setupError("ServiceDaemon registration did not complete.")
            }
            return try await finishInputMonitoringCheck(try await checkRootWithRetry())
        }
        return try await finishInputMonitoringCheck(allowed)
    }

    private func finishInputMonitoringCheck(_ currentlyAllowed: Bool) async throws -> Bool {
        if currentlyAllowed { return true }
        let helper = try jobBundle(plistName: CaptureEndpoint.plistName, folder: "LaunchDaemons")
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = false
        _ = try await NSWorkspace.shared.openApplication(at: helper, configuration: config)
        presentInputMonitoringAuthorization()
        var allowed = false
        let deadline = ContinuousClock.now + .seconds(20)
        while !allowed && ContinuousClock.now < deadline {
            try await Task.sleep(for: .seconds(1))
            allowed = try await checkRootWithRetry()
        }
        return allowed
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
            try await register(agent)
            if agent.status == .requiresApproval { presentLoginItemsAuthorization() }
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

    /// A missing Mach service (XPC 4097/4099) and a deliver deadline are the same failure:
    /// launchd accepted the daemon job but could not spawn it, so the privileged port stays inactive.
    static func daemonIsUnreachable(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && [4097, 4099].contains(error.code) { return true }
        if error.domain == "CouchWhip.ProviderHost" { return true }
        let text = error.localizedDescription
        return text.contains("did not reply") || text.contains("Provider timed out")
    }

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
            if Self.daemonIsUnreachable(error) {
                throw NSError(domain: Self.daemonTransportError, code: error.code, userInfo: [
                    NSLocalizedDescriptionKey: "ServiceAgent could not reach ServiceDaemon (\(error.localizedDescription))."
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

enum ModelDriverOpenPanel {
    /// `UTType.bundle` conforms to a directory. Restricting the panel to that type
    /// disables a `.bundle` package Launch Services has typed as a plain folder,
    /// which is how a driver copied to the Desktop is presented. The delegate
    /// accepts the extension instead, and packages are not opened as folders.
    static func configure(_ panel: NSOpenPanel) {
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.resolvesAliases = true
        panel.allowedContentTypes = []
    }
}

final class ModelDriverOpenDelegate: NSObject, NSOpenSavePanelDelegate {
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        if url.pathExtension.caseInsensitiveCompare("bundle") == .orderedSame { return true }
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    func panel(_ sender: Any, validate url: URL) throws {
        guard url.pathExtension.caseInsensitiveCompare("bundle") == .orderedSame else {
            throw CocoaError(.fileReadInvalidFileName, userInfo: [
                NSLocalizedDescriptionKey: "Select a model driver bundle (.bundle)."
            ])
        }
    }
}
