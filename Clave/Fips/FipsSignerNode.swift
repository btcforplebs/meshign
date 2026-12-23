import CryptoKit
import Foundation
import Observation
import P256K
import os.log

private let logger = Logger(subsystem: "dev.nostr.clave", category: "fips-node")

/// The phone's FIPS node, as Clave sees it. Clave runs no node of its own:
/// the FIPS Node app's tunnel runs the node. The signer and its NIP-46 door
/// run here in Meshign; the node serves mesh TCP 4846 to them through its
/// parked service (`LockedSign`, fips-apple `park.*`), and runs no signer.
///
/// What is left here:
/// - Ask FIPS Node (its bridge, UDP 127.0.0.1:4240, `docs/BRIDGE_CONTRACT.md`
///   in fips-apple) whether it runs and what its node npub is, for the link.
///   The npub comes only from a v2 `hello` the node key signed, and it is
///   pinned on first sight: an app squatting :4240 while FIPS Node is off
///   can't put its own key in the link (Tron audit #9).
/// - The door's "a request waits for a tap" signal refreshes the list.
/// The node key never comes here; the nsec never goes to the node's API.
@MainActor
@Observable
final class FipsSignerNode {
    static let shared = FipsSignerNode()

    enum State: Equatable { case off, starting, running, failed(String) }

    private(set) var state: State = .off
    private(set) var nodeNpub: String = ""

    private var wired = false
    private var poll: Task<Void, Never>?

    /// Idempotent: wire the pending signal, then keep the
    /// node's status fresh while the app runs.
    func start() async {
        if !wired {
            wired = true
            SharedSignal.observe(SharedSignal.pending) {
                Task { @MainActor in
                    NotificationCenter.default.post(name: .pendingRequestsUpdated, object: nil)
                }
            }
        }
        if state == .off { state = .starting }
        await refresh()
        guard poll == nil else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await self?.refresh()
            }
        }
    }

    func stop() {
        poll?.cancel()
        poll = nil
    }

    func refresh() async {
        #if DEBUG
        // Design stills: the simulator has no FIPS Node, so stand one in.
        // MESHIGN_MOCK_FIPS=stopped|unreachable shows the node-off states.
        let env = ProcessInfo.processInfo.environment
        if env["MESHIGN_STILL"] != nil {
            switch env["MESHIGN_MOCK_FIPS"] ?? "running" {
            case "stopped": state = .failed("FIPS Node is off. Turn it on to sign.")
            case "unreachable": state = .failed("FIPS Node isn't running. Install it and turn it on to sign.")
            default:
                nodeNpub = MockFipsStatusSource.nodeNpub
                state = .running
            }
            return
        }
        #endif
        let pinned = FipsNodePin.pinned
        let st = await Task.detached { FipsNodeBridge.hello(pinned: pinned) }.value
        switch st {
        case .node(let npub):
            if pinned == nil { FipsNodePin.pinned = npub }
            if nodeNpub != npub { logger.notice("[node] FIPS Node \(npub.prefix(16), privacy: .public)") }
            nodeNpub = npub
            state = .running
        case .stopped:
            state = .failed("FIPS Node is off. Turn it on to sign.")
        case .notYours:
            logger.error("[node] the bridge proved a key that isn't the pinned node")
            nodeNpub = ""
            state = .failed(FipsNodeBridge.notYours)
        case .tooOld:
            state = .failed("Update FIPS Node to sign.")
        case .none:
            state = .failed("FIPS Node isn't running. Install it and turn it on to sign.")
        }
    }

    /// Forgets the pinned node and asks again: the node that answers now is
    /// the one pinned.
    func forgetPinnedNode() async {
        logger.notice("[node] pinned FIPS Node forgotten from Settings")
        FipsNodePin.forget()
        nodeNpub = ""
        await refresh()
    }

    /// The pairing link for `signerPubkey`, or nil until FIPS Node is up.
    func bunkerURI(signerPubkey: String, secret: String) -> String? {
        guard state == .running else { return nil }
        return FipsPairing.bunkerURI(signerPubkey: signerPubkey, nodeNpub: nodeNpub, secret: secret)
    }
}

