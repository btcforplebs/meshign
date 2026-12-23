import Foundation

/// What Meshign shows about the phone's FIPS node: is it up, which key it
/// runs under, and which mesh peers it is linked to right now.
///
/// Release reads FIPS Node's bridge (`BridgeFipsStatusSource`, the v1
/// `status` op). Whatever the bridge doesn't report stays empty and its row
/// is hidden: the screens never fill a gap with sample data. The design-phase
/// `MockFipsStatusSource` exists in DEBUG builds only.
struct FipsMeshStatus: Equatable, Sendable {
    enum Reachability: Equatable, Sendable {
        /// FIPS Node answered and its node runs.
        case running
        /// FIPS Node answered but its node is stopped (tunnel off).
        case stopped
        /// No answer: FIPS Node isn't installed, or its tunnel is off.
        case unreachable
    }

    var reachability: Reachability
    /// The node's own mesh key. Identifies this phone on the mesh; it is
    /// never the user's Nostr address and never signs for an account.
    var nodeNpub: String
    /// Empty when the node didn't say.
    var meshAddress: String
    var uptime: TimeInterval
    /// 0 when the node didn't say.
    var mtu: Int
    var peers: [FipsMeshPeer]
    /// The Nostr relays the node watches for kind 37195 adverts.
    var discoveryRelays: [String]
    /// When the snapshot was taken by the node.
    var asOf: Date
    /// False when the node couldn't read its peer list (`read_error`): that
    /// means "no peer feed", not "no peers", so counts show a dash.
    var peerFeed: Bool = true

    static let unreachable = FipsMeshStatus(
        reachability: .unreachable, nodeNpub: "", meshAddress: "", uptime: 0,
        mtu: 0, peers: [], discoveryRelays: [], asOf: .now)
}

struct FipsMeshPeer: Identifiable, Equatable, Sendable {
    enum Link: String, Equatable, Sendable {
        /// Noise handshake done, traffic flowing.
        case up
        /// Dialing or handshaking.
        case connecting
        /// Was up, no traffic for a while; the node will drop it soon.
        case stale
    }

    enum Transport: String, Equatable, Sendable {
        case udp = "UDP", tcp = "TCP", ble = "Bluetooth", lan = "Local network"
    }

    /// How the node came to dial this peer.
    enum Origin: String, Equatable, Sendable {
        /// One of the recommended public nodes, chosen for this phone.
        case recommended
        /// Found through a kind 37195 advert on a discovery relay.
        case discovered
        /// Found on the local network or over Bluetooth.
        case nearby
    }

    var id: String { npub }
    var npub: String
    var displayName: String?
    var link: Link
    /// nil when the node didn't say; the row is hidden.
    var transport: Transport?
    var transportAddress: String?
    /// nil when the node didn't say (the bridge has no dial bookkeeping yet).
    var origin: Origin?
    /// Smoothed round-trip time; nil until the first sample.
    var srttMs: Int?
    var linkedSince: Date?
    var lastSeen: Date
    var bytesIn: Int64?
    var bytesOut: Int64?
    /// The relays this peer's kind 37195 advert was seen on, most recent
    /// first. Empty for nearby peers (no advert involved).
    var advertRelays: [AdvertSighting]

    struct AdvertSighting: Identifiable, Equatable, Sendable {
        var id: String { relay }
        var relay: String
        var seenAt: Date
    }
}

/// Anything that can produce a status snapshot. The Settings screens only
/// talk to this, so the mock and the real tunnel read are interchangeable.
protocol FipsStatusSource: Sendable {
    func snapshot() async -> FipsMeshStatus
}

/// Holds the latest snapshot for the UI and refreshes it every few seconds
/// while a FIPS screen is on screen.
@MainActor
@Observable
final class FipsMeshStore {
    static let shared = FipsMeshStore(source: FipsMeshStore.defaultSource())

    private(set) var status: FipsMeshStatus = .unreachable
    private(set) var loaded = false
    private let source: FipsStatusSource
    private var poll: Task<Void, Never>?

    init(source: FipsStatusSource) { self.source = source }

    /// True while the screens show sample data (DEBUG design stills only).
    var isMock: Bool {
        #if DEBUG
        source is MockFipsStatusSource
        #else
        false
        #endif
    }

    func refresh() async {
        status = await source.snapshot()
        loaded = true
    }

