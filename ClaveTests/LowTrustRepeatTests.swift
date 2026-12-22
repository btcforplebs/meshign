import XCTest
@testable import Clave

/// A client that gets no answer asks again with a new request id for the same
/// event (Nostr Vault does, for up to 5 minutes). At Low Trust that must stay
/// one approval, and one tap must answer every ask that is still waiting.
@MainActor
final class LowTrustRepeatTests: XCTestCase {

    private final class Box: @unchecked Sendable { var events: [[String: Any]] = [] }

    private var signerPriv = Data()
    private var signer = ""
    private var clientPriv = Data()
    private var box = Box()
    private let dedupeKey = "test.lowTrustRepeat.processedEventIDs"

    override func setUp() async throws {
        try await super.setUp()
        SharedStorage._setProcessedEventIDsKeyForTesting(dedupeKey)
        wipe()
        signerPriv = Self.randomKey()
        signer = try LightEvent.pubkeyHex(from: signerPriv)
        clientPriv = Self.randomKey()
        try pair(clientPriv)
        try SharedKeychain.saveNsec(Bech32.encode(hrp: "nsec", data: signerPriv), for: signer)
        box = Box()
        let box = box
        FipsResponseRoute.setDeliver { e in box.events.append(e); return true }
    }

    override func tearDown() async throws {
        FipsResponseRoute.setDeliver(nil)
        SharedKeychain.deleteNsec(for: signer)
        wipe()
        SharedStorage._resetProcessedEventIDsKeyForTesting()
        try await super.tearDown()
    }

    private func wipe() {
        SharedStorage._removeLockForTesting()
        for k in [SharedConstants.connectedClientsKey, SharedConstants.clientPermissionsKey,
                  SharedConstants.activityLogKey, SharedConstants.pendingRequestsKey, dedupeKey] {
            SharedConstants.sharedDefaults.removeObject(forKey: k)
        }
    }

