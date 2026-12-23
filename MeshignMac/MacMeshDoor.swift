import CryptoKit
import Foundation
import Network
import Observation
import os.log

private let logger = Logger(subsystem: "dev.nostr.clave", category: "mac-door")

/// The Mac's way in from the mesh.
///
/// On the iPhone, FIPS Node holds a client's stream while Meshign sleeps
/// (`LockedSign`). A Mac app isn't suspended, and the Mac's bridge has no
/// parked service, so here the door listens for itself, as the contract says
/// (fips-apple `docs/BRIDGE_CONTRACT.md`, `listen`, the Mac rules):
///
/// 1. bind the node's own mesh address on port 4846. Never `::`, never
///    another address;
/// 2. ask the bridge to `listen`, which opens that port to the mesh;
/// 3. do both again when the node restarts, and `listen` again now and then,
///    since the node closes the port when it stops seeing the socket.
///
/// The address comes from the key the node signed for (`hello`, pinned by
/// `FipsSignerNode`), not from `status`, which any local program could
/// answer. `status` is only read for `run_id`, a hint that the node
/// restarted. Anyone on the mesh can connect, so `FipsBunkerDoor` treats
/// every connection as a stranger until it proves a paired client.
@MainActor
@Observable
final class MacMeshDoor {
    static let shared = MacMeshDoor()

    enum State: Equatable {
        /// No FIPS Node, or no account to sign for.
        case closed
        /// The node is on; the port isn't open yet. Trying.
        case opening
        case open
        /// The port can't be opened, and why.
        case blocked(String)
    }

    private(set) var state: State = .closed { didSet { if state != oldValue { stateChanged() } } }

    @ObservationIgnored private let bridge: MacBridge
    @ObservationIgnored private let door: FipsBunkerDoor
    @ObservationIgnored private let port: UInt16
    @ObservationIgnored private let address: @MainActor (String) -> String?
    @ObservationIgnored private let now: () -> Date

    @ObservationIgnored private var boundTo: String?
    @ObservationIgnored private var run: String?
    @ObservationIgnored private var listenedAt: Date?
    @ObservationIgnored private var misses = 0
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var hold: NSObjectProtocol?

    /// How often an open port is asked for again.
    static let renewEvery: TimeInterval = 30
    /// `hello` answers missed in a row before the door closes: one lost
    /// datagram must not cut every client off.
    static let missesToClose = 3

    init(bridge: MacBridge = LiveMacBridge(), door: FipsBunkerDoor = .shared,
         port: UInt16 = FipsPairing.signerPort,
         address: @escaping @MainActor (String) -> String? = FipsMeshAddress.of,
         now: @escaping () -> Date = { Date() }) {
        self.bridge = bridge
        self.door = door
        door.sourceLimit = FipsBunkerDoor.unprovenPerSource
        self.port = port
        self.address = address
        self.now = now
    }

    /// One look at the node: opens, renews, moves or closes the door.
    /// `hasAccount` is false when there is no key to sign with, and then no
    /// port is served.
    func tick(node: FipsSignerNode.State, npub: String, hasAccount: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }

        guard hasAccount else { await close(); return }
        guard node == .running, let host = address(npub) else {
            misses += 1
            // Another key on the bridge is not a lost datagram.
            if node == .failed(FipsNodeBridge.notYours) || misses >= Self.missesToClose { await close() }
            return
        }
        misses = 0

        let nowRun = await bridge.run()
        if boundTo != nil, boundTo != host || (nowRun != nil && run != nil && nowRun != run) || door.port == 0 {
            logger.notice("[mac-door] the node changed, binding again")
            unbind()
        }
        if let nowRun { run = nowRun }

        if boundTo == nil {
            do {
                try await bind(host)
                boundTo = host
            } catch {
                logger.error("[mac-door] bind failed: \(error.localizedDescription, privacy: .public)")
                state = Self.isInUse(error)
                    ? .blocked("Another program on this Mac uses port \(port).")
                    : .opening
                return
            }
        }

