import Core
import Foundation

/// Mutable routing and connection state is accessed only on queue.
final class AdapterHost: @unchecked Sendable {
    private struct Key: Hashable {
        let session: RemoteSessionID
        let button: RemoteButton
    }

    private struct Hold {
        let peer: UUID
        let action: String
        let invocation = UUID().uuidString
    }

    // HID and ATVV start on independent clocks. The first edge pins the mapping,
    // including an unmapped press; the companion edge must use that same peer.
    private struct VoiceEdge {
        let peer: UUID?
        let action: AdapterAction?
        var paired: Bool
    }

    private struct Message: Decodable {
        let type: String
        let version: String?
        let adapter: AdapterManifest?
        let id: String?
        let nonce: String?
        let proof: String?
        let request: String?
        let error: String?
        let outcome: String?
    }

    private enum Stage {
        case connect
        case authenticate(id: String, client: String, server: String)
        case ready
        case active
    }

    private final class Peer {
        let instance = UUID()
        let location: String?
        var identity: String?
        var externalID: String?
        var stage: Stage
        var connection: AdapterConnection?
        var manifest: AdapterManifest?
        var detail = "Waiting for adapter"
        var loaded: ((String?) -> Void)?
        var pending = Set<String>()
        var microphones: [String: (Bool) -> Void] = [:]

        init(location: String? = nil) {
            self.location = location
            self.stage = location == nil ? .connect : .ready
        }
    }

    private let queue = DispatchQueue(label: "xyz.arianet.couchwhip.adapter")
    private var peers: [UUID: Peer] = [:]
    private var detail = "No adapter loaded"
    private var held: [Key: Hold] = [:]
    private var microphoneHolds: [RemoteSessionID: Hold] = [:]
    private var voicePresses: [RemoteSessionID: VoiceEdge] = [:]
    private var voiceStreams: [RemoteSessionID: VoiceEdge] = [:]
    private var bindings: [String: [String: AdapterMapping]]
    private let bindingsKey = "CW.adapter.v2.mappings"
    private let defaults: UserDefaults
    private let credentialStore: AdapterCredentials
    private var credentials: [String: Data] = [:]
    private var trustError: String?
    private var listener: ExternalAdapterListener?

    init(defaults: UserDefaults = .standard, credentialStore: AdapterCredentials = AdapterCredentials()) {
        self.defaults = defaults
        self.credentialStore = credentialStore
        bindings = (defaults.data(forKey: bindingsKey).flatMap {
            try? JSONDecoder().decode([String: [String: AdapterMapping]].self, from: $0)
        }) ?? [:]
        do {
            credentials = try credentialStore.read()
            // Upgrade ID-only records while their original credential is still present.
            // Remove stale records after an interrupted revoke, before accepting any new pair.
            let saved = bindings
            bindings = saved.mapValues { buttons in
                buttons.compactMapValues { mapping in
                    guard mapping.adapter.hasPrefix("external:") else { return mapping }
                    let parts = mapping.adapter.dropFirst("external:".count).split(separator: "#", maxSplits: 1)
                    guard let id = parts.first.map(String.init), let key = credentials[id] else { return nil }
                    let identity = ExternalAdapterTrust.identity(id: id, key: key)
                    guard parts.count == 1 || mapping.adapter == identity else { return nil }
                    return AdapterMapping(adapter: identity, action: mapping.action)
                }
            }
            if bindings != saved { saveBindings() }
        }
        catch { trustError = error.localizedDescription; detail = error.localizedDescription }
        queue.async {
            if !self.credentials.isEmpty {
                do { try self.startListener() } catch { self.detail = error.localizedDescription }
            }
        }
    }

    private func startListener() throws {
        guard listener == nil else { return }
        listener = try ExternalAdapterListener(queue: queue) { [weak self] fd in self?.accept(fd) }
    }