    private static func randomKey() -> Data {
        var b = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, 32, &b)
        return Data(b)
    }

    private func pair(_ priv: Data) throws {
        SharedStorage.saveClientPermissions(ClientPermissions(
            pubkey: try LightEvent.pubkeyHex(from: priv), trustLevel: .low, kindOverrides: [:],
            methodPermissions: [], name: "Vault", url: nil, imageURL: nil,
            connectedAt: 1, lastSeen: 1, requestCount: 0, signerPubkeyHex: signer))
    }

    private let note = #"{"kind":1,"content":"hello","tags":[["t","a"]],"created_at":1714078911}"#

    @discardableResult
    private func ask(_ id: String, _ event: String, from priv: Data? = nil) async throws -> LightSigner.RequestResult {
        let priv = priv ?? clientPriv
        let body = try JSONSerialization.data(withJSONObject: ["id": id, "method": "sign_event", "params": [event]])
        let ct = try LightCrypto.encrypt(privateKey: priv, publicKey: Data(hexString: signer)!,
                                         plaintext: String(data: body, encoding: .utf8)!)
        let req = try LightEvent.sign(privateKey: priv, kind: 24133, content: ct, tags: [["p", signer]]).toDict()
        return try await LightSigner.handleRequest(privateKey: signerPriv, requestEvent: req,
                                                   responseRelayUrl: FipsResponseRoute.doorURL)
    }

    /// Every answer sent so far, by request id.
    private func answers() throws -> [(id: String, result: String, error: String?)] {
        try box.events.map { ev in
            let plain = try LightCrypto.decrypt(privateKey: clientPriv, publicKey: Data(hexString: signer)!,
                                                payload: try XCTUnwrap(ev["content"] as? String))
            let j = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any])
            return (try XCTUnwrap(j["id"] as? String), j["result"] as? String ?? "", j["error"] as? String)
        }
    }

    // MARK: - Stacking

    func testSameEventAskedAgainStaysOneApproval() async throws {
        for id in ["try-1", "try-2", "try-3", "try-4"] {
            let r = try await ask(id, note)
            XCTAssertEqual(r.status, "pending")
        }
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 1, "one post, one approval")
        XCTAssertEqual(SharedStorage.getActivityLog().filter { $0.status == "pending" }.count, 1)
        XCTAssertTrue(box.events.isEmpty, "nothing is signed or answered before the tap")
    }

    // MARK: - One tap answers every ask

    func testOneApprovalAnswersEveryAskWithOneSignedEvent() async throws {
        try await ask("try-1", note)
        // The alert may still hold the row as it was on the first ask.
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        try await ask("try-2", note)
        try await ask("try-3", note)

        let outcome = await AppState.performApprove(shown)
        XCTAssertEqual(outcome, .signed)

        let sent = try answers()
        XCTAssertEqual(Set(sent.map(\.id)), ["try-1", "try-2", "try-3"], "the ask still waiting gets its answer")
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(Set(sent.map(\.result)).count, 1, "one signature, sent to each ask")
        XCTAssertTrue(sent.allSatisfy { $0.error == nil })
        let event = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(sent[0].result.utf8)) as? [String: Any])
        XCTAssertTrue(LightEvent.verify(event: event))
        XCTAssertEqual(event["content"] as? String, "hello")
        XCTAssertEqual(event["pubkey"] as? String, signer)

        XCTAssertTrue(SharedStorage.getPendingRequests().isEmpty)
        XCTAssertEqual(SharedStorage.getActivityLog().map(\.status), ["signed"], "one tap, one entry")
    }

    /// An ask with no created_at is signed as of now. Signing it once per ask
    /// would make a new post each time.
    func testEventWithoutADateIsStillSignedOnce() async throws {
        let undated = #"{"kind":1,"content":"hello","tags":[]}"#
        try await ask("try-1", undated)
        try await ask("try-2", undated)
        _ = await AppState.performApprove(try XCTUnwrap(SharedStorage.getPendingRequests().first))
        let sent = try answers()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(Set(sent.map(\.result)).count, 1)
    }

    /// The client asks once more while the approval's answer is on its way.
    func testAskArrivingDuringTheApprovalIsAnsweredToo() async throws {
        try await ask("try-1", note)
        let row = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        let box = box
        let again: @MainActor () async -> Void = { _ = try? await self.ask("try-2", self.note) }
        FipsResponseRoute.setDeliver { e in
            box.events.append(e)
            if box.events.count == 1 { await again() }
            return true
        }
        let outcome = await AppState.performApprove(row)
        XCTAssertEqual(outcome, .signed)
        XCTAssertEqual(try answers().map(\.id), ["try-1", "try-2"])
        XCTAssertTrue(SharedStorage.getPendingRequests().isEmpty)
    }

    func testAnswerThatCannotBeSentKeepsEveryAsk() async throws {
        try await ask("try-1", note)
        try await ask("try-2", note)
        FipsResponseRoute.setDeliver { _ in false }
        let outcome = await AppState.performApprove(try XCTUnwrap(SharedStorage.getPendingRequests().first))
        guard case .failedKeepingPending = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(SharedStorage.getPendingRequests().first?.asks.count, 2, "Approve can be tried again for both")
    }

    // MARK: - Deny and expiry

    func testDenyRefusesEveryAskAndSignsNothing() async throws {
        try await ask("try-1", note)
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        try await ask("try-2", note)

        await AppState.handlePendingApprovalAction(requestId: shown.id, actionId: PendingApprovalCategory.denyActionId)

        let sent = try answers()
        XCTAssertEqual(Set(sent.map(\.id)), ["try-1", "try-2"])
        XCTAssertTrue(sent.allSatisfy { $0.error == "user rejected" && $0.result.isEmpty })
        XCTAssertTrue(SharedStorage.getPendingRequests().isEmpty)
        XCTAssertEqual(SharedStorage.getActivityLog().map(\.status), ["blocked"])
    }

    func testAskAfterADenyNeedsItsOwnTap() async throws {
        try await ask("try-1", note)
        AppState.performDeny(try XCTUnwrap(SharedStorage.getPendingRequests().first))
        let r = try await ask("try-2", note)
        XCTAssertEqual(r.status, "pending")
        XCTAssertEqual(SharedStorage.getPendingRequests().first?.asks.count, 1)
        XCTAssertTrue(box.events.isEmpty)
    }

    func testAskAfterAnApprovalNeedsItsOwnTap() async throws {
        try await ask("try-1", note)
        _ = await AppState.performApprove(try XCTUnwrap(SharedStorage.getPendingRequests().first))
        let r = try await ask("try-2", note)
        XCTAssertEqual(r.status, "pending", "an approval covers the asks before it, nothing later")
        XCTAssertEqual(try answers().map(\.id), ["try-1"])
    }

    private func age(by seconds: Double) throws {
        var row = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        SharedStorage.removePendingRequest(id: row.id)
        row.timestamp -= seconds
        SharedStorage.queuePendingRequest(row)
    }

    func testExpiryDropsEveryAskAndAnExpiredRowIsNotRevived() async throws {
        try await ask("try-1", note)
        try await ask("try-2", note)
        let old = try XCTUnwrap(SharedStorage.getPendingRequests().first?.id)
        try age(by: PendingRequest.ttlSeconds + 1)

        try await ask("try-3", note)
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 2, "an expired row takes no new ask")
        AppState().purgeStalePendingRequests()

        let left = SharedStorage.getPendingRequests()
        XCTAssertEqual(left.count, 1)
        XCTAssertNotEqual(left.first?.id, old)
        XCTAssertEqual(left.first?.asks.count, 1, "the expired asks went with their row")
        XCTAssertEqual(SharedStorage.getActivityLog().filter { $0.status == "expired" }.count, 1)
        XCTAssertTrue(box.events.isEmpty)
    }

    func testANewerAskKeepsTheRowWaiting() async throws {
        try await ask("try-1", note)
        try age(by: 200)
        try await ask("try-2", note)
        let row = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        XCTAssertEqual(row.asks.count, 2)
        XCTAssertLessThan(Date().timeIntervalSince1970 - row.timestamp, 60, "5 minutes from the newest ask")
    }

    // MARK: - What never merges

    func testAnyDifferenceInTheEventGetsItsOwnApproval() async throws {
        let others = [
            #"{"kind":7,"content":"hello","tags":[["t","a"]],"created_at":1714078911}"#,
            #"{"kind":1,"content":"hello!","tags":[["t","a"]],"created_at":1714078911}"#,
            #"{"kind":1,"content":"hello","tags":[["t","b"]],"created_at":1714078911}"#,
            #"{"kind":1,"content":"hello","tags":[["t","a"]],"created_at":1714078912}"#,
        ]
        try await ask("a", note)
        for (i, e) in others.enumerated() { try await ask("b\(i)", e) }
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 5)

        _ = await AppState.performApprove(try XCTUnwrap(SharedStorage.getPendingRequests().first))
        XCTAssertEqual(try answers().map(\.id), ["a"], "only the approved event is signed")
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 4)
    }

    func testAnotherClientGetsItsOwnApproval() async throws {
        let other = Self.randomKey()
        try pair(other)
        try await ask("a", note)
        try await ask("b", note, from: other)
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 2)
        _ = await AppState.performApprove(try XCTUnwrap(SharedStorage.getPendingRequests().first))
        XCTAssertEqual(box.events.count, 1)
        XCTAssertEqual(SharedStorage.getPendingRequests().map(\.clientPubkey), [try LightEvent.pubkeyHex(from: other)])
    }

    func testOtherAccountsAndMethodsNeverMerge() {
        func row(_ id: String, method: String = "sign_event", signer: String = "s", hash: String? = "h") -> PendingRequest {
            PendingRequest(id: id, requestEventJSON: id, method: method, eventKind: 1, clientPubkey: "c", timestamp: 1000,
                           responseRelayUrl: nil, signerPubkeyHex: signer, eventTextHash: hash)
        }
        XCTAssertTrue(row("1").isAskedAgain(by: row("2")))
        XCTAssertFalse(row("1").isAskedAgain(by: row("2", signer: "t")))
        XCTAssertFalse(row("1").isAskedAgain(by: row("2", hash: "i")))
        XCTAssertFalse(row("1", method: "nip44_decrypt", hash: nil).isAskedAgain(by: row("2", method: "nip44_decrypt", hash: nil)),
                       "no event text, no merge")
    }

    // MARK: - Storage

    func testRepeatsAreCappedAndSurviveStorage() throws {
        func row(_ n: Int) -> PendingRequest {
            PendingRequest(id: "r\(n)", requestEventJSON: "e\(n)", method: "sign_event", eventKind: 1, clientPubkey: "c",
                           timestamp: 1000 + Double(n), responseRelayUrl: "u\(n)", signerPubkeyHex: "s", eventTextHash: "h")
        }
        for n in 0..<20 { XCTAssertEqual(SharedStorage.queuePendingRequest(row(n)), "r0") }
        let stored = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        XCTAssertEqual(stored.asks.count, PendingRequest.maxRepeats + 1)
        XCTAssertEqual(stored.asks.prefix(2).map(\.requestEventJSON), ["e19", "e18"], "newest first")
        XCTAssertEqual(stored.asks[1].responseRelayUrl, "u18")
    }
}
