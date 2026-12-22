import Foundation
import os.log
import Security

private let logger = Logger(subsystem: "dev.nostr.clave", category: "signer-mode")

enum SignerLockState {
    case on, off
    /// The keychain didn't answer. Never taken for off.
    case unreadable
}

/// Whether Signer mode is on, kept across launches. A fake stands in for it
/// in tests.
@MainActor
protocol SignerLockStore: AnyObject {
    func read() -> SignerLockState
    /// False when it isn't stored.
    func save() -> Bool
    func clear()
}

/// One keychain entry, there while Signer mode is on. In the keychain, not
/// UserDefaults, because the keys are: both outlive the app, so a deleted and
/// reinstalled Meshign opens locked. Same protection as the keys: this device
/// only, readable after the first unlock. Its own type, not `SharedKV`, which
/// can't tell a missing value from a failed read.
@MainActor
final class KeychainSignerLockStore: SignerLockStore {
    private let entry: [String: Any]

    init(service: String = "dev.nostr.clavefips.signer-mode") {
        entry = [kSecClass as String: kSecClassGenericPassword,
                 kSecAttrService as String: service,
                 kSecAttrAccount as String: "on"]
    }

    static func state(_ status: OSStatus) -> SignerLockState {
        switch status {
        case errSecSuccess: return .on
        case errSecItemNotFound: return .off
        default: return .unreadable
        }
    }

    func read() -> SignerLockState {
        let status = SecItemCopyMatching(entry as CFDictionary, nil)
        let state = Self.state(status)
        if state == .unreadable { logger.error("[SignerMode] lock setting unreadable: \(status, privacy: .public)") }
        return state
    }

    func save() -> Bool {
        var add = entry
        add[kSecValueData as String] = Data([1])
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status != errSecSuccess, status != errSecDuplicateItem else { return true }
        logger.error("[SignerMode] lock setting not saved: \(status, privacy: .public)")
        return false
    }

    /// If this fails the next launch is locked, and Turn off can run again.
    func clear() {
        let status = SecItemDelete(entry as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            logger.error("[SignerMode] lock setting not cleared: \(status, privacy: .public)")
        }
    }
}
