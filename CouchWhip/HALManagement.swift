import Combine
import CoreAudio
import Foundation
import ServiceManagement

@MainActor
final class HALManagement: ObservableObject {
    private static let installedPath = "/Library/Audio/Plug-Ins/HAL/CouchWhipAudio.driver"
    private static let driverPath = "Contents/PlugIns/CouchWhipAudio.driver"
    nonisolated private static let uids = ["xyz.arianet.CouchWhip.Microphone", "xyz.arianet.CouchWhip.SelectedVoice"]
    private let daemon = SMAppService.daemon(plistName: CaptureEndpoint.plistName)

    @Published private(set) var isInstalled = false
    @Published private(set) var working = false
    @Published private(set) var message = ""
    @Published private(set) var requiresRestart = false
    @Published private var daemonAvailable = false
    private var audioQuery: Task<Void, Never>?

    var canInstall: Bool {
        daemonAvailable && !working &&
            FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appending(path: Self.driverPath).path)
    }

    var canUninstall: Bool { daemonAvailable && !working && isInstalled }

    func refresh() {
        let available = daemon.status == .enabled
        let installed = FileManager.default.fileExists(atPath: Self.installedPath)
        if daemonAvailable != available { daemonAvailable = available }
        if isInstalled != installed { isInstalled = installed }
        guard audioQuery == nil else { return }
        audioQuery = Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) { Self.uids.map(Self.deviceIsAvailable) }.value
            guard let self else { return }
            self.audioQuery = nil
            let restart = loaded.contains { $0 != self.isInstalled }
            if self.requiresRestart != restart { self.requiresRestart = restart }
        }
    }

    func install() { update(install: true) }
    func uninstall() { update(install: false) }

    private func update(install: Bool) {
        refresh()
        guard install ? canInstall : canUninstall else { return }
        working = true
        message = install ? "Installing the audio driver…" : "Uninstalling the audio driver…"
        Task {
            defer { working = false }
            do {
                if install { try await send() } else { try await Self.uninstallInstalledDriver() }
                let settled = await Self.waitUntilDriver(installed: install)
                refresh()
                if install {
                    message = settled ? "Audio driver installed." : "Audio driver installed. Core Audio has not loaded it yet. In Terminal, run sudo killall coreaudiod."
                } else {
                    message = settled ? "Audio driver uninstalled." : "Audio driver uninstalled. In Terminal, run sudo killall coreaudiod to drop it from Core Audio."
                }
            } catch {
                refresh()
                message = error.localizedDescription
            }
        }
    }

    /// ServiceDaemon owns `/Library/Audio/Plug-Ins/HAL/CouchWhipAudio.driver` and its staging directory. Only that process can delete them.
    static func uninstallInstalledDriver() async throws {
        try await perform(timeout: 8) { proxy, finish in proxy.uninstallDriver(reply: finish) }
    }

    private func send() async throws {
        let driver = Bundle.main.bundleURL.appending(path: Self.driverPath)
        let contents = try HALDriverContents.read(from: driver)
        try await Self.perform { proxy, finish in proxy.installDriver(contents, reply: finish) }
    }

    private static func perform(timeout: TimeInterval = 20, _ send: @escaping (HALControl, @escaping (String?) -> Void) -> Void) async throws {
        let connection = NSXPCConnection(machServiceName: HALEndpoint.mach, options: .privileged)
        connection.setCodeSigningRequirement(HALEndpoint.daemonRequirement)
        connection.remoteObjectInterface = NSXPCInterface(with: HALControl.self)
        let (reply, callback) = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let disconnected = error("Could not reach the CouchWhip audio driver service. Check its registration in Login Items.")
        connection.interruptionHandler = { callback.finish(throwing: disconnected) }
        connection.invalidationHandler = { callback.finish(throwing: disconnected) }
        let deadline = DispatchWorkItem {
            callback.finish(throwing: error("The audio driver service took too long to respond. Check the installed driver status."))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        connection.resume()
        defer { deadline.cancel(); connection.invalidate() }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ callback.finish(throwing: $0) }) as? HALControl else {
            throw disconnected
        }
        send(proxy) { problem in
            if let problem {
                callback.finish(throwing: error(problem))
                return
            }
            callback.yield(())
            callback.finish()
        }
        for try await _ in reply { return }
        throw CancellationError()
    }

    private static func waitUntilDriver(installed: Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        while true {
            let loaded = await Task.detached(priority: .utility) { uids.map(deviceIsAvailable) }.value
            if loaded.allSatisfy({ $0 == installed }) { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(400))
        }
    }

    nonisolated private static func deviceIsAvailable(_ uid: String) -> Bool {
        var identifier = uid as CFString
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let result = withUnsafePointer(to: &identifier) { qualifier in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), qualifier, &size, &device)
        }
        return result == noErr && device != kAudioObjectUnknown
    }

    nonisolated private static func error(_ message: String) -> NSError {
        NSError(domain: "CouchWhip.HAL", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
