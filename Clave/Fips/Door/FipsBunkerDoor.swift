import Foundation
import Network
import os.log

private let logger = Logger(subsystem: "dev.nostr.clave", category: "fips-door")

/// Clave's NIP-46 door on the FIPS mesh.
///
/// It is not a relay. It listens on loopback only, and the FIPS node exports
/// it as this signer's mesh port, so a NIP-46 client reaches it through its
/// own FIPS node with no relay in between. It speaks the few NIP-01 messages a
/// NIP-46 client sends (REQ, EVENT, CLOSE), so clients keep their library:
/// - EVENT: only a signed kind:24133 is taken. The signature is checked
///   before anything about this phone's accounts, and every signed request
///   gets the same OK: one addressed (`p`) to an account on this phone goes
///   straight to `LightSigner`, any other is dropped, so the door is no
///   oracle for which npubs this node signs for.
/// - REQ: only gets answers for clients this connection has proved it is:
///   an answer goes only to connections that sent a fresh, verified 24133
///   signed by the client it answers (Tron, #3816 review item 3).
/// Nothing is stored or forwarded. Every answer is held for `bufferTTL`, sent
/// or not, and replayed only to a connection that proves that client and has
/// not had it: a send into a dying link looks like any other, so a client that
/// reconnects mid-request or mid-answer still gets it. A client can see an
/// answer again on a new connection (same event id), never on the same one.
/// Each connection has at most `maxInFlight` requests being verified at once.
/// When every slot is taken, `reservedSlots` more stay for paired clients:
/// a connection in one is kept only if its first EVENT proves a paired
/// client (audit round 2, S6).
/// One connection's transport: a websocket on the loopback door, or a mesh
/// stream FIPS Node holds while Meshign sleeps (locked signing). The door
/// sends whole NIP-01 messages (JSON text) and closes; it never reads here.
nonisolated protocol DoorLink: AnyObject {
    func send(_ text: Data)
    func close()
}

/// The loopback websocket door's link.
nonisolated final class WebSocketDoorLink: DoorLink {
    let nw: NWConnection
    init(_ nw: NWConnection) { self.nw = nw }
    func send(_ text: Data) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "nip01", metadata: [meta])
        nw.send(content: text, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
    }
    func close() { nw.cancel() }
}