    func enroll(_ id: String, reply: @escaping (String?, String?, String?) -> Void) {
        queue.async {
            guard self.trustError == nil, ExternalAdapterTrust.validID(id), self.credentials[id] == nil else {
                reply(nil, nil, self.trustError ?? "Use a new adapter ID (1–128 ASCII letters, digits, dots, underscores or hyphens).")
                return
            }
            do {
                try self.startListener()
                let key = ExternalAdapterTrust.randomBytes()
                var next = self.credentials
                next[id] = key
                try self.credentialStore.write(next)
                self.credentials = next
                reply(self.listener?.path, key.base64EncodedString(), nil)
            } catch { reply(nil, nil, error.localizedDescription) }
        }
    }

    func discardServiceFiles(reply: @escaping (String?) -> Void) {
        queue.async {
            do {
                try self.credentialStore.remove()
                self.credentials = [:]
                for key in self.defaults.dictionaryRepresentation().keys where key.hasPrefix("CW.adapter.") {
                    self.defaults.removeObject(forKey: key)
                }
                self.bindings = [:]
                reply(nil)
            } catch { reply(error.localizedDescription) }
        }
    }

    func revoke(_ id: String, reply: @escaping (String?) -> Void) {
        queue.async {
            guard let oldKey = self.credentials[id] else { reply("Unknown enrollment"); return }
            var next = self.credentials
            next[id] = nil
            do {
                try self.credentialStore.write(next)
                self.credentials = next
                for peer in self.peers.values.filter({ $0.externalID == id }) {
                    self.close(peer, reason: "External authorization removed")
                }
                self.removeBindings(for: ExternalAdapterTrust.identity(id: id, key: oldKey))
                reply(nil)
            } catch { reply(error.localizedDescription) }
        }
    }

    private func accept(_ fd: FileHandle) {
        let handshaking = peers.values.filter { $0.location == nil && $0.manifest == nil }.count
        guard !credentials.isEmpty, handshaking < 16 else { return }
        let peer = Peer()
        peers[peer.instance] = peer
        do {
            peer.connection = try AdapterConnection(endpoint: fd, queue: queue,
                receive: receiver(peer), lost: lossHandler(peer))
            scheduleHandshakeTimeout(peer)
        } catch { close(peer, reason: error.localizedDescription) }
    }