    func startPolling() {
        guard poll == nil else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func stopPolling() {
        poll?.cancel()
        poll = nil
    }

    /// The live bridge. DEBUG builds may opt into the mock for design stills
    /// with `MESHIGN_MOCK_FIPS=running|stopped|unreachable`; Release never can.
    static func defaultSource() -> FipsStatusSource {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        switch env["MESHIGN_MOCK_FIPS"] ?? (env["MESHIGN_STILL"] != nil ? "running" : nil) {
        case "running": return MockFipsStatusSource(state: .running)
        case "stopped": return MockFipsStatusSource(state: .stopped)
        case "unreachable": return MockFipsStatusSource(state: .unreachable)
        default: break
        }
        #endif
        return BridgeFipsStatusSource()
    }
}

/// The real status: FIPS Node's bridge `status` op (UDP 127.0.0.1:4240,
/// fips-apple docs/BRIDGE_CONTRACT.md). It reports the node and its direct,
/// authenticated peers. It has no discovery relays, advert relays, peer
/// origin or byte counters, so those stay empty and their rows hide.
nonisolated struct BridgeFipsStatusSource: FipsStatusSource {
    func snapshot() async -> FipsMeshStatus {
        let reply = await Task.detached { Self.ask() }.value
        return Self.parse(reply, now: .now)
    }

    /// Pure, for tests. nil reply = no answer = FIPS Node not running.
    static func parse(_ reply: [String: Any]?, now: Date) -> FipsMeshStatus {
        guard let o = reply else { return .unreachable }
        guard o["running"] as? Bool == true, let npub = o["npub"] as? String, npub.hasPrefix("npub1") else {
            var s = FipsMeshStatus.unreachable
            s.reachability = .stopped
            s.asOf = now
            return s
        }
        let peers: [FipsMeshPeer] = (o["peers"] as? [[String: Any]] ?? []).compactMap { r in
            guard let pk = r["npub"] as? String, pk.hasPrefix("npub1") else { return nil }
            let name = (r["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let addr = (r["transport_addr"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let lastMs = (r["last_seen_ms"] as? NSNumber)?.doubleValue
            let authMs = (r["authenticated_at_ms"] as? NSNumber)?.doubleValue
            return FipsMeshPeer(
                npub: pk, displayName: name,
                // The bridge lists authenticated peers only.
                link: .up,
                transport: (r["transport"] as? String).flatMap(transport),
                transportAddress: addr, origin: nil,
                srttMs: (r["srtt_ms"] as? NSNumber)?.intValue,
                linkedSince: authMs.map { Date(timeIntervalSince1970: $0 / 1000) },
                lastSeen: now.addingTimeInterval(-(lastMs ?? 0) / 1000),
                bytesIn: nil, bytesOut: nil, advertRelays: [])
        }
        return FipsMeshStatus(
            reachability: .running, nodeNpub: npub,
            meshAddress: o["address"] as? String ?? "",
            uptime: (o["uptime_s"] as? NSNumber)?.doubleValue ?? 0,
            mtu: (o["mtu"] as? NSNumber)?.intValue ?? 0,
            peers: peers, discoveryRelays: [], asOf: now,
            peerFeed: o["read_error"] == nil)
    }

    /// One `status` datagram to the bridge; nil when nothing answers within
    /// about a second. (Same wire as `FipsNodeBridge.status`, which keeps
    /// only running + npub; this one needs the whole reply.)
    nonisolated static func ask(timeout: TimeInterval = 1) -> [String: Any]? {
        let req = Data(#"{"v":1,"op":"status","app":"Meshign"}"#.utf8)
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = FipsNodeBridge.port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let sent = req.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == req.count else { return nil }
        var buf = [UInt8](repeating: 0, count: 9216)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 0,
              let o = (try? JSONSerialization.jsonObject(with: Data(buf[0..<n]))) as? [String: Any],
              o["ok"] as? String == "status" || o["running"] as? Bool == false else { return nil }
        return o
    }

    private static func transport(_ s: String) -> FipsMeshPeer.Transport? {
        switch s.lowercased() {
        case "udp": .udp
        case "tcp": .tcp
        case "ble": .ble
        case "lan": .lan
        default: nil
        }
    }
}

// MARK: - Parked status (locked signing, iPhone only)

#if os(iOS)
extension LockedSign.State {
    /// One line under the "Sign while locked" switch.
    var caption: String {
        switch self {
        case .off:
            return "Off."
        case .unsupported:
            return "On, but this FIPS Node can't hold requests for Meshign yet."
        case .ready(let parked):
            return parked > 0 ? "On. \(parked) wake lines held by FIPS Node." : "On. Waiting for FIPS Node."
        case .failed(let why):
            return "FIPS Node said no: \(why)"
        }
    }

    var isWorking: Bool { if case .ready = self { return true } else { return false } }
}
#endif
