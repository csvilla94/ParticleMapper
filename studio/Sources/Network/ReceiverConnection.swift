import Foundation
import Network

/// Events from a receiver connection. Always delivered on the main queue.
@MainActor
protocol ReceiverConnectionDelegate: AnyObject {
    func receiverDidIdentify(_ c: ReceiverConnection)
    func receiverNeedsPIN(_ c: ReceiverConnection)
    func receiverDidAuthenticate(_ c: ReceiverConnection)
    func receiver(_ c: ReceiverConnection, stats: [String: Any])
    func receiverRequestedKeyframe(_ c: ReceiverConnection, reason: String)
    func receiver(_ c: ReceiverConnection, renamed name: String)
    func receiverDidClose(_ c: ReceiverConnection, reason: String)
}

/// One projector's PMRP/1 session (docs/PROTOCOL.md): framing, pairing, PING/PONG, STATS, and
/// latency-bounded video sending. All protocol state lives on the connection's own queue.
final class ReceiverConnection: @unchecked Sendable {
    struct Identity {
        var deviceId = ""
        var name = ""
        var model = ""
        var manufacturer = ""
        var app = ""
        var sdk = 0
        var displayWidth = 0
        var displayHeight = 0
        var refreshHz = 0.0
        var decoders: [[String: Any]] = []
        var address = ""

        var modelLabel: String { [manufacturer, model].filter { !$0.isEmpty }.joined(separator: " ") }

        /// Best guess of what the projector can take, from its own decoder report.
        var supports1080p60: Bool {
            decoders.contains { ($0["codec"] as? String) == "h264" && (($0["fps1080"] as? Int) ?? 0) >= 60 }
        }
    }

    /// What the UI shows per connection, refreshed about once a second.
    struct SendStats {
        var sentFrames = 0
        var droppedFrames = 0
        /// Frames not encoded because this projector still had a full window in flight.
        var heldFrames = 0
        var kbps = 0.0
        var ackMs = 0.0
        var unacked = 0
    }

    enum OfferResult { case sent, skipped, droppedNeedsKeyframe }

    private struct VideoState {
        var streaming = false
        var streamId: UInt32 = 0
        var waitingForKey = true
        var inFlight: [UInt32: UInt64] = [:]   // frameNumber → send time (us)
        var sent = 0
        var dropped = 0
        var held = 0
        var windowBytes = 0
        var windowStart = StudioClock.nowUs()
        var ackSum = 0.0
        var ackCount = 0
    }

    private enum AuthState { case awaitingHello, challenged, awaitingPIN, authenticated, closed }

    let connectionId = UUID()
    let identity = LockBox(Identity())
    let isAuthenticated = LockBox(false)
    /// Most frames that may be sent but not yet acknowledged; more → drop, resume at a keyframe.
    let maxUnackedFrames = LockBox(3)
    weak var delegate: ReceiverConnectionDelegate?

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let store: PairingStore
    private let studioName: String
    private var state = AuthState.awaitingHello
    private var challengeMethod = "pin"
    private var nonceS = Data()
    private var nonceR = Data()
    private var receiverProof = Data()
    private var pinAttempts = 0
    private var lastHeard = StudioClock.nowUs()
    private var timer: DispatchSourceTimer?
    private let video = LockBox(VideoState())

