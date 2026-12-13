import Darwin
import Foundation
import SystemConfiguration

final class HALInstaller: NSObject, NSXPCListenerDelegate {
    private let queue = DispatchQueue(label: "xyz.arianet.couchwhip.hal")

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: HALControl.self)
        connection.exportedObject = HALInstallationRequest(uid: connection.effectiveUserIdentifier, queue: queue)
        connection.resume()
        return true
    }
}

private final class HALInstallationRequest: NSObject, HALControl {
    private let uid: uid_t
    private let queue: DispatchQueue

    init(uid: uid_t, queue: DispatchQueue) {
        self.uid = uid
        self.queue = queue
    }

    func installDriver(_ data: Data, reply: @escaping (String?) -> Void) {
        guard data.count <= HALDriverContents.payloadLimit else {
            reply("The audio driver package exceeds the size limit.")
            return
        }
        update(with: data, reply: reply)
    }

    func uninstallDriver(reply: @escaping (String?) -> Void) {
        update(with: nil, reply: reply)
    }

    private func update(with data: Data?, reply: @escaping (String?) -> Void) {
        queue.async {
            do {
                var console: uid_t = 0
                guard self.uid != 0, SCDynamicStoreCopyConsoleUser(nil, &console, nil) != nil, console == self.uid else {
                    throw HALInstallError("Only the active console user can manage the audio driver.")
                }
                let contents = try data.map { try PropertyListDecoder().decode(HALDriverContents.self, from: $0) }
                let installer = HALDriverFiles(directory: URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL", isDirectory: true),
                                               owner: 0)
                try installer.update(contents)
                reply(nil)
            } catch {
                reply(error.localizedDescription)
            }
        }
    }
}

/// All operations are confined to a named package inside the supplied HAL directory.
struct HALDriverFiles {
    let directory: URL
    let owner: uid_t
    private let files = FileManager.default

    func update(_ contents: HALDriverContents?) throws {
        try requireSafeDirectory(directory, optional: false)
        let destination = directory.appending(path: HALDriverContents.bundleName)
        let existing = try requireSafeDirectory(destination, optional: true)
        if existing { try HALDriverContents.checkSignature(destination) }
        guard let contents else {
            if existing {
                let staging = try makeStagingDirectory()
                defer { discardStagingDirectory(staging) }
                // Removing the name atomically stops discovery of a half-deleted bundle.
                try files.moveItem(at: destination, to: staging.appending(path: HALDriverContents.bundleName))
            }
            let stagingParent = directory.appending(path: ".CouchWhipAudio.staging", directoryHint: .isDirectory)
            if try requireSafeDirectory(stagingParent, optional: true) {
                try files.removeItem(at: stagingParent)
            }
            if existing { reloadCoreAudio() }
            return
        }

        let staging = try makeStagingDirectory()
        defer { discardStagingDirectory(staging) }
        let staged = staging.appending(path: HALDriverContents.bundleName)
        try contents.write(to: staged)
        try HALDriverContents.checkSignature(staged)
        if existing {
            guard renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 else { throw posixError() }
        } else {
            guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw posixError() }
        }
        try DriverQuarantine.clear(destination)
        reloadCoreAudio()
    }

    /// SIP rejects `launchctl kickstart` of coreaudiod. A normal SIGTERM lets launchd respawn it.
    private func reloadCoreAudio() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = ["-TERM", "coreaudiod"]
        try? task.run()
        task.waitUntilExit()
    }

    private func makeStagingDirectory() throws -> URL {
        let parent = directory.appending(path: ".CouchWhipAudio.staging", directoryHint: .isDirectory)
        if mkdir(parent.path, 0o700) != 0, errno != EEXIST { throw posixError() }
        try requireSafeDirectory(parent, optional: false)
        let stage = parent.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        guard mkdir(stage.path, 0o700) == 0 else { throw posixError() }
        return stage
    }

    private func discardStagingDirectory(_ stage: URL) {
        try? files.removeItem(at: stage)
        _ = rmdir(stage.deletingLastPathComponent().path)
    }

    @discardableResult
    private func requireSafeDirectory(_ path: URL, optional: Bool) throws -> Bool {
        var attributes = stat()
        if lstat(path.path, &attributes) != 0 {
            if optional, errno == ENOENT { return false }
            throw posixError()
        }
        guard attributes.st_mode & S_IFMT == S_IFDIR, attributes.st_uid == owner,
              attributes.st_mode & 0o022 == 0 else {
            throw HALInstallError("CouchWhip cannot replace the unexpected item at \(path.path).")
        }
        return true
    }

    private func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
