import Security
import XCTest
@testable import Clave

/// The nsec lives in this app's own keychain or nowhere.
final class MacKeychainTests: XCTestCase {
    private var saved: SecItemBackend!
    private let keychain = MemoryKeychain()
    private let pub = String(repeating: "ab", count: 32)

    override func setUp() {
        super.setUp()
        saved = MacKeychain.backend
        MacKeychain.backend = keychain
    }

    override func tearDown() {
        MacKeychain.backend = saved
        super.tearDown()
    }

    func testATestRunNeverUsesTheRealKeychain() {
        XCTAssertTrue(MacTestRun.isOn)
        XCTAssertTrue(saved is MemoryKeychain)
    }

    /// The login keychain is what `SecItem*` uses when this is left out.
    @MainActor
    func testEveryCallNamesTheAppsOwnKeychainOnThisMacOnly() throws {
        try SharedKeychain.saveNsec("nsec-test", for: pub)
        XCTAssertEqual(SharedKeychain.loadNsec(for: pub), "nsec-test")
        XCTAssertEqual(SharedKeychain.listAllPubkeys(), [pub])
        SharedKeychain.deleteNsec(for: pub)
        try SharedKeychain.saveNsec("legacy")
        _ = SharedKeychain.loadNsec()
        SharedKeychain.deleteNsec()
        let kv = SharedKV(service: "mac-tests")
        kv.set(1, forKey: "k"); kv.set(2, forKey: "k")
        XCTAssertEqual(kv.integer(forKey: "k"), 2)
        kv.removeObject(forKey: "k")
        let lock = KeychainSignerLockStore(service: "mac-tests.lock")
        XCTAssertTrue(lock.save())
        XCTAssertEqual(lock.read(), .on)
        lock.clear()
        SharedStorage.locked {}

        XCTAssertGreaterThan(keychain.asked.count, 15)
        for q in keychain.asked {
            XCTAssertEqual(q[kSecUseDataProtectionKeychain as String] as? Bool, true, "\(q.keys.sorted())")
            XCTAssertEqual(q[kSecAttrSynchronizable as String] as? Bool, false, "\(q.keys.sorted())")
        }
        for q in keychain.asked where q[kSecValueData as String] != nil && q[kSecAttrAccessible as String] != nil {
            XCTAssertEqual(q[kSecAttrAccessible as String] as? String,
                           kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        }
    }

    /// A query that asks for iCloud or the login keychain is overruled.
    func testTheFlagsCantBeTurnedOff() {
        let q = MacKeychain.own([kSecUseDataProtectionKeychain as String: false,
                                 kSecAttrSynchronizable as String: true] as CFDictionary) as NSDictionary
        XCTAssertEqual(q[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(q[kSecAttrSynchronizable as String] as? Bool, false)
    }

    /// A build without the Keychain entitlement: the key is refused, and
    /// nothing else is tried.
    @MainActor
    func testWithoutTheEntitlementAKeyIsRefused() {
        keychain.failure = errSecMissingEntitlement
        XCTAssertThrowsError(try SharedKeychain.saveNsec("nsec-test", for: pub)) { error in
            guard case KeychainError.writeFailed(errSecMissingEntitlement) = error else { return XCTFail("\(error)") }
        }
        XCTAssertNil(SharedKeychain.loadNsec(for: pub))
        XCTAssertFalse(KeychainSignerLockStore(service: "mac-tests.lock").save())
        XCTAssertEqual(keychain.asked.count, 4, "delete and add, one read, one lock save, no second try")
        keychain.failure = nil
        XCTAssertNil(SharedKeychain.loadNsec(for: pub), "nothing was kept")
    }

    /// The real one, asked for something that can't exist. Read only: an
    /// unsigned build is refused, a signed one finds nothing.
    func testTheRealKeychainAnswersAsExpected() {
        let status = SystemKeychain().copy(MacKeychain.own([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "mac-tests.\(UUID().uuidString)",
        ] as CFDictionary), nil)
        XCTAssertTrue([errSecMissingEntitlement, errSecItemNotFound].contains(status), "\(status)")
    }
}
