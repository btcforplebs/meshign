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
}
