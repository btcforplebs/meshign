import Network
import XCTest
@testable import Clave

/// FIPS Node for Mac, as the door sees it.
final class FakeBridge: MacBridge, @unchecked Sendable {
    private let lock = NSLock()
    private var _run: String? = "run-1"
    private var _reply: MacListenReply? = .listening
    private var _asked: [String] = []

    var runID: String? { get { lock.withLock { _run } } set { lock.withLock { _run = newValue } } }
    var reply: MacListenReply? { get { lock.withLock { _reply } } set { lock.withLock { _reply = newValue } } }
    var asked: [String] { lock.withLock { _asked } }

    func run() async -> String? { runID }
    func listen(_ port: UInt16) async -> MacListenReply? { lock.withLock { _asked.append("listen \(port)"); return _reply } }
    func unlisten(_ port: UInt16) async { lock.withLock { _asked.append("unlisten \(port)") } }
}

@MainActor
final class MacDoorTests: XCTestCase {
    private let bridge = FakeBridge()
    private let door = FipsBunkerDoor()
    private var now = Date(timeIntervalSince1970: 1_000)
    private var port: UInt16 = 0
    private var mac: MacMeshDoor!

    override func setUp() async throws {
        port = try Self.freePort()
        mac = make { _ in "127.0.0.1" }
    }

    override func tearDown() async throws {
        await mac.close()
        door.stop()
    }

    private func make(_ address: @escaping @MainActor (String) -> String?) -> MacMeshDoor {
        MacMeshDoor(bridge: bridge, door: door, port: port, address: address, now: { [unowned self] in now })
    }