    func load(_ bookmark: Data, reply: @escaping (String?) -> Void) {
        queue.async {
            do {
                var stale = false
                let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil,
                                  bookmarkDataIsStale: &stale)
                guard url.isFileURL, !stale else { throw CocoaError(.fileReadInvalidFileName) }
                let location = url.standardizedFileURL.path
                if let old = self.peers.values.first(where: { $0.location == location }) {
                    self.close(old, reason: "Reloading adapter")
                }
                let peer = Peer(location: location)
                self.peers[peer.instance] = peer
                peer.loaded = reply
                do {
                    peer.connection = try AdapterConnection(selected: url, queue: self.queue,
                        receive: self.receiver(peer), lost: self.lossHandler(peer))
                    try self.sendHello(peer)
                    self.scheduleHandshakeTimeout(peer)
                } catch { self.close(peer, reason: error.localizedDescription) }
            } catch { reply(error.localizedDescription) }
        }
    }

    private func receiver(_ peer: Peer) -> (Data) throws -> Void {
        { [weak self, weak peer] frame in
            guard let self, let peer, self.peers[peer.instance] != nil else { return }
            try self.receive(frame, from: peer)
        }
    }
    private func lossHandler(_ peer: Peer) -> (String) -> Void {
        { [weak self, weak peer] reason in
            if let self, let peer { self.close(peer, reason: reason) }
        }
    }
    private func scheduleHandshakeTimeout(_ peer: Peer) {
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak peer] in
            guard let self, let peer, peer.manifest == nil else { return }
            self.close(peer, reason: "Adapter handshake timed out")
        }
    }
    private func sendHello(_ peer: Peer) throws {
        try peer.connection?.send(["type": "hello", "version": "1"])
    }

    private func receive(_ frame: Data, from peer: Peer) throws {
        let msg = try JSONDecoder().decode(Message.self, from: frame)
        switch peer.stage {
        case .connect:
            guard msg.type == "connect", msg.version == "1", let id = msg.id, let key = credentials[id],
                  let client = msg.nonce, ExternalAdapterTrust.canonicalBytes(client) != nil else { throw POSIXError(.EACCES) }
            let server = ExternalAdapterTrust.randomBytes().base64EncodedString()
            peer.externalID = id
            peer.stage = .authenticate(id: id, client: client, server: server)
            let transcript = ExternalAdapterTrust.transcript(role: "server", id: id, client: client, server: server)
            try peer.connection?.send(["type": "challenge", "version": "1", "nonce": server,
                                       "proof": ExternalAdapterTrust.proof(key: key, message: transcript)])
        case let .authenticate(id, client, server):
            let transcript = ExternalAdapterTrust.transcript(role: "client", id: id, client: client, server: server)
            guard msg.type == "authenticate", let key = credentials[id],
                  ExternalAdapterTrust.verify(msg.proof, key: key, message: transcript) else { throw POSIXError(.EACCES) }
            peer.stage = .ready
            try sendHello(peer)
        case .ready:
            guard msg.type == "ready", msg.version == "1", let m = msg.adapter,
                  !m.id.isEmpty, !m.name.isEmpty, !m.actions.isEmpty, m.actions.count <= 128,
                  (peer.externalID == nil || m.id == peer.externalID),
                  Set(m.actions.map(\.id)).count == m.actions.count,
                  m.actions.allSatisfy({ !$0.id.isEmpty && !$0.name.isEmpty && ($0.microphone != true || $0.kind == .hold) })
            else { throw CocoaError(.coderInvalidValue) }
            let identity: String
            if let location = peer.location {
                // The separator can appear in a selected path. Constrain the ID to keep it unambiguous.
                guard !m.id.contains("#") else { throw CocoaError(.coderInvalidValue) }
                identity = "spawn:" + location + "#" + m.id
            } else {
                guard let key = credentials[m.id] else { throw POSIXError(.EACCES) }
                identity = ExternalAdapterTrust.identity(id: m.id, key: key)
            }
            guard !peers.values.contains(where: { $0.identity == identity }) else { throw POSIXError(.EALREADY) }
            peer.identity = identity
            peer.manifest = m
            peer.stage = .active
            peer.detail = "Connected"
            restoreBindings(peer, manifest: m, identity: identity)
            detail = "Connected"
            peer.loaded?(nil)
            peer.loaded = nil
        case .active:
            guard msg.type == "result", let id = msg.request, peer.pending.remove(id) != nil else {
                throw CocoaError(.coderInvalidValue)
            }
            let acknowledge = peer.microphones.removeValue(forKey: id)
            acknowledge?(msg.error == nil)
            if let error = msg.error, msg.outcome == "notStarted", acknowledge != nil {
                peer.detail = error
            } else if let error = msg.error {
                close(peer, reason: error)
            }
        }
    }

    private func restoreBindings(_ peer: Peer, manifest: AdapterManifest, identity: String) {
        let supported = Dictionary(uniqueKeysWithValues: manifest.actions.map { ($0.id, $0) })
        func supports(button: String, action: String) -> Bool {
            guard let spec = supported[action], let key = RemoteButton(rawValue: button) else { return false }
            return spec.microphone != true || key == .voice
        }
        var result = bindings.mapValues { $0.filter { $0.value.adapter != identity || supports(button: $0.key, action: $0.value.action) } }
        if let location = peer.location {
            let oldKey = "CW.adapter.v1.\(location).\(manifest.id)"
            if let old = defaults.dictionary(forKey: oldKey) as? [String: [String: String]] {
                for (device, buttons) in old {
                    for (button, action) in buttons where supports(button: button, action: action) && result[device]?[button] == nil {
                        result[device, default: [:]][button] = AdapterMapping(adapter: identity, action: action)
                    }
                }
                bindings = result
                saveBindings()
                defaults.removeObject(forKey: oldKey)
                return
            }
        }
        if bindings != result { bindings = result; saveBindings() }
    }

    private func saveBindings() {
        if let data = try? JSONEncoder().encode(bindings) { defaults.set(data, forKey: bindingsKey) }
    }
    private func removeBindings(for identity: String) {
        bindings = bindings.mapValues { $0.filter { $0.value.adapter != identity } }
        saveBindings()
    }
    func map(device: String, button: String, adapter: String?, action: String?, reply: @escaping (String?) -> Void) {
        queue.async {
            guard !device.isEmpty, let key = RemoteButton(rawValue: button) else { reply("Unknown device or button"); return }
            if let adapter, let action {
                guard let peer = self.peers.values.first(where: { $0.identity == adapter }),
                      let spec = peer.manifest?.actions.first(where: { $0.id == action }),
                      spec.microphone != true || key == .voice else { reply("Unavailable adapter action"); return }
                self.bindings[device, default: [:]][button] = AdapterMapping(adapter: adapter, action: action)
            } else if adapter == nil && action == nil {
                self.bindings[device]?[button] = nil
            } else { reply("Incomplete mapping"); return }
            self.saveBindings()
            reply(nil)
        }
    }

    func status(_ reply: @escaping (Data?) -> Void) {
        queue.async {
            if self.listener == nil && !self.credentials.isEmpty {
                do { try self.startListener() } catch { self.detail = error.localizedDescription }
            }
            let active = self.peers.values.compactMap { peer -> ConnectedAdapter? in
                guard let identity = peer.identity, let manifest = peer.manifest else { return nil }
                return ConnectedAdapter(id: identity, manifest: manifest, detail: peer.detail, external: peer.location == nil)
            }.sorted { $0.id < $1.id }
            let state = AdapterStatus(adapters: active, detail: self.detail, mappings: self.bindings,
                                      socketPath: self.listener?.path, registrations: self.credentials.keys.sorted())
            reply(try? JSONEncoder().encode(state))
        }
    }

    func unload(_ identity: String, reply: @escaping () -> Void) {
        queue.async {
            if let peer = self.peers.values.first(where: { $0.identity == identity }) { self.close(peer, reason: "Adapter disconnected") }
            reply()
        }
    }

    private func close(_ peer: Peer, reason: String) {
        guard peers.removeValue(forKey: peer.instance) != nil else { return }
        let active = Array(held.values) + Array(microphoneHolds.values)
        held = held.filter { $0.value.peer != peer.instance }
        microphoneHolds = microphoneHolds.filter { $0.value.peer != peer.instance }
        let cancellations = active.filter { $0.peer == peer.instance }.map {
            ["type":"cancel", "request":UUID().uuidString, "invocation":$0.invocation, "action":$0.action]
        }
        peer.connection?.close(cancelling: cancellations)
        let awaiting = peer.microphones.values
        peer.microphones.removeAll()
        for callback in awaiting { callback(false) }
        if peer.location != nil || peer.manifest != nil { detail = reason }
        peer.loaded?(reason)
        peer.loaded = nil
    }

    private func target(_ device: String, _ button: RemoteButton) -> (Peer, AdapterAction)? {
        guard let mapping = bindings[device]?[button.rawValue],
              let peer = peers.values.first(where: { $0.identity == mapping.adapter }),
              let action = peer.manifest?.actions.first(where: { $0.id == mapping.action }) else { return nil }
        return (peer, action)
    }
    private func voiceEdge(_ session: RemoteSessionID, companion: inout [RemoteSessionID: VoiceEdge]) -> VoiceEdge {
        if var first = companion[session], !first.paired {
            first.paired = true
            companion[session] = first
            return first
        }
        let match = target(session.deviceID, .voice)
        return VoiceEdge(peer: match?.0.instance, action: match?.1, paired: false)
    }

    func consume(_ change: RemoteEventFrame.Change) {
        queue.async {
            switch change {
            case let .buttonDown(session, button):
                let match: (Peer, AdapterAction)?
                if button == .voice {
                    let press = self.voiceEdge(session, companion: &self.voiceStreams)
                    self.voicePresses[session] = press
                    match = press.peer.flatMap { self.peers[$0] }.flatMap { peer in press.action.map { (peer, $0) } }
                } else {
                    match = self.target(session.deviceID, button)
                }
                guard let (peer, action) = match, action.microphone != true else { return }
                let hold = Hold(peer: peer.instance, action: action.id)
                if action.kind == .hold { self.held[Key(session: session, button: button)] = hold }
                self.deliver(action.kind == .hold ? "begin" : "invoke", hold)
            case let .buttonUp(session, button):
                if button == .voice { self.voicePresses.removeValue(forKey: session) }
                if let hold = self.held.removeValue(forKey: Key(session: session, button: button)) {
                    self.deliver("end", hold)
                }
            case let .sessionEnded(session, _):
                self.voicePresses.removeValue(forKey: session)
                self.voiceStreams.removeValue(forKey: session)
                if let hold = self.microphoneHolds.removeValue(forKey: session) { self.deliver("cancel", hold) }
                for key in self.held.keys.filter({ $0.session == session }) {
                    if let hold = self.held.removeValue(forKey: key) { self.deliver("cancel", hold) }
                }
            default: break
            }
        }
    }

    /// Reserve the mapping on the physical gesture edge. The Selected worker can
    /// deliver it later, even if the user remaps the button while a previous take drains.
    struct MicrophonePlan {
        let begin: (@escaping (Bool) -> Void) -> Void
        let finish: (Bool) -> Void
    }

    func prepareMicrophone(_ session: RemoteSessionID) -> MicrophonePlan {
        queue.sync {
            let stream = voiceEdge(session, companion: &voicePresses)
            voiceStreams[session] = stream
            guard let peer = stream.peer, let action = stream.action, action.microphone == true else {
                return MicrophonePlan(begin: { $0(true) }, finish: { _ in })
            }
            let hold = Hold(peer: peer, action: action.id)
            return MicrophonePlan(begin: { reply in
                self.queue.async {
                    guard self.peers[peer] != nil else { reply(false); return }
                    if let prior = self.microphoneHolds.updateValue(hold, forKey: session) { self.deliver("cancel", prior) }
                    self.deliver("begin", hold) { accepted in
                        if !accepted && self.microphoneHolds[session]?.invocation == hold.invocation {
                            self.microphoneHolds.removeValue(forKey: session)
                        }
                        reply(accepted)
                    }
                }
            }, finish: { cancelled in
                self.queue.async {
                    guard self.microphoneHolds[session]?.invocation == hold.invocation else { return }
                    self.microphoneHolds.removeValue(forKey: session)
                    self.deliver(cancelled ? "cancel" : "end", hold)
                }
            })
        }
    }

    func closeMicrophoneGesture(_ session: RemoteSessionID) {
        queue.async { self.voiceStreams.removeValue(forKey: session) }
    }

    private func deliver(_ phase: String, _ hold: Hold, acknowledgement: ((Bool) -> Void)? = nil) {
        guard let peer = peers[hold.peer], let connection = peer.connection else { acknowledgement?(false); return }
        guard peer.pending.count < 64 else { acknowledgement?(false); close(peer, reason: "Adapter did not keep up with actions"); return }
        let request = UUID().uuidString
        do {
            try connection.send(["type":phase, "action":hold.action, "invocation":hold.invocation, "request":request])
            peer.pending.insert(request)
            peer.microphones[request] = acknowledgement
            queue.asyncAfter(deadline: .now() + 5) { [weak self, weak peer] in
                guard let self, let peer, peer.pending.contains(request) else { return }
                self.close(peer, reason: "Adapter acknowledgement timed out")
            }
        } catch { acknowledgement?(false); close(peer, reason: error.localizedDescription) }
    }
}
