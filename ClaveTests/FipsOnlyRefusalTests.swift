import XCTest
@testable import Clave

/// Meshign is FIPS-only: no relay NIP-46 client or link is ever served.
@MainActor
final class FipsOnlyRefusalTests: XCTestCase {

    private let nostrconnect = "nostrconnect://abc123def456abc123def456abc123def456abc123def456abc123def456abcd?relay=wss%3A%2F%2Frelay.example.com&secret=topsecret"

    // MARK: - Links

    func testFipsOnlyIsOn() {
        XCTAssertTrue(FipsOnly.enabled)
    }

    func testRouter_refusesNostrconnect() {
        for count in [0, 1, 3] {
            XCTAssertEqual(DeeplinkRouter.route(url: URL(string: nostrconnect)!, accountCount: count), .ignore)
        }
    }

    func testRouter_refusesUniversalLinkAndClaveConnect() {
        let encoded = nostrconnect.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        XCTAssertEqual(DeeplinkRouter.route(url: URL(string: "https://clave.casa/connect?uri=\(encoded)")!, accountCount: 1), .ignore)
        XCTAssertEqual(DeeplinkRouter.route(url: URL(string: "clave://connect?uri=\(encoded)")!, accountCount: 1), .ignore)
    }

    func testRouter_wouldRouteWithoutFipsOnly() {
        // Guards the test above: the same link does route when FIPS-only is off.
        guard case .approve = DeeplinkRouter.route(url: URL(string: nostrconnect)!, accountCount: 1, fipsOnly: false) else {
            return XCTFail("expected .approve with FIPS-only off")
        }
    }

    func testPairingLink_namesNodeAndDoorNeverRelay() throws {
        let uri = try XCTUnwrap(FipsPairing.bunkerURI(signerPubkey: String(repeating: "a", count: 64),
                                                      nodeNpub: "npub1node", secret: "s1"))
        XCTAssertTrue(uri.hasPrefix("bunker://"))
        XCTAssertTrue(uri.contains("fips=npub1node"))
        XCTAssertTrue(uri.contains("fips_port=4846"))
        XCTAssertFalse(uri.contains("relay"))
        XCTAssertFalse(uri.contains("wss"))
        XCTAssertNil(FipsPairing.bunkerURI(signerPubkey: "a", nodeNpub: "", secret: "s1"),
                     "no node, no link: never fall back to a relay link")
    }

    // MARK: - Signer

    @MainActor
    func testNostrconnectHandshake_isRefused() async throws {
        let appState = AppState()
        let parsed = try NostrConnectParser.parse(nostrconnect)
        let perms = ClientPermissions(
            pubkey: "abc", trustLevel: .medium, kindOverrides: [:],
            methodPermissions: ClientPermissions.defaultMethodPermissions, name: nil,
            connectedAt: Date().timeIntervalSince1970, lastSeen: Date().timeIntervalSince1970,
            requestCount: 0, signerPubkeyHex: "")
        do {
            _ = try await appState.handleNostrConnect(parsedURI: parsed, signerPubkeys: ["a"], permissions: perms)
            XCTFail("a nostrconnect handshake must be refused")
        } catch ClaveError.fipsOnly {
            // expected: nothing was published to the link's relays
        }
    }

    #if os(iOS)
    func testForegroundPush_isNotHandled() {
        XCTAssertFalse(AppDelegate.handlesPushSigning(), "a foreground push must not fetch or sign")
        XCTAssertTrue(AppDelegate.handlesPushSigning(fipsOnly: false))
    }
    #endif

    func testRefusesRequest_onlyDoorIsServed() {
        XCTAssertFalse(FipsOnly.refusesRequest(responseRelayUrl: FipsResponseRoute.doorURL, responseRelayCount: 0))
        XCTAssertTrue(FipsOnly.refusesRequest(responseRelayUrl: nil, responseRelayCount: 0))
        XCTAssertTrue(FipsOnly.refusesRequest(responseRelayUrl: "wss://relay.damus.io", responseRelayCount: 0))
        XCTAssertTrue(FipsOnly.refusesRequest(responseRelayUrl: FipsResponseRoute.doorURL, responseRelayCount: 2),
                      "a nostrconnect handshake answering on relays is refused even with the door URL")
        XCTAssertFalse(FipsOnly.refusesRequest(responseRelayUrl: "wss://relay.damus.io", responseRelayCount: 0, fipsOnly: false))
    }

    func testHandleRequest_relayRequestIsDroppedWithoutReply() async throws {
        let privateKey = Data(repeating: 0x01, count: 32)
        let event: [String: Any] = [
            "id": String(repeating: "0", count: 64),
            "pubkey": String(repeating: "b", count: 64),
            "content": "not-even-decrypted",
            "kind": 24133,
            "created_at": Int(Date().timeIntervalSince1970),
            "tags": [],
            "sig": String(repeating: "0", count: 128),
        ]
        for url in [nil, "wss://relay.damus.io"] as [String?] {
            let r = try await LightSigner.handleRequest(privateKey: privateKey, requestEvent: event,
                                                        skipDedupe: true, responseRelayUrl: url)
            XCTAssertEqual(r.status, "blocked")
            XCTAssertNil(r.errorMessage, "silent drop: no reply, no banner")
        }
    }
}
