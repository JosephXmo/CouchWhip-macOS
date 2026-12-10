import Darwin
import Foundation

/// Each connection is confined to the host queue. Both transports share framing and EOF handling.
final class AdapterConnection {
    static let frameLimit = 16_384
    private let endpoint: FileHandle
    private let reader: DispatchSourceRead
    private let queue: DispatchQueue
    private let lost: (String) -> Void
    private var writer: DispatchSourceWrite?
    private var outgoing = Data()
    private var process: Process?
    private var scope: URL?
    private var buffer = Data()
    private var closed = false
    private var finishing = false

    init(endpoint: FileHandle, queue: DispatchQueue, receive: @escaping (Data) throws -> Void,
         lost: @escaping (String) -> Void) throws {
        self.endpoint = endpoint
        self.queue = queue
        self.lost = lost
        let fd = endpoint.fileDescriptor
        var yes: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0 else {
            throw ExternalAdapterListener.posixError()
        }
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        reader.setCancelHandler { [endpoint] in
            // Give the peer time to consume cancel/EOF and flush its final acknowledgement.
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { try? endpoint.close() }
        }
        reader.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            do { try self.readFrames(receive) } catch { lost(error.localizedDescription) }
        }
        reader.activate()
    }

    convenience init(selected: URL, queue: DispatchQueue, receive: @escaping (Data) throws -> Void,
                     lost: @escaping (String) -> Void) throws {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw ExternalAdapterListener.posixError() }
        let endpoint = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        defer { try? child.close() }
        guard fcntl(pair[1], F_SETFD, FD_CLOEXEC) == 0 else { throw ExternalAdapterListener.posixError() }
        try self.init(endpoint: endpoint, queue: queue, receive: receive, lost: lost)
        if selected.startAccessingSecurityScopedResource() { scope = selected }
        do {
            let executable = selected.pathExtension == "app" ? Bundle(url: selected)?.executableURL : selected
            guard let executable else { throw CocoaError(.executableNotLoadable) }
            let childProcess = Process()
            childProcess.executableURL = executable
            childProcess.standardInput = child
            childProcess.environment = ["CW_ADAPTER_FD": "0", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            try childProcess.run()
            process = childProcess
        } catch {
            close()
            throw error
        }
    }

    func send(_ fields: [String: String]) throws {
        var bytes = try JSONEncoder().encode(fields)
        bytes.append(10)
        guard !closed, !finishing, bytes.count <= Self.frameLimit else { throw CocoaError(.fileWriteUnknown) }
        guard outgoing.count + bytes.count <= 64 * Self.frameLimit else { throw POSIXError(.ENOBUFS) }
        outgoing.append(bytes)
        try flush()
    }

    private func flush() throws {
        while !outgoing.isEmpty {
            let count = outgoing.withUnsafeBytes { Darwin.send(endpoint.fileDescriptor, $0.baseAddress, $0.count, 0) }
            if count > 0 {
                outgoing.removeFirst(count)
                continue
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                if writer == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: endpoint.fileDescriptor, queue: queue)
                    source.setEventHandler { [weak self] in
                        guard let self, !self.closed else { return }
                        do { try self.flush() } catch { self.lost(error.localizedDescription) }
                    }
                    writer = source
                    source.activate()
                }
                return
            }
            throw ExternalAdapterListener.posixError()
        }
        writer?.cancel()
        writer = nil
        if finishing { finishClose() }
    }

    private func readFrames(_ receive: (Data) throws -> Void) throws {
        var chunk = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(endpoint.fileDescriptor, &chunk, chunk.count)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { throw POSIXError(.ECONNRESET) }
        buffer.append(contentsOf: chunk.prefix(count))
        while !closed, let newline = buffer.firstIndex(of: 10) {
            let line = buffer[..<newline]
            guard line.count < Self.frameLimit else { throw CocoaError(.fileReadTooLarge) }
            let frame = Data(line)
            buffer.removeSubrange(...newline)
            try receive(frame)
        }
        if buffer.count >= Self.frameLimit { throw CocoaError(.fileReadTooLarge) }
    }

    func close(cancelling frames: [[String: String]] = []) {
        guard !closed, !finishing else { return }
        // Stop undispatched actions immediately on revoke. A truncated stream
        // ends in EOF, which also releases every invocation at the peer.
        guard outgoing.isEmpty, !frames.isEmpty else { finishClose(); return }
        do {
            for frame in frames { try send(frame) }
        } catch { finishClose(); return }
        guard !outgoing.isEmpty else { finishClose(); return }
        // Only terminal cancellation frames remain. Give the peer a bounded
        // opportunity to read them before shutting down a backpressured socket.
        finishing = true
        queue.asyncAfter(deadline: .now() + .milliseconds(500)) { self.finishClose() }
    }

    private func finishClose() {
        guard !closed else { return }
        closed = true
        writer?.cancel()
        writer = nil
        shutdown(endpoint.fileDescriptor, SHUT_WR)
        reader.cancel()
        scope?.stopAccessingSecurityScopedResource()
        if let process {
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { process.terminate() }
            }
        }
    }
}