nonisolated final class FipsBunkerDoor: @unchecked Sendable {
    static let shared = FipsBunkerDoor()

    static let maxConnections = 32
    static let maxSubsPerConnection = 20
    static let maxMessageBytes = 512 * 1024
    static let bufferTTL: TimeInterval = 120
    static let maxBuffered = 64
    static let maxInFlight = 8
    /// A request older or newer than this is refused (no replays of old ones).
    static let maxSkew: Double = 120
    /// A connection that has not sent a request from a paired client by
    /// then is closed: idle sockets from any mesh peer must not fill the door
    /// (12 mini safety run: 16 idle flows locked the paired client out).
    /// `connect` with the secret pairs; the client's next request marks it.
    static let proveWithin: TimeInterval = 10
    /// A new connection can't be pushed out for this long: time to send its
    /// first request. Without it a loop of fresh connections evicted a real
    /// client before it could prove itself (Tron audit #6).
    static let grace: TimeInterval = 3
    /// Slots past `maxConnections` that only a paired client can keep: a
    /// churn of fresh mesh connections fills every normal slot, so a paired
    /// client reconnecting needs a way in (audit round 2, S6). A connection
    /// in one must send a request from a paired client within
    /// `reserveProveWithin`; its first EVENT decides, anything else closes it.
    static let reservedSlots = 2
    static let reserveProveWithin: TimeInterval = 5
    /// Set for the Mac's door, where a client's own mesh address is on its
    /// connection: how many one address may have open without having proved a
    /// paired client. More are refused, so one flooding source can't take
    /// every slot. Set only by the listener the Mac opens to the mesh; nil
    /// everywhere else (the iPhone's node caps streams itself).
    static let unprovenPerSource = 6
    private(set) var sourceLimit: Int?

    /// Requests being signed at once, across the whole door. Over it a
    /// request is dropped silently after the same OK, so the wire looks the
    /// same and a flood can't pile up signer runs in the tunnel (Tron, #17).
    static let maxDispatching = 16
    /// Of those, the last few only a client paired with that account can
    /// take, so a stranger's flood can't crowd a paired client out.
    static let pairedDispatchReserve = 4

    private let queue = DispatchQueue(label: "dev.nostr.clave.fips-door")
    private var listener: NWListener?
    /// Keyed by a counter: a freed Conn's address (its ObjectIdentifier)
    /// comes back for the next one, so a parked link that kept an old id
    /// would land on another client's connection.
    private var conns: [UInt64: Conn] = [:]
    private var nextConnId: UInt64 = 0
    private var held: [Held] = []
    private var boundPort: UInt16 = 0
    /// Request ids taken recently: a replayed request proves nothing.
    private var seenIds: [String] = []
    private var seenSet: Set<String> = []
    /// Requests in `dispatch` now (on `queue`).
    private var dispatching = 0

    /// Requests taken, for the Settings row.
    private(set) var requestsTaken = 0

    /// An answer, and the connections it was sent on.
    private struct Held {
        let at: Date
        let event: [String: Any]
        var sentTo: Set<UInt64>
    }

    private final class Conn {
        let id: UInt64
        let link: DoorLink
        let opened = Date()
        var subs: [String: [[String: Any]]] = [:]
        /// Client pubkeys this connection sent a verified, fresh request from.
        var clients: Set<String> = []
        /// Set once a request from a client paired with that account came in:
        /// such a connection is never closed for room or by the deadline.
        /// A stranger's key proves nothing (anyone can sign a request).
        var paired = false
        /// The address it came from, on the Mac's door.
        var source: String?
        var inFlight = 0
        /// Came in on a reserved slot: its first EVENT must prove a paired
        /// client, or the connection is closed.
        let reserve: Bool
        /// A reserve connection's first EVENT is being checked.
        var deciding = false
        /// EVENTs that came while `deciding`: run once the first proves a
        /// paired client, dropped with the connection if it doesn't.
        var waiting: [[String: Any]] = []
        init(id: UInt64, _ link: DoorLink, reserve: Bool) { self.id = id; self.link = link; self.reserve = reserve }
    }

    var port: UInt16 { queue.sync { boundPort } }

    /// Binds 127.0.0.1 on a free port. Returns the port; an already-running
    /// door returns its port.
    func start() async throws -> UInt16 {
        try await start(on: "127.0.0.1", port: .any)
    }

    /// The Mac's door, with the limit per mesh address.
    func startForMesh(on host: NWEndpoint.Host, port: NWEndpoint.Port) async throws -> UInt16 {
        try await start(on: host, port: port, perSource: Self.unprovenPerSource)
    }

    /// The Mac's door: the node's mesh address and the signer's port
    /// (`MacMeshDoor`). There a client's flow comes straight to this
    /// listener, so it gets the same rules as every other connection.
    private func start(on host: NWEndpoint.Host, port: NWEndpoint.Port, perSource: Int? = nil) async throws -> UInt16 {
        if let p = queue.sync(execute: { listener != nil ? boundPort : nil }), p != 0 { return p }
        queue.sync { sourceLimit = perSource }
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = Self.maxMessageBytes
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: host, port: port)
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params)
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            var resumed = false
            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let p = l.port?.rawValue ?? 0
                    self.boundPort = p
                    logger.notice("[door] listening on port \(p, privacy: .public)")
                    if !resumed { resumed = true; cont.resume(returning: p) }
                case .failed(let e):
                    logger.error("[door] failed: \(e.localizedDescription, privacy: .public)")
                    self.forget(l)
                    if !resumed { resumed = true; cont.resume(throwing: e) }
                case .waiting(let e):
                    // No such address yet (the Mac's node is off): the caller
                    // tries again, this listener never comes up later.
                    guard !resumed else { break }
                    resumed = true
                    self.forget(l)
                    l.cancel()
                    cont.resume(throwing: e)
                case .cancelled:
                    self.forget(l)
                    if !resumed { resumed = true; cont.resume(throwing: CancellationError()) }
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            queue.sync { listener = l }
            l.start(queue: queue)
        }
    }

    /// On `queue`. A listener that ended late must not take a newer one's
    /// place with it.
    private func forget(_ l: NWListener) {
        guard listener === l else { return }
        listener = nil
        boundPort = 0
    }

    /// Closes the listener and every connection, and keeps the held answers:
    /// a client whose link died with the node gets its answer when it
    /// reconnects (`bufferTTL`).
    func closeListener() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for c in conns.values { c.link.close() }
            conns.removeAll()
            boundPort = 0
        }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for c in conns.values { c.link.close() }
            conns.removeAll()
            held.removeAll()
            boundPort = 0
            peakDispatching = 0
        }
    }

    // MARK: - Connections (on `queue`)

    private func accept(_ nw: NWConnection) {
        var source: String?
        if let sourceLimit, case .hostPort(let host, _) = nw.endpoint {
            source = "\(host)"
            guard conns.values.filter({ !$0.paired && $0.source == source }).count < sourceLimit else {
                logger.warning("[door] too many new connections from one address, refusing one")
                nw.cancel()
                return
            }
        }
        guard let c = admit(WebSocketDoorLink(nw)) else { return }
        c.source = source
        nw.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            switch state {
            case .failed, .cancelled: self.conns[c.id] = nil
            default: break
            }
        }
        nw.start(queue: queue)
        receive(c, nw)
    }

    /// On `queue`. The room rules and the prove-by deadline, for any link.
    /// Nil when there is no room (the link is closed).
    private func admit(_ link: DoorLink) -> Conn? {
        let open = Array(conns)
        var reserve = false
        switch Self.room(open.map { (paired: $0.value.paired, opened: $0.value.opened, reserve: $0.value.reserve) }, now: Date()) {
        case .accept: break
        case .reserve:
            logger.notice("[door] full, taking one on a slot kept for paired clients")
            reserve = true
        case .refuse:
            logger.warning("[door] full of proven or new connections, refusing one")
            link.close()
            return nil
        case .evict(let i):
            logger.notice("[door] full, closing the oldest unproven connection")
            conns[open[i].key] = nil
            open[i].value.link.close()
        }
        nextConnId &+= 1
        let c = Conn(id: nextConnId, link, reserve: reserve)
        conns[c.id] = c
        queue.asyncAfter(deadline: .now() + (reserve ? Self.reserveProveWithin : Self.proveWithin)) { [weak self, weak c] in
            guard let self, let c, !c.paired, self.conns[c.id] != nil else { return }
            self.conns[c.id] = nil
            c.link.close()
        }
        return c
    }

    private func receive(_ c: Conn, _ nw: NWConnection) {
        nw.receiveMessage { [weak self, weak c] data, _, _, error in
            guard let self, let c else { return }
            if let data, !data.isEmpty { self.handle(data, from: c) }
            if error == nil, self.conns[c.id] != nil { self.receive(c, nw) }
            else { c.link.close(); self.conns[c.id] = nil }
        }
    }

    private func send(_ msg: [Any], to c: Conn) {
        guard let data = try? JSONSerialization.data(withJSONObject: msg, options: [.withoutEscapingSlashes]) else { return }
        c.link.send(data)
    }

    // MARK: - Parked connections (locked signing)
    //
    // A client's mesh stream that FIPS Node holds for Meshign while it sleeps
    // (`LockedSign`). Its NIP-01 text arrives in frames, not on a socket; the
    // door applies exactly the rules a websocket connection gets: room,
    // prove-by deadline, verify, paired checks, caps.

    /// Opens a parked connection. Nil when the door has no room for it (the
    /// link was closed).
    func attachParked(_ link: DoorLink) -> UInt64? {
        queue.sync {
            guard let c = admit(link) else { return nil }
            return c.id
        }
    }

    /// One NIP-01 message (text) from a parked connection.
    func receiveParked(_ data: Data, on id: UInt64) {
        queue.async { [weak self] in
            guard let self, let c = self.conns[id] else { return }
            guard data.count <= Self.maxMessageBytes else {
                self.send(["NOTICE", "invalid: message too large"], to: c); return
            }
            self.handle(data, from: c)
        }
    }

    /// The node closed a parked connection.
    func detachParked(_ id: UInt64) {
        queue.async { [weak self] in self?.conns[id] = nil }
    }

    private func handle(_ data: Data, from c: Conn) {
        guard let msg = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let verb = msg.first as? String else {
            send(["NOTICE", "invalid: not a NIP-01 message"], to: c)
            return
        }
        switch verb {
        case "REQ":
            guard msg.count >= 2, let sub = msg[1] as? String, !sub.isEmpty, sub.count <= 64 else {
                send(["NOTICE", "invalid: REQ"], to: c); return
            }
            if c.subs[sub] == nil, c.subs.count >= Self.maxSubsPerConnection {
                send(["CLOSED", sub, "error: too many subscriptions"], to: c); return
            }
            let filters = msg.dropFirst(2).compactMap { $0 as? [String: Any] }
            c.subs[sub] = filters
            send(["EOSE", sub], to: c)
            replayHeld(to: c)
        case "CLOSE":
            if msg.count >= 2, let sub = msg[1] as? String { c.subs[sub] = nil }
        case "EVENT":
            guard msg.count >= 2, let ev = msg[1] as? [String: Any] else {
                send(["NOTICE", "invalid: EVENT"], to: c); return
            }
            take(ev, from: c)
        case "AUTH":
            // Nothing here is gated by relay AUTH; NIP-46 encryption is the gate.
            if msg.count >= 2, let ev = msg[1] as? [String: Any], let id = ev["id"] as? String {
                send(["OK", id, true, ""], to: c)
            }
        default:
            send(["NOTICE", "unsupported: \(verb.prefix(16))"], to: c)
        }
    }

    /// A kind:24133 request for an account on this phone goes to the signer,
    /// once its signature checks and it is fresh and not a replay.
    private func take(_ ev: [String: Any], from c: Conn) {
        let id = ev["id"] as? String ?? ""
        let kind = (ev["kind"] as? Int) ?? (ev["kind"] as? NSNumber)?.intValue ?? -1
        guard kind == 24133 else {
            send(["OK", id, false, "blocked: this is a NIP-46 signer, not a relay"], to: c); return
        }
        let at = (ev["created_at"] as? Double) ?? Double(ev["created_at"] as? Int ?? 0)
        guard abs(Date().timeIntervalSince1970 - at) <= Self.maxSkew else {
            send(["OK", id, false, "invalid: created_at too far from now"], to: c); return
        }
        guard !id.isEmpty, !seenSet.contains(id) else {
            send(["OK", id, false, "duplicate: already taken"], to: c); return
        }
        // A reserve connection is judged on its first EVENT: later ones
        // wait for the decision, so nothing from a stranger reaches the
        // signer through a reserved slot.
        if c.deciding {
            guard c.waiting.count < Self.maxInFlight else {
                send(["OK", id, false, "rate-limited: too many requests in flight"], to: c); return
            }
            c.waiting.append(ev)
            return
        }
        guard c.inFlight < Self.maxInFlight else {
            send(["OK", id, false, "rate-limited: too many requests in flight"], to: c); return
        }
        c.inFlight += 1
        let decides = c.reserve && !c.paired
        if decides { c.deciding = true }
        Task.detached(priority: .userInitiated) { [weak self] in
            // The signature first, before anything about this phone's
            // accounts: a stranger learns nothing about which npubs this node
            // signs for (Tron audit #7). Off the main thread: a flood of
            // requests must not queue up on the tunnel's one main actor
            // (audit round 2, N2).
            let valid = Self.verify(ev)
            guard let self else { return }
            // Only the first `p` tag names the account: one keychain read per
            // message, however many tags it carries.
            let target = valid ? Self.pTags(ev).first : nil
            let hosted = target.map { Self.isHosted($0) } ?? false
            let client = (ev["pubkey"] as? String)?.lowercased()
            // A reserve slot is kept only by a client already paired with
            // the account (`connect` with a secret needs a normal slot).
            let pairedClient: Bool = {
                guard hosted, let target, let client else { return false }
                return Self.isPaired(target, client)
            }()
            let provesPaired = decides && pairedClient
            // Ids are remembered only once verified, so junk cannot push a
            // real request out of the seen list.
            let taken: Bool = self.queue.sync {
                // The slot is free once the OK is out, hosted or not, so a
                // run of slow requests looks the same for an account that is
                // here and one that isn't (round 1 #7 residual).
                c.inFlight -= 1
                if decides { c.deciding = false }
                guard valid, let client else {
                    self.send(["OK", id, false, "invalid: bad signature"], to: c)
                    self.closeIfUnproven(c, decides: decides)
                    return false
                }
                guard !self.seenSet.contains(id) else {
                    self.send(["OK", id, false, "duplicate: already taken"], to: c)
                    self.closeIfUnproven(c, decides: decides)
                    return false
                }
                self.remember(id)
                // Hosted or not, a signed request gets the same OK: one for
                // an account that isn't here is dropped after it.
                self.send(["OK", id, true, ""], to: c)
                if decides {
                    guard provesPaired else { self.closeIfUnproven(c, decides: true); return false }
                    c.paired = true
                    let later = c.waiting
                    c.waiting = []
                    self.queue.async { for e in later { self.take(e, from: c) } }
                }
                guard hosted, let account = target else { return false }
                c.clients.insert(client)
                self.markPaired(c, account: account, client: client)
                self.replayHeld(to: c)
                // Same OK either way: over the cap the request is dropped.
                guard Self.mayDispatch(running: self.dispatching, paired: pairedClient) else {
                    // A new pairing's `connect` comes from a key not paired
                    // yet, so a stranger flood can drop it here: the client
                    // gets OK and no answer, and has to try again.
                    logger.warning("[door] signer busy, dropping a request from \(pairedClient ? "a paired" : "an unpaired", privacy: .public) client (an unpaired one may be a new pairing's connect)")
                    return false
                }
                self.dispatching += 1
                self.peakDispatching = max(self.peakDispatching, self.dispatching)
                self.requestsTaken += 1
                return true
            }
            guard taken, let target else { return }
            await Self.dispatch(ev, target)
            self.queue.async {
                self.dispatching -= 1
                // A `connect` with the secret pairs during dispatch: mark the
                // connection now, not on the client's next request.
                if let client { self.markPaired(c, account: target, client: client) }
            }
        }
    }

    /// Hand-off to the signer. Tests swap it.
    nonisolated(unsafe) static var dispatch: @Sendable ([String: Any], String) async -> Void = {
        await FipsDoorDispatch.process($0, signerPubkey: $1)
    }
    /// Pure: whether one more request may go to the signer while `running`
    /// are. Strangers stop `pairedDispatchReserve` short of the cap.
    static func mayDispatch(running: Int, paired: Bool,
                            max: Int = maxDispatching, reserve: Int = pairedDispatchReserve) -> Bool {
        running < (paired ? max : max - reserve)
    }

    /// Most requests in `dispatch` at once since start. Tests read it.
    private(set) var peakDispatching = 0
    var peakDispatchingNow: Int { queue.sync { peakDispatching } }

    /// Signature check. Tests swap it.
    nonisolated(unsafe) static var verify: ([String: Any]) -> Bool = { LightEvent.verify(event: $0) }

    /// On `queue`. A reserve connection whose first EVENT did not prove a
    /// paired client gives its slot back.
    private func closeIfUnproven(_ c: Conn, decides: Bool) {
        guard decides, !c.paired else { return }
        c.waiting = []
        logger.notice("[door] reserved slot: first request not from a paired client, closing")
        conns[c.id] = nil
        c.link.close()
    }

    /// Whether `account` is an account on this phone (one Keychain read).
    /// Tests swap it.
    nonisolated(unsafe) static var isHosted: (String) -> Bool = { SharedKeychain.loadNsec(for: $0) != nil }
    /// Whether `client` is paired with `account`. Tests swap it.
    nonisolated(unsafe) static var isPaired: (_ account: String, _ client: String) -> Bool = {
        SharedStorage.getClientPermissions(signer: $0, client: $1) != nil
    }

    /// On `queue`.
    private func markPaired(_ c: Conn, account: String, client: String) {
        if !c.paired, Self.isPaired(account, client) { c.paired = true }
    }

    /// What a new connection gets when the door holds `open`.
    enum Room: Equatable { case accept, evict(Int), reserve, refuse }

    /// Pure. Reserve connections still unproven sit outside the normal
    /// count; ones that proved a paired client count like any paired one.
    /// Below `maxConnections`, accept. Full: the oldest normal connection
    /// with no paired client and older than `grace` makes room. Paired ones
    /// are never pushed out, and neither is one still in its grace, so a
    /// loop of fresh connections can't push a real client out before its
    /// first request. With nothing to evict, a free reserved slot takes the
    /// newcomer (kept only if its first EVENT proves a paired client); with
    /// none free it is refused.
    static func room(_ open: [(paired: Bool, opened: Date, reserve: Bool)], now: Date,
                     max: Int = maxConnections, grace: TimeInterval = grace,
                     reserved: Int = reservedSlots) -> Room {
        let unprovenReserve = open.filter { $0.reserve && !$0.paired }.count
        guard open.count - unprovenReserve >= max else { return .accept }
        let evictable = open.indices.filter {
            !open[$0].paired && !open[$0].reserve && now.timeIntervalSince(open[$0].opened) >= grace
        }
        if let i = evictable.min(by: { open[$0].opened < open[$1].opened }) { return .evict(i) }
        return unprovenReserve < reserved ? .reserve : .refuse
    }

    private func remember(_ id: String) {
        seenIds.append(id)
        seenSet.insert(id)
        if seenIds.count > 1024 {
            let old = seenIds.removeFirst()
            seenSet.remove(old)
        }
    }

    // MARK: - Answers

    /// Hands a signed answer to the connections that proved its client (its
    /// `p` tag), on their matching subscriptions, and holds it for that
    /// client's next connection: a link can die with the answer on it and the
    /// door never hears of it. True when sent or held.
    func deliver(_ event: [String: Any]) async -> Bool {
        queue.sync {
            dropOldHeld()
            held.append(Held(at: Self.now(), event: event, sentTo: send(event, toProven: conns.values)))
            if held.count > Self.maxBuffered {
                // One already sent makes room before one nobody got.
                held.remove(at: held.firstIndex { !$0.sentTo.isEmpty } ?? 0)
            }
            return true
        }
    }

    /// Held answers whose client `c` has proved and that `c` has not had, on
    /// its matching subs.
    private func replayHeld(to c: Conn) {
        dropOldHeld()
        for i in held.indices where !held[i].sentTo.contains(c.id) {
            held[i].sentTo.formUnion(send(held[i].event, toProven: [c]))
        }
    }

    private func dropOldHeld() {
        let now = Self.now()
        held.removeAll { now.timeIntervalSince($0.at) > Self.bufferTTL }
    }

    /// The clock for held answers. Tests swap it.
    nonisolated(unsafe) static var now: () -> Date = { Date() }

    /// Returns the connections it was sent on.
    private func send<S: Sequence>(_ event: [String: Any], toProven candidates: S) -> Set<UInt64> where S.Element == Conn {
        guard let client = Self.pTags(event).first else { return [] }
        var sent: Set<UInt64> = []
        for c in candidates where c.clients.contains(client) {
            for (sub, filters) in c.subs where Self.matches(event, filters) {
                send(["EVENT", sub, event], to: c)
                sent.insert(c.id)
            }
        }
        return sent
    }

    // MARK: - Pure helpers

    static func pTags(_ ev: [String: Any]) -> [String] {
        (ev["tags"] as? [[Any]] ?? []).compactMap { t in
            guard t.count >= 2, t[0] as? String == "p", let v = t[1] as? String else { return nil }
            return v.lowercased()
        }
    }

    /// NIP-01 filter match on the fields a NIP-46 client uses.
    static func matches(_ ev: [String: Any], _ filters: [[String: Any]]) -> Bool {
        filters.contains { f in
            if let kinds = f["kinds"] as? [Any] {
                let k = (ev["kind"] as? Int) ?? -1
                if !kinds.contains(where: { ($0 as? Int) == k }) { return false }
            }
            if let authors = f["authors"] as? [String], !authors.contains(ev["pubkey"] as? String ?? "") { return false }
            if let ids = f["ids"] as? [String], !ids.contains(ev["id"] as? String ?? "") { return false }
            if let ps = f["#p"] as? [String] {
                let have = Set(pTags(ev))
                if !ps.contains(where: { have.contains($0.lowercased()) }) { return false }
            }
            if let since = (f["since"] as? Int) ?? (f["since"] as? Double).map(Int.init) {
                let at = (ev["created_at"] as? Int) ?? 0
                // A held answer can predate a fresh REQ's "since now": allow a minute.
                if at < since - 60 { return false }
            }
            return true
        }
    }
}
