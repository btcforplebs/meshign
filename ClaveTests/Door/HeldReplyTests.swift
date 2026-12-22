import XCTest
@testable import Clave

/// Issue 33, point 2: the socket drops while a request is being signed, so
/// the door holds the reply. These pin who gets it afterwards. A REQ says
/// only which client someone asks about, so it can't free a held reply: the
/// client has to send one signed request (a `ping` will do) on its new
/// connection. Nostr Vault only re-subscribes today, which is why it never
/// gets the reply.
final class HeldReplyTests: XCTestCase {
    private final class Link: DoorLink, @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [[Any]] = []
        func send(_ text: Data) {
            let a = (try? JSONSerialization.jsonObject(with: text)) as? [Any] ?? []
            lock.withLock { sent.append(a) }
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
}
