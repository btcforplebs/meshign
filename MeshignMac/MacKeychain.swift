import Foundation
import Security

// Every Keychain call in the Mac app goes through here.
//
// A Mac has two keychains. The old login keychain is a file other programs
// can open and ask the user to share items from. The data protection
// keychain is the iPhone's: an item belongs to the app that saved it, by its
// signature. `SecItem*` picks the login keychain unless each call says
// otherwise, so one forgotten flag would put an nsec there.
//
// The four functions below have the Security framework's own names. Inside
// this target they win, so the shared code (`SharedKeychain`, `SharedKV`,
// `KeychainSignerLockStore`) can't miss the flag, and neither can new code.
// There is no fallback: without the app's Keychain entitlement every call
// fails (-34018) and saving a key is refused.

nonisolated func SecItemAdd(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    MacKeychain.backend.add(MacKeychain.own(attributes), result)
}

nonisolated func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    MacKeychain.backend.copy(MacKeychain.own(query), result)
}

nonisolated func SecItemUpdate(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
    MacKeychain.backend.update(MacKeychain.own(query), attributes)
}

@discardableResult
nonisolated func SecItemDelete(_ query: CFDictionary) -> OSStatus {
    MacKeychain.backend.delete(MacKeychain.own(query))
}

nonisolated protocol SecItemBackend: Sendable {
    func add(_ item: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    func copy(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus
    func delete(_ query: CFDictionary) -> OSStatus
}

nonisolated enum MacKeychain {
    /// This app's items in the data protection keychain, on this Mac only.
    static func own(_ query: CFDictionary) -> CFDictionary {
        var q = query as NSDictionary as? [String: Any] ?? [:]
        q[kSecUseDataProtectionKeychain as String] = true
        q[kSecAttrSynchronizable as String] = false
        return q as CFDictionary
    }

    #if DEBUG
    /// Tests swap it: an unsigned test build has no Keychain of its own, and
    /// a test must never reach the user's.
    nonisolated(unsafe) static var backend: SecItemBackend =
        MacTestRun.isOn ? MemoryKeychain() : SystemKeychain()
    #else
    static let backend: SecItemBackend = SystemKeychain()
    #endif
}

nonisolated struct SystemKeychain: SecItemBackend {
    func add(_ item: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        Security.SecItemAdd(item, result)
    }
    func copy(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        Security.SecItemCopyMatching(query, result)
    }
    func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
        Security.SecItemUpdate(query, attributes)
    }
    func delete(_ query: CFDictionary) -> OSStatus { Security.SecItemDelete(query) }
}

#if DEBUG
/// True in a test run. Then the app opens no window, menu bar item or door,
/// asks the real FIPS Node nothing, and keeps its keys in memory.
nonisolated enum MacTestRun {
    static let isOn = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.environment["MESHIGN_MEMORY_KEYCHAIN"] == "1"
}

/// Generic passwords in memory, as far as Meshign uses them.
nonisolated final class MemoryKeychain: SecItemBackend, @unchecked Sendable {
    private struct Key: Hashable { let service: String; let account: String }
    private let lock = NSLock()
    private var items: [Key: [String: Any]] = [:]
    /// Every query, for tests that check what was asked.
    private(set) var asked: [[String: Any]] = []
    /// Set to make every call answer this, like a Keychain that's locked.
    var failure: OSStatus?

    private func dict(_ q: CFDictionary) -> [String: Any] { q as NSDictionary as? [String: Any] ?? [:] }

    private func matches(_ q: [String: Any]) -> [Key] {
        items.keys.filter {
            (q[kSecAttrService as String] as? String ?? $0.service) == $0.service
                && (q[kSecAttrAccount as String] as? String ?? $0.account) == $0.account
                && (q[kSecAttrGeneric as String] == nil
                    || q[kSecAttrGeneric as String] as? Data == items[$0]?[kSecAttrGeneric as String] as? Data)
        }
    }

    func add(_ item: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        lock.withLock {
            let q = dict(item); asked.append(q)
            if let failure { return failure }
            let k = Key(service: q[kSecAttrService as String] as? String ?? "", account: q[kSecAttrAccount as String] as? String ?? "")
            guard items[k] == nil else { return errSecDuplicateItem }
            items[k] = q
            return errSecSuccess
        }
    }

    func copy(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        lock.withLock {
            let q = dict(query); asked.append(q)
            if let failure { return failure }
            let found = matches(q).compactMap { items[$0] }
            guard let first = found.first else { return errSecItemNotFound }
            let withData = q[kSecReturnData as String] as? Bool == true
            if q[kSecReturnAttributes as String] as? Bool == true {
                let all = found.map { $0.filter { withData || $0.key != kSecValueData as String } }
                result?.pointee = (q[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String
                                   ? all as CFArray : all[0] as CFDictionary) as CFTypeRef
            } else if withData {
                result?.pointee = first[kSecValueData as String] as? NSData
            }
            return errSecSuccess
        }
    }

    func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
        lock.withLock {
            let q = dict(query); asked.append(q)
            if let failure { return failure }
            let keys = matches(q)
            guard !keys.isEmpty else { return errSecItemNotFound }
            for k in keys { items[k]?.merge(dict(attributes)) { $1 } }
            return errSecSuccess
        }
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        lock.withLock {
            let q = dict(query); asked.append(q)
            if let failure { return failure }
            let keys = matches(q)
            guard !keys.isEmpty else { return errSecItemNotFound }
            for k in keys { items[k] = nil }
            return errSecSuccess
        }
    }
}
#endif
