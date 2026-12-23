import XCTest
@testable import Clave

/// An app whose decrypt gets no answer asks again for the same text with a new
/// request id (Nostr Vault does, for its saved drafts). That must stay one
/// prompt, and one tap must answer every ask still waiting, the newest included.
@MainActor
final class DecryptRepeatTests: XCTestCase {

    private final class Box: @unchecked Sendable { var events: [[String: Any]] = [] }

    private var signerPriv = Data()
    private var signer = ""
    private var clientPriv = Data()
    private var client = ""
    private var box = Box()
    private let dedupeKey = "test.decryptRepeat.processedEventIDs"
    private let secret = "a private draft"

    override func setUp() async throws {
        try await super.setUp()
        SharedStorage._setProcessedEventIDsKeyForTesting(dedupeKey)
        wipe()
        signerPriv = Self.randomKey()
        signer = try LightEvent.pubkeyHex(from: signerPriv)
        clientPriv = Self.randomKey()
        client = try LightEvent.pubkeyHex(from: clientPriv)
        pair()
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

    /// Full Trust with no encrypt or decrypt grant: a sign-in link's pairing
    /// after the user raised it.
    private func pair(methods: Set<String> = []) {
        SharedStorage.saveClientPermissions(ClientPermissions(
            pubkey: client, trustLevel: .full, kindOverrides: [:], methodPermissions: methods, name: "Vault",
            url: nil, imageURL: nil, connectedAt: 1, lastSeen: 1, requestCount: 0, signerPubkeyHex: signer))
    }

    /// `text` encrypted to the account's own key, as a saved draft is.
    private func sealed(_ text: String) throws -> String {
        try LightCrypto.nip44Encrypt(privateKey: signerPriv, publicKey: Data(hexString: signer)!, plaintext: text)
    }

    @discardableResult
    private func ask(_ id: String, _ method: String, _ params: [String]) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        let ct = try LightCrypto.encrypt(privateKey: clientPriv, publicKey: Data(hexString: signer)!,
                                         plaintext: String(data: body, encoding: .utf8)!)
        let req = try LightEvent.sign(privateKey: clientPriv, kind: 24133, content: ct, tags: [["p", signer]]).toDict()
        return try await LightSigner.handleRequest(privateKey: signerPriv, requestEvent: req,
                                                   responseRelayUrl: FipsResponseRoute.doorURL).status
    }