    static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var n = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &a) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.bind(fd, $0, n) == 0, getsockname(fd, $0, &n) == 0 else { throw POSIXError(.EADDRINUSE) }
            }
        }
        return UInt16(bigEndian: a.sin_port)
    }

    private func tick(_ node: FipsSignerNode.State = .running, account: Bool = true) async {
        await mac.tick(node: node, npub: "npub1x", hasAccount: account)
    }

    // MARK: The address

    /// The same key and address as FIPS Node's own test.
    func testTheMeshAddressComesFromTheNodesKey() {
        XCTAssertEqual(FipsMeshAddress.of("npub10xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqpkge6d"),
                       "fd13:2f39:a98c:31ba:addb:a652:5f5d:43f2")
        XCTAssertNil(FipsMeshAddress.of(""))
        XCTAssertNil(FipsMeshAddress.of("npub1notakey"))
    }

    /// Never `::` or any other address the Mac has.
    func testItListensOnThatOneAddressOnly() async throws {
        await tick()
        XCTAssertEqual(mac.state, .open)
        let reached = try await Self.connects("127.0.0.1", port)
        XCTAssertTrue(reached)
        let other = try await Self.connects("::1", port)
        XCTAssertFalse(other, "answers on an address it wasn't told to")
    }

    // MARK: Opening

    func testNoKeyNoPort() async {
        await tick(account: false)
        XCTAssertEqual(mac.state, .closed)
        XCTAssertEqual(door.port, 0)
        XCTAssertEqual(bridge.asked, [])
    }

    func testNoNodeNoPort() async {
        for _ in 0..<5 { await tick(.failed("FIPS Node is off.")) }
        XCTAssertEqual(mac.state, .closed)
        XCTAssertEqual(door.port, 0)
        XCTAssertEqual(bridge.asked, [])
    }

    /// The contract: serve the port first, then ask for it.
    func testItBindsBeforeItAsks() async {
        await tick()
        XCTAssertEqual(door.port, port)
        XCTAssertEqual(bridge.asked, ["listen \(port)"])
    }

    func testAnOpenPortIsAskedForAgainEveryHalfMinuteAndAfterAWake() async {
        await tick(); await tick()
        XCTAssertEqual(bridge.asked.count, 1)
        now += MacMeshDoor.renewEvery + 1
        await tick()
        XCTAssertEqual(bridge.asked.count, 2)
        mac.renewSoon()
        await tick()
        XCTAssertEqual(bridge.asked.count, 3)
        XCTAssertEqual(door.port, port, "the same listener all along")
    }

    // MARK: The node comes and goes

    func testARestartedNodeGetsANewListenerAndANewAsk() async {
        await tick()
        bridge.runID = "run-2"
        await tick()
        XCTAssertEqual(mac.state, .open)
        XCTAssertEqual(door.port, port)
        XCTAssertEqual(bridge.asked, ["listen \(port)", "listen \(port)"])
    }

    func testOneMissedAnswerKeepsClientsConnected() async {
        await tick()
        await tick(.failed("no answer")); await tick(.failed("no answer"))
        XCTAssertEqual(mac.state, .open)
        await tick()
        await tick(.failed("no answer")); await tick(.failed("no answer"))
        XCTAssertEqual(mac.state, .open, "misses are counted in a row")
        await tick(.failed("no answer"))
        XCTAssertEqual(mac.state, .closed)
        XCTAssertEqual(door.port, 0)
    }

    /// Another program answering as the node closes the door at once.
    func testAnotherKeyOnTheBridgeClosesTheDoorAtOnce() async {
        await tick()
        await tick(.failed(FipsNodeBridge.notYours))
        XCTAssertEqual(mac.state, .closed)
        XCTAssertEqual(door.port, 0)
    }

    func testTheLastKeyDeletedGivesThePortBack() async {
        await tick()
        await tick(account: false)
        XCTAssertEqual(mac.state, .closed)
        XCTAssertEqual(door.port, 0)
        XCTAssertEqual(bridge.asked.last, "unlisten \(port)")
    }

    // MARK: Refused

    func testARefusalIsShownAndTriedAgain() async {
        bridge.reply = .refused(error: "permission_denied", message: "no socket on the mesh address")
        await tick()
        guard case .blocked(let why) = mac.state else { return XCTFail("\(mac.state)") }
        XCTAssertFalse(why.contains("socket"), "the node's words are for developers")
        XCTAssertEqual(door.port, 0, "nothing is served on a port the node didn't open")
        bridge.reply = .listening
        await tick()
        XCTAssertEqual(mac.state, .open)
    }

    func testNoAnswerToTheAskIsNotReady() async {
        bridge.reply = nil
        await tick()
        XCTAssertEqual(mac.state, .opening)
        bridge.reply = .listening
        await tick()
        XCTAssertEqual(mac.state, .open)
        bridge.reply = nil
        now += MacMeshDoor.renewEvery + 1
        await tick()
        XCTAssertEqual(mac.state, .open, "a lost datagram doesn't close an open port")
    }

    func testAPortAnotherProgramHoldsIsSaid() async throws {
        let holder = FipsBunkerDoor()
        _ = try await holder.startForMesh(on: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)))
        await tick()
        XCTAssertEqual(mac.state, .blocked("Another program on this Mac uses port \(port)."))
        XCTAssertEqual(bridge.asked, [], "a port someone else serves is never opened to the mesh")
        holder.stop()
        try await Task.sleep(for: .milliseconds(300))
        await tick()
        XCTAssertEqual(mac.state, .open)
    }

    /// The node said it runs, but its address isn't on this Mac yet.
    func testAnAddressThisMacDoesntHaveYetIsNotAnError() async {
        mac = make { _ in "fd00:dead:beef::1" }
        await tick()
        XCTAssertEqual(mac.state, .opening)
        XCTAssertEqual(bridge.asked, [])
    }

    // MARK: The bridge's wire

    func testTheRequestsAreTheContracts() throws {
        let o = try XCTUnwrap(try JSONSerialization.jsonObject(with: LiveMacBridge.request("listen", port: 4846)) as? [String: Any])
        XCTAssertEqual(o["v"] as? Int, 1)
        XCTAssertEqual(o["op"] as? String, "listen")
        XCTAssertEqual(o["port"] as? Int, 4846)
        XCTAssertEqual(o["app"] as? String, "Meshign")
        XCTAssertEqual(o.count, 4, "no key, name or address goes to the node")
    }

    func testListenReplies() {
        func parse(_ s: String) -> MacListenReply? { .parse(Data(s.utf8), port: 4846) }
        XCTAssertEqual(parse(#"{"op":"listen","ok":"listening","port":4846}"#), .listening)
        XCTAssertNil(parse(#"{"op":"listen","ok":"listening","port":4847}"#), "another port's answer")
        XCTAssertNil(parse(#"{"op":"status","ok":"listening","port":4846}"#))
        XCTAssertNil(parse("{}")); XCTAssertNil(parse("nonsense"))
        XCTAssertEqual(parse(#"{"op":"listen","error":"addr_in_use","message":"m"}"#),
                       .refused(error: "addr_in_use", message: "m"))
    }

    /// Over real UDP, to a stand-in on a free local port.
    func testTheLiveBridgeAsksOnTheWire() async throws {
        let saved = FipsNodeBridge.port
        defer { FipsNodeBridge.port = saved }
        let node = try UDPBridge()
        FipsNodeBridge.port = node.port
        let live = LiveMacBridge()
        let run = await live.run()
        XCTAssertEqual(run, "r1")
        let reply = await live.listen(4846)
        XCTAssertEqual(reply, .listening)
        await live.unlisten(4846)
        XCTAssertEqual(node.ops, ["status", "listen", "unlisten"])
        node.stop()
    }

    // MARK: One source

    /// One address can't fill the door: past its share it is hung up on.
    func testOneSourceGetsOnlyItsShareOfConnections() async throws {
        await tick()
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        let flood = (0..<20).map { _ in NWConnection(host: "127.0.0.1", port: port, using: .tcp) }
        defer { flood.forEach { $0.cancel() } }
        let ended = Ended()
        for c in flood {
            c.stateUpdateHandler = { [weak c] s in
                guard s == .ready, let c else { return }
                c.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, done, error in if done || error != nil { ended.add() } }
            }
            c.start(queue: .global())
        }
        for _ in 0..<100 where ended.count < 14 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(ended.count, 20 - FipsBunkerDoor.unprovenPerSource)
        XCTAssertNil(FipsBunkerDoor().sourceLimit, "the iPhone's door has no such limit")
    }

    /// The app makes its door at launch, tests too. The limit comes with
    /// the mesh listener only, so the loopback door used elsewhere keeps none.
    func testTheLimitComesWithTheMeshListenerOnly() async throws {
        XCTAssertNil(door.sourceLimit, "made, not opened")
        await tick()
        XCTAssertEqual(door.sourceLimit, FipsBunkerDoor.unprovenPerSource)
        await mac.close()
        _ = try await door.start()
        XCTAssertNil(door.sourceLimit, "a loopback door after it")
    }

    private final class Ended: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func add() { lock.withLock { n += 1 } }
    }

    // MARK: Steps

    static func connects(_ host: NWEndpoint.Host, _ port: UInt16) async throws -> Bool {
        let c = NWConnection(host: host, port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: .tcp)
        defer { c.cancel() }
        c.start(queue: .global())
        for _ in 0..<100 {
            if c.state == .ready { return true }
            if case .waiting = c.state { return false }
            if case .failed = c.state { return false }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// A bridge on 127.0.0.1 that answers as the contract shows.
private final class UDPBridge: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var seen: [String] = []
    var ops: [String] { lock.withLock { seen } }

    init() throws {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var n = socklen_t(MemoryLayout<sockaddr_in>.size)
        let (s, bound) = withUnsafeMutablePointer(to: &a) { [fd] in
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
                (fd, Darwin.bind(fd, p, n) == 0 && getsockname(fd, p, &n) == 0)
            }
        }
        guard bound else { throw POSIXError(.EADDRINUSE) }
        port = UInt16(bigEndian: a.sin_port)
        Thread.detachNewThread { [weak self] in
            var buf = [UInt8](repeating: 0, count: 2048)
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            while true {
                let got = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(s, &buf, buf.count, 0, $0, &len) }
                }
                guard got > 0, let self,
                      let o = (try? JSONSerialization.jsonObject(with: Data(buf[0..<got]))) as? [String: Any],
                      let op = o["op"] as? String else { return }
                self.lock.withLock { self.seen.append(op) }
                let answer = switch op {
                case "status": #"{"v":1,"op":"status","ok":"status","running":true,"run_id":"r1"}"#
                case "listen": #"{"v":1,"op":"listen","ok":"listening","port":4846}"#
                default: #"{"v":1,"op":"\#(op)","ok":"closed"}"#
                }
                _ = withUnsafePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(s, answer, answer.utf8.count, 0, $0, len) }
                }
            }
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}