        if let at = listenedAt, state == .open, now().timeIntervalSince(at) < Self.renewEvery { return }
        switch await bridge.listen(port) {
        case .listening:
            listenedAt = now()
            state = .open
        case .refused(let error, let message):
            logger.error("[mac-door] listen refused: \(error, privacy: .public) \(message, privacy: .public)")
            // The node looked and didn't find this socket on its address:
            // bind a new one next time.
            unbind()
            state = .blocked(Self.words(error, port: port))
        case nil:
            // An open port stays open; the node forgets it only on restart.
            if state != .open { state = .opening }
        }
    }

    /// The system frees a closed listener's port a moment later, so after a
    /// node restart our own old one can still hold it. A program that really
    /// has the port still has it half a second on.
    private func bind(_ host: String) async throws {
        for left in (0..<10).reversed() {
            do {
                _ = try await door.start(on: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any)
                return
            } catch where Self.isInUse(error) && left > 0 {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Quit, or no account left: gives the port back.
    func close() async {
        if boundTo != nil { await bridge.unlisten(port) }
        unbind()
        state = .closed
    }

    /// Asks for the port again at the next look (the Mac woke up).
    func renewSoon() { listenedAt = nil }

    /// Held answers stay, for clients that come back.
    private func unbind() {
        door.closeListener()
        boundTo = nil
        listenedAt = nil
    }

    /// While the door is open the Mac may not slow Meshign down (App Nap),
    /// or requests would wait with the window closed. The Mac itself may
    /// still go to sleep.
    private func stateChanged() {
        logger.notice("[mac-door] \(String(describing: self.state), privacy: .public)")
        if state == .open, hold == nil {
            hold = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Signing for apps on the FIPS mesh")
        } else if state == .closed, let h = hold {
            ProcessInfo.processInfo.endActivity(h)
            hold = nil
        }
    }

    static func isInUse(_ error: Error) -> Bool {
        if case .posix(.EADDRINUSE)? = error as? NWError { return true }
        return false
    }

    /// What the person can do about a refusal. The node's own message talks
    /// to developers; it goes to the log.
    static func words(_ error: String, port: UInt16) -> String {
        switch error {
        case "addr_in_use": "Another app already uses port \(port) on FIPS Node."
        case "out_of_memory": "FIPS Node has no free ports left for apps."
        case "permission_denied": "FIPS Node didn't open port \(port). Another program on this Mac may be using it."
        default: "FIPS Node didn't open port \(port)."
        }
    }
}

// MARK: - The bridge

nonisolated enum MacListenReply: Equatable, Sendable {
    case listening
    case refused(error: String, message: String)

    /// Pure. Nil when it isn't an answer to `listen` for `port`.
    static func parse(_ data: Data, port: UInt16) -> MacListenReply? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              o["op"] as? String == "listen" else { return nil }
        if o["ok"] as? String == "listening" { return (o["port"] as? Int) == Int(port) ? .listening : nil }
        guard let e = o["error"] as? String else { return nil }
        return .refused(error: e, message: o["message"] as? String ?? "")
    }
}

protocol MacBridge: Sendable {
    /// The node's run id. Nil when it didn't answer.
    func run() async -> String?
    func listen(_ port: UInt16) async -> MacListenReply?
    func unlisten(_ port: UInt16) async
}

/// FIPS Node for Mac, bridge v1 on 127.0.0.1:4240.
nonisolated struct LiveMacBridge: MacBridge {
    static let app = "Meshign"

    static func request(_ op: String, port: UInt16) -> Data {
        Data(#"{"v":1,"op":"\#(op)","port":\#(port),"app":"\#(app)"}"#.utf8)
    }

    func run() async -> String? {
        await Task.detached { BridgeFipsStatusSource.ask()?["run_id"] as? String }.value
    }

    func listen(_ port: UInt16) async -> MacListenReply? {
        await Task.detached {
            FipsNodeBridge.ask(Self.request("listen", port: port), timeout: 1)
                .flatMap { MacListenReply.parse($0, port: port) }
        }.value
    }

    func unlisten(_ port: UInt16) async {
        await Task.detached { Self.unlistenNow(port) }.value
    }

    /// Also from `applicationWillTerminate`, which can't wait for a task.
    static func unlistenNow(_ port: UInt16) {
        _ = FipsNodeBridge.ask(request("unlisten", port: port), timeout: 0.3)
    }
}

/// A node's mesh address from its npub: `fd`, then the first 15 bytes of
/// SHA-256 over the 32-byte key (the contract's `resolve`, upstream
/// `FipsAddress::from_node_addr`).
enum FipsMeshAddress {
    static func of(_ npub: String) -> String? {
        guard let dec = try? Bech32.decode(npub), dec.hrp == "npub", dec.data.count == 32 else { return nil }
        let b = [0xfd] + SHA256.hash(data: dec.data).prefix(15)
        return stride(from: 0, to: 16, by: 2)
            .map { String(UInt16(b[$0]) << 8 | UInt16(b[$0 + 1]), radix: 16) }
            .joined(separator: ":")
    }
}