    private func answers() throws -> [(id: String, result: String, error: String?)] {
        try box.events.map { ev in
            let plain = try LightCrypto.decrypt(privateKey: clientPriv, publicKey: Data(hexString: signer)!,
                                                payload: try XCTUnwrap(ev["content"] as? String))
            let j = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any])
            return (try XCTUnwrap(j["id"] as? String), j["result"] as? String ?? "", j["error"] as? String)
        }
    }

    func testSameTextAskedAgainIsOnePromptAndOneTapAnswersTheNewest() async throws {
        let text = try sealed(secret)
        for id in ["try-1", "try-2", "try-3", "try-4"] {
            let status = try await ask(id, "nip44_decrypt", [signer, text])
            XCTAssertEqual(status, "pending", "Full Trust doesn't cover decrypting")
        }
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 1, "one text, one prompt")
        XCTAssertEqual(SharedStorage.getActivityLog().filter { $0.status == "pending" }.count, 1)
        XCTAssertTrue(box.events.isEmpty, "nothing is decrypted before the tap")

        let outcome = await AppState.performApprove(try XCTUnwrap(SharedStorage.getPendingRequests().first))
        XCTAssertEqual(outcome, .signed)
        let sent = try answers()
        XCTAssertEqual(sent.first?.id, "try-4", "the newest ask first: the app may have given up on the others")
        XCTAssertEqual(Set(sent.map(\.id)), ["try-1", "try-2", "try-3", "try-4"])
        XCTAssertTrue(sent.allSatisfy { $0.result == secret && $0.error == nil })
        XCTAssertTrue(SharedStorage.getPendingRequests().isEmpty)
    }

    /// The prompt may hold the row as it was on the first ask.
    func testApprovingAnOldScreenStillAnswersTheNewest() async throws {
        let text = try sealed(secret)
        try await ask("try-1", "nip44_decrypt", [signer, text])
        let shown = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        try await ask("try-2", "nip44_decrypt", [signer, text])
        _ = await AppState.performApprove(shown)
        XCTAssertEqual(try answers().map(\.id), ["try-2", "try-1"])
    }

    func testDenyRefusesEveryAsk() async throws {
        let text = try sealed(secret)
        try await ask("try-1", "nip44_decrypt", [signer, text])
        try await ask("try-2", "nip44_decrypt", [signer, text])
        let row = try XCTUnwrap(AppState.performDeny(try XCTUnwrap(SharedStorage.getPendingRequests().first)))
        await AppState.sendDenyResponse(row)
        let sent = try answers()
        XCTAssertEqual(Set(sent.map(\.id)), ["try-1", "try-2"])
        XCTAssertTrue(sent.allSatisfy { $0.error == "user rejected" && $0.result.isEmpty })
    }

    func testAnotherTextGetsItsOwnPromptAndNoAnswer() async throws {
        // The same words sealed twice are two different texts to us.
        try await ask("a", "nip44_decrypt", [signer, try sealed(secret)])
        try await ask("b", "nip44_decrypt", [signer, try sealed(secret)])
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 2)
        _ = await AppState.performApprove(try XCTUnwrap(SharedStorage.getPendingRequests().first))
        XCTAssertEqual(try answers().map(\.id), ["a"])
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 1)
    }

    func testWhatADecryptNamesMustAllMatch() {
        func h(_ m: String, _ p: [String]) -> String? { PendingRequest.askHash(method: m, params: p) }
        XCTAssertNotNil(h("nip04_decrypt", ["k", "t"]))
        XCTAssertEqual(h("nip44_decrypt", ["k", "t"]), h("nip44_decrypt", ["k", "t"]))
        XCTAssertNotEqual(h("nip44_decrypt", ["k", "t"]), h("nip44_decrypt", ["l", "t"]), "someone else's key")
        XCTAssertNotEqual(h("nip44_decrypt", ["ab", "c"]), h("nip44_decrypt", ["a", "bc"]))
        XCTAssertNotEqual(h("nip44v3_decrypt", ["k", "4", "", "t"]), h("nip44v3_decrypt", ["k", "5", "", "t"]), "v3 kind")
        XCTAssertNotEqual(h("nip44v3_decrypt", ["k", "4", "x", "t"]), h("nip44v3_decrypt", ["k", "4", "y", "t"]), "v3 scope")
        for m in ["nip04_encrypt", "nip44_encrypt", "nip44v3_encrypt"] { XCTAssertNil(h(m, ["k", "t"]), m) }
    }

    /// The user allowed decrypting under Permissions while a prompt waited.
    func testAllowedMeanwhileAnswersTheWaitingAskAndClosesItsPrompt() async throws {
        let text = try sealed(secret)
        try await ask("try-1", "nip44_decrypt", [signer, text])
        pair(methods: ["nip44_decrypt"])
        let status = try await ask("try-2", "nip44_decrypt", [signer, text])
        XCTAssertEqual(status, "signed")
        XCTAssertEqual(try answers().map(\.id), ["try-2", "try-1"])
        XCTAssertTrue(SharedStorage.getPendingRequests().isEmpty)
    }

    func testTheDecryptedTextIsNeverStored() async throws {
        let text = try sealed(secret)
        try await ask("try-1", "nip44_decrypt", [signer, text])
        try await ask("try-2", "nip44_decrypt", [signer, text])
        _ = await AppState.performApprove(try XCTUnwrap(SharedStorage.getPendingRequests().first))
        let log = try JSONEncoder().encode(SharedStorage.getActivityLog())
        XCTAssertFalse(String(decoding: log, as: UTF8.self).contains(secret))
    }

    func testTheFullTrustCardSaysDecryptingStillAsks() {
        XCTAssertTrue(ClientDetailView.fullTrustNote.contains("decrypting still ask"))
    }
}