/// The node npub Meshign trusts: the first one a signed `hello` proved.
/// After that a bridge proving any other key is refused, as FIPS Node's
/// pairing doc says (`hello_reject`).
nonisolated enum FipsNodePin {
    static let key = "meshign.fips.pinnedNode"
    static var pinned: String? {
        get { UserDefaults.standard.string(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Forget the pinned node, so the next node that proves its key is
    /// trusted. For after a FIPS Node key reset or reinstall, or when another
    /// app answered first (audit round 2, S7). Settings asks before this.
    static func forget() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// The FIPS Node bridge's v2 `hello`: one UDP datagram to 127.0.0.1:4240,
/// answered by the node key's signature over a fresh challenge. No reply
/// within about a second means FIPS Node is not running.
nonisolated enum FipsNodeBridge {
    enum Hello: Equatable {
        /// The node proved this key (and it is the pinned one, if any).
        case node(String)
        /// The tunnel is up but the node is not running.
        case stopped
        /// A good signature by a key that isn't the pinned node.
        case notYours
        /// The node doesn't speak our api level.
        case tooOld
    }

    #if DEBUG && os(macOS)
    /// Mac tests answer on their own port: this Mac may run a real FIPS Node.
    nonisolated(unsafe) static var port: UInt16 = 4240
    #else
    static let port: UInt16 = 4240
    #endif
    static let notYours = "This isn't your FIPS Node."
    static let tag = Data("fipsnode-bridge/1/node".utf8)

    static func hello(pinned: String?, timeout: TimeInterval = 1) -> Hello? {
        var nc = Data(count: 16)
        _ = nc.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        // `app` only names who asks: the node answers paired or not, and a
        // throwaway key per hello keeps nothing to track between asks.
        guard let appKey = try? P256K.Schnorr.PrivateKey(),
              let app = try? Bech32.encode(hrp: "npub", data: Data(appKey.xonly.bytes)) else { return nil }
        let req = #"{"v":2,"op":"hello","api":1,"app":"\#(app)","nc":"\#(hex(nc))"}"#
        guard let reply = ask(Data(req.utf8), timeout: timeout) else { return nil }
        return check(reply, nc: nc, app: Data(appKey.xonly.bytes), pinned: pinned)
    }

    /// Pure: what a `hello` reply proves, for challenge `nc` from app key
    /// `app` (32 bytes, x-only). Nil for a reply that proves nothing (bad
    /// signature, malformed): the same as no FIPS Node.
    static func check(_ reply: Data, nc: Data, app: Data, pinned: String?) -> Hello? {
        guard let o = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
              o["v"] as? Int == 2, o["op"] as? String == "hello" else { return nil }
        switch o["error"] as? String {
        case "node_stopped": return .stopped
        case "api_level": return .tooOld
        case .some: return nil
        case .none: break
        }
        guard o["ok"] as? String == "hello",
              let node = o["node"] as? String,
              let dec = try? Bech32.decode(node), dec.hrp == "npub", dec.data.count == 32,
              let ns = unhex(o["ns"] as? String, bytes: 16),
              let sig = unhex(o["sig"] as? String, bytes: 64),
              nc.count == 16, app.count == 32,
              let signature = try? P256K.Schnorr.SchnorrSignature(dataRepresentation: sig) else { return nil }
        var digest = Array(SHA256.hash(data: tag + nc + ns + app))
        guard P256K.Schnorr.XonlyKey(dataRepresentation: dec.data).isValid(signature, for: &digest) else { return nil }
        if let pinned, pinned != node { return .notYours }
        return .node(node)
    }

    static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    static func unhex(_ s: String?, bytes: Int) -> Data? {
        guard let s, s.count == bytes * 2 else { return nil }
        var out = Data(capacity: bytes)
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard s[i..<j].allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }),
                  let b = UInt8(s[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        return out
    }

    static func ask(_ data: Data, timeout: TimeInterval) -> Data? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let sent = data.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == data.count else { return nil }
        var buf = [UInt8](repeating: 0, count: 9216)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 0 else { return nil }
        return Data(buf[0..<n])
    }
}
