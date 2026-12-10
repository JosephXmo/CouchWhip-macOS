import Darwin
import Foundation

/// An advisory lock distinguishes a stopped owner from another live Agent using this path.
final class ExternalAdapterListener {
    let path: String
    private let source: DispatchSourceRead

    init(queue: DispatchQueue, acceptPeer: @escaping (FileHandle) -> Void) throws {
        let manager = FileManager.default
        let group = Bundle.main.object(forInfoDictionaryKey: "CWAdapterSocketGroup") as? String
        let base: URL
        if let group {
            guard let container = manager.containerURL(forSecurityApplicationGroupIdentifier: group) else {
                throw POSIXError(.EACCES)
            }
            base = container
        } else { base = manager.temporaryDirectory }
        let directory = base.appendingPathComponent("cw", isDirectory: true)
        path = directory.appendingPathComponent("v1").path
        var address = sockaddr_un()
        let name = path.utf8CString
        guard name.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        let created = mkdir(directory.path, 0o700)
        guard created == 0 || errno == EEXIST else { throw Self.posixError() }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { throw POSIXError(.EACCES) }

        let lockFD = open(directory.appendingPathComponent("owner.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lockFD >= 0 else { throw Self.posixError() }
        let owner = FileHandle(fileDescriptor: lockFD, closeOnDealloc: true)
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw Self.posixError() }
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw POSIXError(.EEXIST) }
            guard unlink(path) == 0 else { throw Self.posixError() }
        } else if errno != ENOENT { throw Self.posixError() }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.posixError() }
        let socketHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Self.posixError() }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sa_family_t>.size + MemoryLayout<UInt8>.size + name.count)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name.map { UInt8(bitPattern: $0) }) }
        let length = socklen_t(address.sun_len)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0 else { throw Self.posixError() }
        guard chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            let error = Self.posixError()
            unlink(path)
            throw error
        }
        let socketPath = path
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            // Bound each dispatch so already authenticated action connections can make progress.
            for _ in 0..<16 {
                let peer = accept(fd, nil, nil)
                if peer < 0 { return }
                let endpoint = FileHandle(fileDescriptor: peer, closeOnDealloc: true)
                var uid: uid_t = 0, gid: gid_t = 0
                if getpeereid(peer, &uid, &gid) == 0 && uid == geteuid() &&
                    fcntl(peer, F_SETFD, FD_CLOEXEC) == 0 {
                    acceptPeer(endpoint)
                }
            }
        }
        source.setCancelHandler {
            unlink(socketPath)
            try? socketHandle.close()
            try? owner.close()
        }
        source.activate()
    }

    deinit { source.cancel() }

    static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
