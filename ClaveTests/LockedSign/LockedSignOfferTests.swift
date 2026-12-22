import XCTest
@testable import Clave

/// "Sign while locked" is offered once per app when it gets Full Trust, and
/// only a tap on "Turn on" changes the setting (meshign#33).
@MainActor
final class LockedSignOfferTests: XCTestCase {
    private let signer = String(repeating: "11", count: 32)
    private let signer2 = String(repeating: "22", count: 32)
    private let app = String(repeating: "aa", count: 32)
    private let app2 = String(repeating: "bb", count: 32)
    private var on = false
    private var turnedOn = 0

    override func setUp() {
        super.setUp()
        wipe()
        on = false
        turnedOn = 0
    }

    override func tearDown() {
        wipe()
        super.tearDown()
    }

    private func wipe() {
        SharedStorage._removeLockForTesting()
        for k in [SharedConstants.connectedClientsKey, SharedConstants.clientPermissionsKey,
                  "repairOffers", LockedSignOffer.answeredKey] {
            SharedConstants.sharedDefaults.removeObject(forKey: k)
        }
    }

    private func makeOffer() -> LockedSignOffer {
        LockedSignOffer(isOn: { self.on }, turnOn: { self.on = true; self.turnedOn += 1 })
    }

    private func save(_ client: String, _ trust: TrustLevel, signer: String? = nil, name: String = "App") {
        SharedStorage.saveClientPermissions(ClientPermissions(
            pubkey: client, trustLevel: trust, kindOverrides: [:], methodPermissions: [],
            name: name, connectedAt: 0, lastSeen: 0, requestCount: 0, signerPubkeyHex: signer ?? self.signer))
    }

    // MARK: When it asks

    func testAsksWhenAnAppsTrustBecomesFull() {
        save(app, .full)
        let o = makeOffer()
        o.trustSaved(signer: signer, client: app)
        XCTAssertEqual(o.asking, app)
        XCTAssertFalse(on, "asking turns nothing on")
    }

    func testDoesNotAskForLowOrMedium() {
        for level in [TrustLevel.low, .medium] {
            save(app, level)
            let o = makeOffer()
            o.trustSaved(signer: signer, client: app)
            XCTAssertNil(o.asking, level.rawValue)
        }
    }

    func testDoesNotAskWhenTheSettingIsOn() {
        on = true
        save(app, .full)
        let o = makeOffer()
        o.trustSaved(signer: signer, client: app)
        XCTAssertNil(o.asking)
    }

    /// Picked but never saved, or saved for another account only.
    func testDoesNotAskUnlessTheSavedTrustIsFull() {
        let o = makeOffer()
        o.trustSaved(signer: signer, client: app)
        XCTAssertNil(o.asking, "no row")
        save(app, .full, signer: signer2)
        o.trustSaved(signer: signer, client: app)
        XCTAssertNil(o.asking, "another account's row")
    }

    // MARK: Pairing

    func testAsksAfterAPairingWithFullTrust() {
        save(app, .full)
        let o = makeOffer()
        o.pairingClosed(client: app, result: HandshakeResult(succeeded: [signer], failed: []))
        XCTAssertEqual(o.asking, app)
    }

    func testDoesNotAskAfterAPairingWithMediumTrust() {
        save(app, .medium)
        let o = makeOffer()
        o.pairingClosed(client: app, result: HandshakeResult(succeeded: [signer], failed: []))
        XCTAssertNil(o.asking)
    }

    /// The row is saved before the relays are tried, so a failed or cancelled
    /// pairing can leave a Full Trust row behind. That isn't a grant.
    func testAFailedOrCancelledPairingChangesNothing() {
        save(app, .full)
        let o = makeOffer()
        o.pairingClosed(client: app, result: nil)
        XCTAssertNil(o.asking, "denied or cancelled")
        o.pairingClosed(client: app, result: HandshakeResult(
            succeeded: [], failed: [.init(signerPubkey: signer, errorMessage: "no relay")]))
        XCTAssertNil(o.asking, "failed")
        XCTAssertFalse(on)
        XCTAssertNil(SharedConstants.sharedDefaults.stringArray(forKey: LockedSignOffer.answeredKey))
    }

    func testAPartlyFailedPairingAsksOnceForTheApp() {
        save(app, .full)
        save(app, .full, signer: signer2)
        let o = makeOffer()
        let result = HandshakeResult(succeeded: [signer2],
                                     failed: [.init(signerPubkey: signer, errorMessage: "no relay")])
        o.pairingClosed(client: app, result: result)
        XCTAssertEqual(o.asking, app)
        o.decline()
        o.trustSaved(signer: signer, client: app)
        XCTAssertNil(o.asking, "the same app under another account")
    }

    // MARK: The answer