    init(connection: NWConnection, store: PairingStore, studioName: String) {
        self.connection = connection
        self.store = store
        self.studioName = studioName
        queue = DispatchQueue(label: "pm.receiver.\(UUID().uuidString.prefix(8))", qos: .userInteractive)
        if case let .hostPort(host, _) = connection.endpoint {
            var address = "\(host)"
            if let percent = address.firstIndex(of: "%") { address = String(address[..<percent]) }
            identity.mutate { $0.address = address }
        }
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed(let error): self?.close("connection failed: \(error)")
            case .cancelled: self?.close("cancelled")
            default: break
            }
        }
        connection.start(queue: queue)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.checkSilence() }
        t.resume()
        timer = t
        receiveHeader()
    }

    // MARK: framing

    private func receiveHeader() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error { self.close("receive: \(error)"); return }
            guard let data, data.count == 4 else { self.close(isComplete ? "closed by receiver" : "short read"); return }
            let length = Int(data.readBE32(at: 0))
            guard length >= 1, length <= Wire.maxMessage else { self.close("bad message length \(length)"); return }
            self.receiveBody(length)
        }
    }

    private func receiveBody(_ length: Int) {
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error { self.close("receive: \(error)"); return }
            guard let data, data.count == length else { self.close(isComplete ? "closed by receiver" : "short read"); return }
            let type = data[data.startIndex]
            let payload = Data(data.dropFirst())
            self.handle(type: type, payload: payload)
            if self.state != .closed { self.receiveHeader() }
        }
    }

    private func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error { self?.close("send: \(error)") }
        })
    }

    // MARK: messages (connection queue)

    private func handle(type raw: UInt8, payload: Data) {
        lastHeard = StudioClock.nowUs()
        guard let type = MsgType(rawValue: raw) else { return } // unknown: ignore
        switch type {
        case .ping:
            let t1 = StudioClock.nowUs()
            guard payload.count >= 8 else { return }
            send(Wire.pong(t0: payload.readBE64(at: 0), t1: t1, t2: StudioClock.nowUs()))
        case .bye:
            close("receiver said bye: \((Wire.parseJSON(payload)?["reason"] as? String) ?? "")")
        case .hello where state == .awaitingHello:
            onHello(payload)
        case .auth where state == .challenged:
            onAuth(payload)
        case .frameAck where state == .authenticated:
            onAck(payload)
        case .stats where state == .authenticated:
            if let s = Wire.parseJSON(payload) { onMain { $0.receiver(self, stats: s) } }
        case .keyframeRequest where state == .authenticated:
            let reason = (Wire.parseJSON(payload)?["reason"] as? String) ?? ""
            video.mutate { $0.waitingForKey = true }
            onMain { $0.receiverRequestedKeyframe(self, reason: reason) }
        case .info where state == .authenticated:
            if let name = Wire.parseJSON(payload)?["name"] as? String, !name.isEmpty {
                identity.mutate { $0.name = name }
                store.remember(name: name, deviceId: identity.get().deviceId)
                onMain { $0.receiver(self, renamed: name) }
            }
        default:
            if state != .authenticated { close("unexpected \(type) before authentication") }
        }
    }

    private func onHello(_ payload: Data) {
        guard let h = Wire.parseJSON(payload),
              let deviceId = h["deviceId"] as? String, !deviceId.isEmpty, deviceId.count <= 100 else {
            close("bad HELLO"); return
        }
        identity.mutate { id in
            id.deviceId = deviceId
            id.name = (h["name"] as? String) ?? "Projector"
            id.model = (h["model"] as? String) ?? ""
            id.manufacturer = (h["manufacturer"] as? String) ?? ""
            id.app = (h["app"] as? String) ?? ""
            id.sdk = (h["sdk"] as? Int) ?? 0
            let d = (h["display"] as? [String: Any]) ?? [:]
            id.displayWidth = (d["width"] as? Int) ?? 0
            id.displayHeight = (d["height"] as? Int) ?? 0
            id.refreshHz = (d["refreshHz"] as? Double) ?? Double((d["refreshHz"] as? Int) ?? 0)
            id.decoders = (h["decoders"] as? [[String: Any]]) ?? []
        }
        Log.net.info("HELLO from \(self.identity.get().name, privacy: .public) (\(deviceId, privacy: .public))")
        onMain { $0.receiverDidIdentify(self) }
        sendChallenge(forcePIN: false)
    }

    private func sendChallenge(forcePIN: Bool) {
        let deviceId = identity.get().deviceId
        challengeMethod = (!forcePIN && store.token(for: deviceId) != nil) ? "token" : "pin"
        nonceS = Pairing.random32()
        state = .challenged
        send(Wire.encodeJSON(.challenge, ["studioId": store.studioId, "studioName": studioName,
                                         "nonce": nonceS.hex, "method": challengeMethod]))
    }

    private func onAuth(_ payload: Data) {
        guard let a = Wire.parseJSON(payload), let method = a["method"] as? String,
              let nr = Data(hex: (a["nonce"] as? String) ?? ""), nr.count == 32,
              let proof = Data(hex: (a["proof"] as? String) ?? "") else {
            close("bad AUTH"); return
        }
        nonceR = nr
        let deviceId = identity.get().deviceId
        if method == "none" || (challengeMethod == "token" && method != "token") {
            store.forget(deviceId: deviceId)
            sendChallenge(forcePIN: true)
            return
        }
        if challengeMethod == "token" {
            if let token = store.token(for: deviceId),
               Pairing.same(proof, Pairing.tokenReceiverProof(token: token, nonceS: nonceS, deviceId: deviceId)) {
                send(Wire.encodeJSON(.authResult, ["ok": true, "method": "token",
                    "proof": Pairing.tokenStudioProof(token: token, nonceR: nonceR, studioId: store.studioId).hex]))
                becomeAuthenticated()
            } else {
                Log.net.notice("token proof failed for \(deviceId, privacy: .public); asking for a PIN")
                sendChallenge(forcePIN: true)
            }
            return
        }
        receiverProof = proof
        pinAttempts = 0
        state = .awaitingPIN
        onMain { $0.receiverNeedsPIN(self) }
    }

    /// Main thread: the operator typed the PIN shown on the projector. Completion on main.
    func submitPIN(_ pin: String, completion: @escaping @MainActor (Bool) -> Void) {
        let digits = pin.filter(\.isNumber)
        queue.async { [self] in
            guard state == .awaitingPIN else { DispatchQueue.main.async { completion(false) }; return }
            let id = identity.get()
            let key = Pairing.pinKey(pin: digits, nonceS: nonceS, nonceR: nonceR)
            if Pairing.same(receiverProof, Pairing.pinReceiverProof(key: key, deviceId: id.deviceId)) {
                let token = Pairing.random32()
                store.save(token: token, deviceId: id.deviceId, name: id.name, model: id.modelLabel)
                send(Wire.encodeJSON(.authResult, ["ok": true, "method": "pin",
                    "proof": Pairing.pinStudioProof(key: key, studioId: store.studioId).hex,
                    "token": Pairing.wrapToken(key: key, token: token).hex]))
                becomeAuthenticated()
                DispatchQueue.main.async { completion(true) }
            } else {
                pinAttempts += 1
                if pinAttempts >= 5 {
                    send(Wire.encodeJSON(.authResult, ["ok": false, "reason": "too_many_attempts"]))
                    close("too many wrong PINs")
                }
                DispatchQueue.main.async { completion(false) }
            }
        }
    }

    private func becomeAuthenticated() {
        state = .authenticated
        isAuthenticated.set(true)
        let id = identity.get()
        store.remember(name: id.name, deviceId: id.deviceId)
        Log.net.info("authenticated \(id.name, privacy: .public)")
        onMain { $0.receiverDidAuthenticate(self) }
    }

    private func checkSilence() {
        let silentUs = StudioClock.nowUs() - lastHeard
        if state == .awaitingPIN { return } // the receiver keeps pinging; this is just a guard
        if silentUs > 5_000_000 { close("no message for 5 s") }
    }

    private func onMain(_ body: @escaping @MainActor (ReceiverConnectionDelegate) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let d = self?.delegate else { return }
            MainActor.assumeIsolated { body(d) }
        }
    }

    // MARK: commands

    func sendCommand(_ command: [String: Any]) {
        queue.async { [self] in if state == .authenticated { send(Wire.encodeJSON(.command, command)) } }
    }

    func close(_ reason: String) {
        queue.async { [self] in
            guard state != .closed else { return }
            let wasAuthenticated = state == .authenticated
            state = .closed
            isAuthenticated.set(false)
            video.mutate { $0.streaming = false }
            if wasAuthenticated { send(Wire.encodeJSON(.bye, ["reason": reason])) }
            timer?.cancel()
            timer = nil
            connection.cancel()
            Log.net.info("closed \(self.identity.get().name, privacy: .public): \(reason, privacy: .public)")
            onMain { $0.receiverDidClose(self, reason: reason) }
        }
    }

    // MARK: video

    func startStream(streamId: UInt32, config: [String: Any]) {
        video.mutate { v in
            v = VideoState()
            v.streaming = true
            v.streamId = streamId
        }
        queue.async { [self] in if state == .authenticated { send(Wire.encodeJSON(.streamStart, config)) } }
    }

    func stopStream() {
        video.mutate { $0.streaming = false }
        queue.async { [self] in if state == .authenticated { send(Wire.encodeJSON(.streamStop, [:])) } }
    }

    var isStreaming: Bool { video.get().streaming }

    /// Render thread, before a frame is encoded: is there room for one more frame, counting
    /// `pending` frames already handed to the encoder but not yet offered? Skipping the encode
    /// when there is not keeps the H.264 reference chain intact, so no keyframe is needed; a
    /// drop after encoding (`offerVideo`) breaks it. A full window is counted as held back.
    func hasRoom(pending: Int) -> Bool {
        let now = StudioClock.nowUs()
        let limit = maxUnackedFrames.get()
        return video.mutate { v in
            guard v.streaming, !v.waitingForKey else { return true }
            v.inFlight = v.inFlight.filter { now - $0.value < 1_000_000 }
            if v.inFlight.count + pending >= limit { v.held += 1; return false }
            return true
        }
    }

    /// Encoder thread. Never blocks. `message` is the complete VIDEO message for `streamId`.
    func offerVideo(_ message: Data, streamId: UInt32, frameNumber: UInt32, isKeyframe: Bool) -> OfferResult {
        let now = StudioClock.nowUs()
        let limit = maxUnackedFrames.get()
        let result: OfferResult = video.mutate { v in
            guard v.streaming, v.streamId == streamId else { return .skipped }
            // Fail-safe for lost ACKs: anything older than 1 s no longer counts as in flight.
            v.inFlight = v.inFlight.filter { now - $0.value < 1_000_000 }
            if v.waitingForKey && !isKeyframe { v.dropped += 1; return .skipped }
            if v.inFlight.count >= limit {
                v.dropped += 1
                v.waitingForKey = true
                return .droppedNeedsKeyframe
            }
            v.waitingForKey = false
            v.inFlight[frameNumber] = now
            v.sent += 1
            v.windowBytes += message.count
            return .sent
        }
        if result == .sent { send(message) }
        return result
    }

    private func onAck(_ payload: Data) {
        guard payload.count >= 8 else { return }
        let streamId = payload.readBE32(at: 0)
        let frame = payload.readBE32(at: 4)
        let now = StudioClock.nowUs()
        video.mutate { v in
            guard v.streamId == streamId else { return }
            if let sentAt = v.inFlight[frame] {
                v.ackSum += Double(now - sentAt) / 1000
                v.ackCount += 1
            }
            // Frames arrive in order on TCP: an ACK covers every earlier frame too.
            v.inFlight = v.inFlight.filter { $0.key > frame }
        }
    }

    /// Main thread, ~1 Hz: this window's sending figures.
    func takeSendStats() -> SendStats {
        let now = StudioClock.nowUs()
        return video.mutate { v in
            let seconds = max(Double(now - v.windowStart) / 1_000_000, 0.001)
            let s = SendStats(sentFrames: v.sent, droppedFrames: v.dropped, heldFrames: v.held,
                              kbps: Double(v.windowBytes) * 8 / 1000 / seconds,
                              ackMs: v.ackCount > 0 ? v.ackSum / Double(v.ackCount) : 0,
                              unacked: v.inFlight.count)
            v.windowBytes = 0
            v.windowStart = now
            v.ackSum = 0
            v.ackCount = 0
            return s
        }
    }
}
