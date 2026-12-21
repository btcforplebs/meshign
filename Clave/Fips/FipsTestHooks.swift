import Foundation
import Security

#if DEBUG
/// Debug-only hooks for the simulator proof:
/// - `CLAVE_TEST_NSEC`: throwaway keys (comma-separated) imported at launch
///   when missing; the first stays the current account.
/// - Once FIPS Node answers, each account's current pairing link is written to
///   `Documents/fips-bunker-uri-<pubkey hex>.txt` every second for 10
///   minutes, so a test sees the fresh secret after each pairing uses one.
/// - `CLAVE_TEST_APPROVE_ALL=1`: approve every pending request each second
///   through the same path as the Approve button (`performApprove`), and
///   append its id to `Documents/fips-approved.txt`.
/// - `CLAVE_TEST_WIPE=1`: delete every account, every nsec and all signer
///   state (the `SharedKV` items: pairings, clients, pending, outbox), then
///   write what is left to `Documents/fips-wipe.txt`. Nothing else runs.
/// - `MESHIGN_TEST_DOOR=1`: also open the loopback websocket door and write
///   its port to `Documents/fips-door-port.txt`, so a NIP-46 client on the
///   Mac can sign through the real door on a simulator with no FIPS Node.
///   With `MESHIGN_TEST_TRUST=full`, every paired client is moved to Full
///   trust each second for 10 minutes, so its requests sign with no tap.
/// Never in a release build: the whole file is DEBUG.
@MainActor
enum FipsTestHooks {
    static func run(_ appState: AppState) {
        let env = ProcessInfo.processInfo.environment
        if env["CLAVE_TEST_WIPE"] == "1" { wipe(appState); return }
        guard let raw = env["CLAVE_TEST_NSEC"], !raw.isEmpty else { return }
        let nsecs = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        for nsec in nsecs { _ = try? appState.addAccount(nsec: nsec) }
        // Adding switches to the added key; the first one stays current.
        _ = try? appState.addAccount(nsec: nsecs[0])
        if env["CLAVE_TEST_APPROVE_ALL"] == "1" {
            Task { @MainActor in
                let f = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("fips-approved.txt")
                for _ in 0..<600 {
                    for req in SharedStorage.getPendingRequests() {
                        let outcome = await AppState.performApprove(req)
                        let line = "\(req.id) \(outcome)\n"
                        let old = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
                        try? (old + line).write(to: f, atomically: true, encoding: .utf8)
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
        if env["MESHIGN_TEST_DOOR"] == "1" {
            Task { @MainActor in
                await LockedSign.shared.foreground()
                if let port = try? await FipsBunkerDoor.shared.start() {
                    let f = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("fips-door-port.txt")
                    try? "\(port)".write(to: f, atomically: true, encoding: .utf8)
                }
                guard env["MESHIGN_TEST_TRUST"] == "full" else { return }
                for _ in 0..<600 {
                    for var c in SharedStorage.getClientPermissions() where c.trustLevel != .full {
                        c.trustLevel = .full
                        SharedStorage.saveClientPermissions(c)
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
        Task { @MainActor in
            await FipsSignerNode.shared.start()
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            for _ in 0..<600 {
                for account in appState.accounts {
                    if let uri = appState.bunkerURI(for: account.pubkeyHex), !uri.isEmpty {
                        let f = dir.appendingPathComponent("fips-bunker-uri-\(account.pubkeyHex).txt")
                        if (try? String(contentsOf: f, encoding: .utf8)) != uri {
                            try? uri.write(to: f, atomically: true, encoding: .utf8)
                        }
                    }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private static func wipe(_ appState: AppState) {
        for account in appState.accounts { appState.deleteAccount(pubkey: account.pubkeyHex) }
        for pk in SharedKeychain.listAllPubkeys() { SharedKeychain.deleteNsec(for: pk) }
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: SharedKV.service]
        let kvDelete = SecItemDelete(q as CFDictionary)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        let kvLeft = SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? ((out as? [Any])?.count ?? 0) : 0
        let report = "accounts=\(appState.accounts.count) keychainPubkeys=\(SharedKeychain.listAllPubkeys().count) kvDelete=\(kvDelete) kvLeft=\(kvLeft)\n"
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? report.write(to: dir.appendingPathComponent("fips-wipe.txt"), atomically: true, encoding: .utf8)
    }
}
#endif