    func testOnlyTurnOnTurnsItOn() {
        save(app, .full)
        let o = makeOffer()
        o.accept()
        XCTAssertEqual(turnedOn, 0, "nothing was asked")
        o.trustSaved(signer: signer, client: app)
        o.accept()
        XCTAssertTrue(on)
        XCTAssertEqual(turnedOn, 1)
        XCTAssertNil(o.asking)
    }

    func testNotNowIsNotAskedAgainForThatAppOnly() {
        save(app, .full)
        save(app2, .full)
        let o = makeOffer()
        o.trustSaved(signer: signer, client: app)
        o.decline()
        XCTAssertFalse(on)
        XCTAssertNil(o.asking)

        let relaunched = makeOffer()
        relaunched.trustSaved(signer: signer, client: app)
        XCTAssertNil(relaunched.asking, "kept over a relaunch")
        relaunched.trustSaved(signer: signer, client: app2)
        XCTAssertEqual(relaunched.asking, app2, "another app is still asked")
    }

    /// Turned on here, then off in Settings: that was a choice.
    func testAnAppThatWasTurnedOnForIsNotAskedAgain() {
        save(app, .full)
        let o = makeOffer()
        o.trustSaved(signer: signer, client: app)
        o.accept()
        on = false
        o.trustSaved(signer: signer, client: app)
        XCTAssertNil(o.asking)
    }

    func testAnUnansweredOfferIsAskedAgain() {
        save(app, .full)
        makeOffer().trustSaved(signer: signer, client: app) // Meshign quit with it open
        let o = makeOffer()
        XCTAssertNil(o.asking)
        o.trustSaved(signer: signer, client: app)
        XCTAssertEqual(o.asking, app)
        XCTAssertFalse(on)
    }

    func testAnsweringNeverTouchesTrust() {
        save(app, .full)
        for answer in [LockedSignOffer.accept, LockedSignOffer.decline] {
            SharedConstants.sharedDefaults.removeObject(forKey: LockedSignOffer.answeredKey)
            on = false
            let o = makeOffer()
            o.trustSaved(signer: signer, client: app)
            answer(o)()
            let row = SharedStorage.getClientPermissions(signer: signer, client: app)
            XCTAssertEqual(row?.trustLevel, .full)
            XCTAssertEqual(row?.methodPermissions, [])
            XCTAssertEqual(row?.kindOverrides, [:])
        }
    }

    // MARK: "Same app"

    private func repair(oldTrust: TrustLevel) -> SharedStorage.RepairOffer {
        save(app, oldTrust, name: "Nostr Vault")
        save(app2, .low, name: "Nostr Vault")
        let r = SharedStorage.RepairOffer(signer: signer, newClient: app2, oldClient: app, createdAt: 0)
        SharedStorage.addRepairOffer(r)
        return r
    }

    func testSameAppAsksWhenItHandsOverFullTrust() {
        let r = repair(oldTrust: .full)
        let o = makeOffer()
        o.repaired(r, accepted: SharedStorage.acceptRepairOffer(r))
        XCTAssertEqual(o.asking, app2)
    }

    func testSameAppDoesNotAskForMediumOrWhenNotAccepted() {
        let r = repair(oldTrust: .medium)
        let o = makeOffer()
        o.repaired(r, accepted: SharedStorage.acceptRepairOffer(r))
        XCTAssertNil(o.asking, "medium")
        save(app2, .full)
        o.repaired(r, accepted: false)
        XCTAssertNil(o.asking, "a row was gone")
    }

    func testSameAppKeepsTheOldKeysNotNow() {
        let r = repair(oldTrust: .full)
        let o = makeOffer()
        o.trustSaved(signer: signer, client: app)
        o.decline()
        o.repaired(r, accepted: SharedStorage.acceptRepairOffer(r))
        XCTAssertNil(o.asking)
        o.trustSaved(signer: signer, client: app2)
        XCTAssertNil(o.asking, "and later on the new key")
    }

    // MARK: Words and wiring

    func testTheWordsMatchWhatTheSettingDoes() {
        let m = LockedSignOffer.message
        for words in ["locked", "nobody is looking", "every paired app", "without asking", "minutes", "Settings"] {
            XCTAssertTrue(m.contains(words), words)
        }
    }

    /// `shared` reads and sets the real setting.
    func testSharedUsesTheRealSetting() {
        defer {
            LockedSign.shared.isEnabled = false
            UserDefaults.standard.removeObject(forKey: LockedSign.enabledKey)
        }
        XCTAssertFalse(LockedSign.shared.isEnabled)
        save(app, .full)
        LockedSignOffer.shared.trustSaved(signer: signer, client: app)
        XCTAssertEqual(LockedSignOffer.shared.asking, app)
        XCTAssertFalse(LockedSign.shared.isEnabled, "not before the tap")
        LockedSignOffer.shared.accept()
        XCTAssertTrue(LockedSign.shared.isEnabled)
        save(app2, .full)
        LockedSignOffer.shared.trustSaved(signer: signer, client: app2)
        XCTAssertNil(LockedSignOffer.shared.asking, "already on")
    }
}
