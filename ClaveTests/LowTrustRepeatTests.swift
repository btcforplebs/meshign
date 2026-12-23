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
                       "no hash (a row from an older build), no merge")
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

    /// Each ask is far bigger than a normal one, so the count cap never bites.
    func testARowStaysUnderItsByteCapAndKeepsTheNewestAsk() throws {
        func row(_ n: Int, bytes: Int) -> PendingRequest {
            PendingRequest(id: "r\(n)", requestEventJSON: "\(n)".padding(toLength: bytes, withPad: "x", startingAt: 0),
                           method: "sign_event", eventKind: 1, clientPubkey: "c", timestamp: 1000 + Double(n),
                           responseRelayUrl: "u\(n)", signerPubkeyHex: "s", eventTextHash: "h")
        }
        for n in 1...5 { SharedStorage.queuePendingRequest(row(n, bytes: 300_000)) }
        var stored = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        XCTAssertLessThanOrEqual(stored.asks.reduce(0) { $0 + $1.requestEventJSON.utf8.count }, 1_048_576)
        XCTAssertEqual(stored.asks.map(\.responseRelayUrl), ["u5", "u4", "u3"], "the oldest asks go first")

        SharedStorage.queuePendingRequest(row(6, bytes: 1_100_000))
        stored = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        XCTAssertEqual(stored.asks.map(\.responseRelayUrl), ["u6"], "the newest ask is never dropped")
    }

    func testTenEarlierNormalAsksFitTheByteCap() throws {
        for n in 0..<11 {
            SharedStorage.queuePendingRequest(PendingRequest(
                id: "r\(n)", requestEventJSON: String(repeating: "x", count: 92_000), method: "sign_event", eventKind: 1,
                clientPubkey: "c", timestamp: 1000 + Double(n), responseRelayUrl: nil, signerPubkeyHex: "s", eventTextHash: "h"))
        }
        XCTAssertEqual(SharedStorage.getPendingRequests().first?.asks.count, 11)
    }

    // MARK: - Approve on a stale screen signs nothing

    /// Approves a row the screen still shows and checks nothing came of it.
    private func approveStale(_ shown: PendingRequest, line: UInt = #line) async {
        let sent = box.events.count
        let log = SharedStorage.getActivityLog().map(\.id)
        let outcome = await AppState.performApprove(shown)
        XCTAssertEqual("\(outcome)", "noLongerWaiting", line: line)
        XCTAssertEqual(box.events.count, sent, "nothing is signed or sent", line: line)
        XCTAssertEqual(SharedStorage.getActivityLog().map(\.id), log, line: line)
    }

    func testStaleApproveAfterAnApprovalSignsNothing() async throws {
        try await ask("try-1", note)
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        let first = await AppState.performApprove(shown)
        XCTAssertEqual(first, .signed)
        await approveStale(shown)
    }

    func testStaleApproveAfterADenySignsNothing() async throws {
        try await ask("try-1", note)
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        await AppState.handlePendingApprovalAction(requestId: shown.id, actionId: PendingApprovalCategory.denyActionId)
        await approveStale(shown)
    }

    func testStaleApproveAfterExpirySignsNothing() async throws {
        try await ask("try-1", note)
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        try age(by: PendingRequest.ttlSeconds + 1)
        AppState().purgeStalePendingRequests()
        XCTAssertTrue(SharedStorage.getPendingRequests().isEmpty)
        await approveStale(shown)
    }

    func testStaleApproveOfAnExpiredRowStillOnDiskSignsNothing() async throws {
        try await ask("try-1", note)
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        try age(by: PendingRequest.ttlSeconds + 1)
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 1, "not purged yet")
        await approveStale(shown)
    }

    func testSecondApproveWhileTheFirstIsBeingSentSignsNothing() async throws {
        try await ask("try-1", note)
        let row = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        let box = box
        let again: @MainActor () async -> Void = { _ = await AppState.performApprove(row) }
        FipsResponseRoute.setDeliver { e in
            box.events.append(e)
            if box.events.count == 1 { await again() }
            return true
        }
        let outcome = await AppState.performApprove(row)
        XCTAssertEqual(outcome, .signed)
        XCTAssertEqual(box.events.count, 1)
        XCTAssertEqual(SharedStorage.getActivityLog().map(\.status), ["signed"])
    }

    func testStaleApproveLeavesTheOtherRequestsAlone() async throws {
        try await ask("a", note)
        try await ask("b", #"{"kind":1,"content":"other","tags":[],"created_at":1714078911}"#)
        let app = AppState()
        app.refreshPendingRequests()
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        AppState.performDeny(shown)
        _ = await app.approvePendingRequest(shown)
        XCTAssertTrue(box.events.isEmpty)
        XCTAssertEqual(app.pendingRequests.count, 1, "the stale row leaves the list")
        XCTAssertEqual(app.chainPosition, 1, "a tap that did nothing isn't counted")
    }

    func testStaleApproveSavesNoAlwaysAllow() async throws {
        try await ask("try-1", note)
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        var saved = 0
        AppState.performDeny(shown)
        _ = await AppState().approvePendingRequest(shown) { saved += 1 }
        XCTAssertEqual(saved, 0)

        try await ask("try-2", note)
        let waiting = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        let outcome = await AppState().approvePendingRequest(waiting) { saved += 1 }
        XCTAssertEqual(outcome, .signed)
        XCTAssertEqual(saved, 1)
    }

    // MARK: - Deny on a stale screen does nothing

    /// Denies a row the screen still shows and checks nothing came of it.
    private func denyStale(_ shown: PendingRequest, line: UInt = #line) async throws {
        let sent = box.events.count
        let log = SharedStorage.getActivityLog().map(\.id)
        let denied: Any = AppState().denyPendingRequest(shown)
        // The rejection is sent after the call returns.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual("\(denied)", "false", line: line)
        XCTAssertEqual(box.events.count, sent, "no rejection is sent", line: line)
        XCTAssertEqual(SharedStorage.getActivityLog().map(\.id), log, "nothing is logged", line: line)
    }

    func testStaleDenyAfterAnApprovalDoesNothing() async throws {
        try await ask("try-1", note)
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        _ = await AppState.performApprove(shown)
        try await denyStale(shown)
        XCTAssertEqual(SharedStorage.getActivityLog().map(\.status), ["signed"])
    }

    func testStaleDenyAfterADenyDoesNothing() async throws {
        try await ask("try-1", note)
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        await AppState.handlePendingApprovalAction(requestId: shown.id, actionId: PendingApprovalCategory.denyActionId)
        try await denyStale(shown)
    }

    func testStaleDenyAfterExpiryDoesNothing() async throws {
        try await ask("try-1", note)
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        try age(by: PendingRequest.ttlSeconds + 1)
        // Still on disk, from the screen and from the notification.
        try await denyStale(shown)
        await AppState.handlePendingApprovalAction(requestId: shown.id, actionId: PendingApprovalCategory.denyActionId)
        XCTAssertTrue(box.events.isEmpty)
        // Purged.
        AppState().purgeStalePendingRequests()
        try await denyStale(shown)
        XCTAssertEqual(SharedStorage.getActivityLog().map(\.status), ["expired"])
    }

    func testStaleDenyAfterARetryWasSignedDoesNothing() async throws {
        try await ask("try-1", note)
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        try setTrust(.full)
        try await ask("try-2", note)
        try await denyStale(shown)
        XCTAssertEqual(SharedStorage.getActivityLog().map(\.status), ["signed"])
    }

    func testDenyWhileTheApprovalIsBeingSentDoesNothing() async throws {
        try await ask("try-1", note)
        let row = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        let box = box
        let deny: @MainActor () async -> Void = { AppState().denyPendingRequest(row) }
        FipsResponseRoute.setDeliver { e in
            box.events.append(e)
            if box.events.count == 1 { await deny() }
            return true
        }
        let outcome = await AppState.performApprove(row)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(outcome, .signed)
        XCTAssertEqual(box.events.count, 1)
        XCTAssertEqual(SharedStorage.getActivityLog().map(\.status), ["signed"])
    }

    func testDenyInTheAppRefusesEveryAsk() async throws {
        try await ask("try-1", note)
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        try await ask("try-2", note)
        let denied: Any = AppState().denyPendingRequest(shown)
        XCTAssertNotEqual("\(denied)", "false")
        try await Task.sleep(nanoseconds: 300_000_000)
        let sent = try answers()
        XCTAssertEqual(Set(sent.map(\.id)), ["try-1", "try-2"])
        XCTAssertTrue(sent.allSatisfy { $0.error == "user rejected" })
        XCTAssertEqual(SharedStorage.getActivityLog().map(\.status), ["blocked"])
    }

    // MARK: - Signed and pending never both show (issue 33, point 8)

    private func setTrust(_ level: TrustLevel) throws {
        var perms = try XCTUnwrap(SharedStorage.getClientPermissions(
            signer: signer, client: try LightEvent.pubkeyHex(from: clientPriv)))
        perms.trustLevel = level
        SharedStorage.saveClientPermissions(perms)
    }

    func testApproveThatWorksOnTheSecondTryLeavesNoPendingEntry() async throws {
        try await ask("try-1", note)
        try await ask("try-2", note)
        let box = box
        FipsResponseRoute.setDeliver { _ in false }
        _ = await AppState.performApprove(try XCTUnwrap(SharedStorage.getPendingRequests().first))
        XCTAssertFalse(SharedStorage.getActivityLog().contains { $0.status == "signed" })
        FipsResponseRoute.setDeliver { e in box.events.append(e); return true }
        _ = await AppState.performApprove(try XCTUnwrap(SharedStorage.getPendingRequests().first))
        XCTAssertEqual(SharedStorage.getActivityLog().filter { $0.status == "signed" }.count, 1)
        XCTAssertFalse(SharedStorage.getActivityLog().contains { $0.status == "pending" })
        XCTAssertTrue(SharedStorage.getPendingRequests().isEmpty)
    }

    /// Trust goes up while a request waits, and the client asks again: the
    /// retry is signed at once, so the approval is no longer needed.
    func testARetrySignedAfterTrustWentUpEndsTheWaitingApproval() async throws {
        try await ask("try-1", note)
        try await ask("try-2", note)
        try setTrust(.full)
        let r = try await ask("try-3", note)
        XCTAssertEqual(r.status, "signed")

        XCTAssertTrue(SharedStorage.getPendingRequests().isEmpty)
        XCTAssertEqual(SharedStorage.getActivityLog().map(\.status), ["signed"])
        let sent = try answers()
        XCTAssertEqual(Set(sent.map(\.id)), ["try-1", "try-2", "try-3"])
        XCTAssertEqual(Set(sent.map(\.result)).count, 1, "one signature for all three")
    }

    func testAnotherEventSignedAfterTrustWentUpLeavesTheApprovalWaiting() async throws {
        try await ask("a", note)
        try setTrust(.full)
        try await ask("b", #"{"kind":1,"content":"other","tags":[],"created_at":1714078911}"#)
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 1)
        XCTAssertEqual(try answers().map(\.id), ["b"])
    }

    func testARetryThatCannotBeSentLeavesTheApprovalWaiting() async throws {
        try await ask("try-1", note)
        try setTrust(.full)
        FipsResponseRoute.setDeliver { _ in false }
        try await ask("try-2", note)
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 1)
    }
}
