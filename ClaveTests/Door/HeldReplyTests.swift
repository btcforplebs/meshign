import Network
import XCTest
@testable import Clave

/// Issue 33, point 2: the socket drops while a request is being signed, so
/// the door holds the reply. These pin who gets it afterwards. A REQ says
/// only which client someone asks about, so it can't free a held reply: the
/// client has to send one signed request (a `ping` will do) on its new
/// connection. The same goes for an answer sent into a link that was dying:
/// the door can't tell, so it holds sent ones too.
final class HeldReplyTests: XCTestCase {
    private final class Link: DoorLink, @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [[Any]] = []
        private var dead = false
        /// From here on nothing sent arrives, and the door isn't told.
        func die() { lock.withLock { dead = true } }
        func send(_ text: Data) {
            let a = (try? JSONSerialization.jsonObject(with: text)) as? [Any] ?? []
            lock.withLock { if !dead { sent.append(a) } }
        }
        func close() {}
        func count(_ verb: String) -> Int { lock.withLock { sent.filter { $0.first as? String == verb }.count } }
        var eventIds: [String] {
            lock.withLock { sent.compactMap { $0.first as? String == "EVENT" ? ($0.last as? [String: Any])?["id"] as? String : nil } }
        }
    }

    private let door = FipsBunkerDoor.shared
    private let signer = Data((0..<32).map { _ in UInt8.random(in: 1...255) })
    private let client = Data((0..<32).map { _ in UInt8.random(in: 1...255) })
    private var signerPub = "", clientPub = ""

    private var savedHosted: ((String) -> Bool)!
    private var savedPaired: ((String, String) -> Bool)!
    private var savedDispatch: (@Sendable ([String: Any], String) async -> Void)!

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedHosted = FipsBunkerDoor.isHosted
        savedPaired = FipsBunkerDoor.isPaired
        savedDispatch = FipsBunkerDoor.dispatch
        signerPub = try LightEvent.pubkeyHex(from: signer)
        clientPub = try LightEvent.pubkeyHex(from: client)
        let paired = clientPub
        FipsBunkerDoor.isHosted = { _ in true }
        FipsBunkerDoor.isPaired = { _, c in c == paired }
        FipsBunkerDoor.dispatch = { _, _ in }
    }

    override func tearDown() {
        FipsBunkerDoor.isHosted = savedHosted
        FipsBunkerDoor.isPaired = savedPaired
        FipsBunkerDoor.dispatch = savedDispatch
        FipsBunkerDoor.now = { Date() }
        door.stop()
        super.tearDown()
    }

    // MARK: Steps

    private func wait(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<250 {
            if done() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out: \(what)")
    }

    private func write(_ msg: [Any], on id: UInt64) throws {
        door.receiveParked(try JSONSerialization.data(withJSONObject: msg), on: id)
    }

    /// Lets the door finish what it is on: anything it sends with an EOSE or
    /// an OK is out by then, so "nothing came" is a real answer.
    private func settle() { _ = door.port }

    /// Opens a connection and asks for the client's replies, as
    /// `fetchSignReply` in Nostr Vault does.
    private func subscribe() async throws -> (id: UInt64, link: Link) {
        let link = Link()
        let id = try XCTUnwrap(door.attachParked(link))
        try write(["REQ", "r", ["kinds": [24133], "authors": [signerPub], "#p": [clientPub]]], on: id)
        try await wait("EOSE") { link.count("EOSE") == 1 }
        settle()
        return (id, link)
    }

    private func request(by key: Data, _ content: String) throws -> [String: Any] {
        try LightEvent.sign(privateKey: key, kind: 24133, content: content, tags: [["p", signerPub]]).toDict()
    }

    private func sendRequest(_ ev: [String: Any], on c: (id: UInt64, link: Link)) async throws {
        let before = c.link.count("OK")
        try write(["EVENT", ev], on: c.id)
        try await wait("OK") { c.link.count("OK") == before + 1 }
        settle()
    }

    /// The door takes the client's request, the connection drops, and only
    /// then the signer answers. Returns the held reply's id.
    private func dropMidSign() async throws -> String {
        let first = try await subscribe()
        try await sendRequest(try request(by: client, "sign"), on: first)
        door.detachParked(first.id)
        let reply = try LightEvent.sign(privateKey: signer, kind: 24133, content: "signed", tags: [["p", clientPub]]).toDict()
        _ = await door.deliver(reply)
        XCTAssertEqual(first.link.eventIds, [], "the dropped connection got the reply")
        return try XCTUnwrap(reply["id"] as? String)
    }

    // MARK: Tests

    func testAResubscribeAloneNeverGetsTheHeldReply() async throws {
        _ = try await dropMidSign()
        let again = try await subscribe()
        // Nothing beyond the EOSE any REQ gets: not even a hint that the
        // door holds something for this client.
        XCTAssertEqual(again.link.eventIds, [])
        XCTAssertEqual(again.link.count("EOSE"), 1)
        XCTAssertEqual(again.link.count("NOTICE") + again.link.count("CLOSED") + again.link.count("AUTH"), 0)
    }

    func testOneSignedRequestAfterAReconnectFreesTheHeldReplyOnce() async throws {
        let held = try await dropMidSign()
        let again = try await subscribe()
        try await sendRequest(try request(by: client, "ping"), on: again)
        try await wait("held reply") { !again.link.eventIds.isEmpty }
        try await sendRequest(try request(by: client, "ping 2"), on: again)
        XCTAssertEqual(again.link.eventIds, [held])
    }

    func testAStrangerCannotTakeOrUseUpTheHeldReply() async throws {
        let held = try await dropMidSign()
        let stranger = try await subscribe()
        // Proves its own key while asking for the client's replies.
        let own = Data((0..<32).map { _ in UInt8.random(in: 1...255) })
        try await sendRequest(try request(by: own, "x"), on: stranger)
        // Claims the client's key without its signature.
        var forged = try request(by: client, "ping")
        forged["sig"] = String(repeating: "00", count: 64)
        try await sendRequest(forged, on: stranger)
        XCTAssertEqual(stranger.link.eventIds, [])

        let again = try await subscribe()
        try await sendRequest(try request(by: client, "ping"), on: again)
        try await wait("held reply") { !again.link.eventIds.isEmpty }
        XCTAssertEqual(again.link.eventIds, [held])
        XCTAssertEqual(stranger.link.eventIds, [])
    }

    func testTheOldRequestSentAgainFreesNothing() async throws {
        // Someone who saw the first request on the wire replays it.
        let first = try await subscribe()
        let ev = try request(by: client, "sign")
        try await sendRequest(ev, on: first)
        door.detachParked(first.id)
        _ = await door.deliver(try LightEvent.sign(privateKey: signer, kind: 24133, content: "signed", tags: [["p", clientPub]]).toDict())
        let replay = try await subscribe()
        try await sendRequest(ev, on: replay)
        XCTAssertEqual(replay.link.eventIds, [])
    }

    // MARK: The link dies as the answer goes out

    private func answer(_ content: String, to pub: String? = nil) throws -> [String: Any] {
        try LightEvent.sign(privateKey: signer, kind: 24133, content: content, tags: [["p", pub ?? clientPub]]).toDict()
    }

    private func id(_ ev: [String: Any]) throws -> String { try XCTUnwrap(ev["id"] as? String) }

    /// The client asks, then its link dies without the door hearing of it,
    /// and the signer's answer goes out on it. Returns the lost answer's id
    /// and the request.
    private func dieAsTheAnswerGoesOut() async throws -> (answer: String, request: [String: Any]) {
        let first = try await subscribe()
        let asked = try request(by: client, "sign")
        try await sendRequest(asked, on: first)
        first.link.die()
        let reply = try answer("signed")
        _ = await door.deliver(reply)
        XCTAssertEqual(first.link.eventIds, [], "the dead link got the answer")
        return (try id(reply), asked)
    }

    func testAnAnswerSentIntoADeadLinkReachesTheNextProvenConnection() async throws {
        let lock = NSLock()
        var signed: [String] = []
        FipsBunkerDoor.dispatch = { ev, _ in lock.withLock { signed.append(ev["content"] as? String ?? "") } }
        let lost = try await dieAsTheAnswerGoesOut()
        let again = try await subscribe()
        XCTAssertEqual(again.link.eventIds, [], "a REQ alone got the answer")
        try await sendRequest(try request(by: client, "ping"), on: again)
        try await wait("the answer again") { !again.link.eventIds.isEmpty }
        // The same signed answer, not a second signature.
        XCTAssertEqual(again.link.eventIds, [lost.answer])
        try await wait("the ping at the signer") { lock.withLock { signed.count } == 2 }
        XCTAssertEqual(lock.withLock { signed }, ["sign", "ping"])
    }

    func testAConnectionNeverGetsTheSameAnswerTwice() async throws {
        let c = try await subscribe()
        try await sendRequest(try request(by: client, "sign"), on: c)
        let reply = try answer("signed")
        _ = await door.deliver(reply)
        try await sendRequest(try request(by: client, "ping"), on: c)
        try write(["CLOSE", "r"], on: c.id)
        try write(["REQ", "r2", ["kinds": [24133], "#p": [clientPub]]], on: c.id)
        try await wait("EOSE") { c.link.count("EOSE") == 2 }
        settle()
        XCTAssertEqual(c.link.eventIds, [try id(reply)])
    }

    func testAnAnswerThatWasSentStaysClosedToEveryoneElse() async throws {
        let lost = try await dieAsTheAnswerGoesOut()
        let stranger = try await subscribe()
        let own = Data((0..<32).map { _ in UInt8.random(in: 1...255) })
        try await sendRequest(try request(by: own, "x"), on: stranger)
        var forged = try request(by: client, "ping")
        forged["sig"] = String(repeating: "00", count: 64)
        try await sendRequest(forged, on: stranger)
        try await sendRequest(lost.request, on: stranger)
        XCTAssertEqual(stranger.link.eventIds, [])

        let again = try await subscribe()
        try await sendRequest(try request(by: client, "ping"), on: again)
        try await wait("the answer again") { !again.link.eventIds.isEmpty }
        XCTAssertEqual(again.link.eventIds, [lost.answer])
        XCTAssertEqual(stranger.link.eventIds, [])
    }

    func testAnswersAlreadySentNeverPushOutOneNobodyGot() async throws {
        let waiting = try await dropMidSign()
        // Another client takes more answers than the door holds.
        let other = Data((0..<32).map { _ in UInt8.random(in: 1...255) })
        let otherPub = try LightEvent.pubkeyHex(from: other)
        func open() async throws -> (id: UInt64, link: Link) {
            let link = Link()
            let id = try XCTUnwrap(door.attachParked(link))
            try write(["REQ", "o", ["#p": [otherPub]]], on: id)
            try await sendRequest(try request(by: other, "\(id)"), on: (id, link))
            return (id, link)
        }
        let busy = try await open()
        var ids: [String] = []
        for i in 0..<(FipsBunkerDoor.maxBuffered + 6) {
            let a = try answer("a\(i)", to: otherPub)
            ids.append(try id(a))
            _ = await door.deliver(a)
        }
        XCTAssertEqual(busy.link.eventIds, ids)

        let again = try await subscribe()
        try await sendRequest(try request(by: client, "ping"), on: again)
        XCTAssertEqual(again.link.eventIds, [waiting])
        // The count limit covers both kinds: the newest sent ones are kept.
        let otherAgain = try await open()
        XCTAssertEqual(otherAgain.link.eventIds, Array(ids.suffix(FipsBunkerDoor.maxBuffered - 1)))
    }

    func testAnAnswerThatWasSentIsKeptNoLongerThanAnyOther() async throws {
        let lost = try await dieAsTheAnswerGoesOut()
        FipsBunkerDoor.now = { Date().addingTimeInterval(FipsBunkerDoor.bufferTTL - 5) }
        let inTime = try await subscribe()
        try await sendRequest(try request(by: client, "ping"), on: inTime)
        XCTAssertEqual(inTime.link.eventIds, [lost.answer])
        // Sending it again doesn't start its time over.
        FipsBunkerDoor.now = { Date().addingTimeInterval(FipsBunkerDoor.bufferTTL + 5) }
        let late = try await subscribe()
        try await sendRequest(try request(by: client, "ping 2"), on: late)
        XCTAssertEqual(late.link.eventIds, [])
    }

    /// The websocket door itself, behind a proxy that dies the way a mesh
    /// path does: the door's own socket stays open, so its send "works".
    func testTheWebSocketDoorSendsAgainWhatADeadPathSwallowed() async throws {
        let port = try await door.start()
        let proxy = try await DeadEndProxy(to: port)
        defer { proxy.stop() }
        let first = try await Client(port: proxy.port, author: signerPub, client: clientPub)
        defer { first.ws.cancel(with: .goingAway, reason: nil) }
        try await first.ask(try request(by: client, "sign"))
        proxy.die()
        let reply = try answer("signed")
        let took = await door.deliver(reply)
        XCTAssertTrue(took)
        try await wait("the answer in the dead path") { proxy.swallowed > 0 }

        let again = try await Client(port: port, author: signerPub, client: clientPub)
        defer { again.ws.cancel(with: .goingAway, reason: nil) }
        try await again.ask(try request(by: client, "ping"))
        try await wait("the answer again") { !again.eventIds.isEmpty }
        XCTAssertEqual(again.eventIds, [try id(reply)])
        XCTAssertEqual(first.eventIds, [])
    }

    /// A NIP-46 client's websocket: reads all the time, keeps what came.
    private final class Client: @unchecked Sendable {
        let ws: URLSessionWebSocketTask
        private let lock = NSLock()
        private var got: [[Any]] = []

        init(port: UInt16, author: String, client: String) async throws {
            ws = URLSession.shared.webSocketTask(with: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)")))
            ws.resume()
            read()
            try await send(["REQ", "r", ["kinds": [24133], "authors": [author], "#p": [client]]])
            try await wait(for: "EOSE")
        }

        var eventIds: [String] {
            lock.withLock { got.compactMap { $0.first as? String == "EVENT" ? ($0.last as? [String: Any])?["id"] as? String : nil } }
        }

        func ask(_ ev: [String: Any]) async throws {
            try await send(["EVENT", ev])
            try await wait(for: "OK")
        }

        private func send(_ msg: [Any]) async throws {
            try await ws.send(.string(String(decoding: try JSONSerialization.data(withJSONObject: msg), as: UTF8.self)))
        }

        private func wait(for verb: String) async throws {
            for _ in 0..<250 {
                if lock.withLock({ got.contains { $0.first as? String == verb } }) { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTFail("timed out: \(verb)")
        }

        private func read() {
            ws.receive { [weak self] r in
                guard let self, case .success(let m) = r else { return }
                if case .string(let s) = m, let a = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [Any] {
                    self.lock.withLock { self.got.append(a) }
                }
                self.read()
            }
        }
    }

    /// Loopback TCP to the door for one client. After `die` it still takes
    /// the door's bytes but passes none on, and closes neither side.
    private final class DeadEndProxy: @unchecked Sendable {
        private let queue = DispatchQueue(label: "dead-end-proxy")
        private let listener: NWListener
        private var open: [NWConnection] = []
        private var dead = false
        private var eaten = 0
        private(set) var port: UInt16 = 0

        init(to door: UInt16) async throws {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: params)
            let target = try XCTUnwrap(NWEndpoint.Port(rawValue: door))
            listener.newConnectionHandler = { [weak self] client in
                guard let self else { return }
                let up = NWConnection(host: "127.0.0.1", port: target, using: .tcp)
                self.open += [client, up]
                client.start(queue: self.queue)
                up.start(queue: self.queue)
                self.pump(client, up, fromDoor: false)
                self.pump(up, client, fromDoor: true)
            }
            listener.start(queue: queue)
            for _ in 0..<250 {
                if let p = listener.port?.rawValue, p != 0 { port = p; return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTFail("no proxy port")
        }

        var swallowed: Int { queue.sync { eaten } }
        func die() { queue.sync { dead = true } }
        func stop() { queue.sync { listener.cancel(); open.forEach { $0.cancel() } } }

        private func pump(_ from: NWConnection, _ to: NWConnection, fromDoor: Bool) {
            from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
                guard let self else { return }
                if let data {
                    if !self.dead { to.send(content: data, completion: .contentProcessed { _ in }) }
                    else if fromDoor { self.eaten += data.count }
                }
                if !done, error == nil { self.pump(from, to, fromDoor: fromDoor) }
            }
        }
    }
}
