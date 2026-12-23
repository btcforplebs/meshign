import Foundation
import Security
import os.log

nonisolated private let logger = Logger(subsystem: "dev.nostr.clave", category: "storage")

enum SharedStorage {

    private static var defaults: SharedKV { SharedConstants.sharedDefaults }

    // MARK: - Activity Log

    static func logActivity(_ entry: ActivityEntry) {
        var log = getActivityLog()
        let before = log.count
        log.insert(entry, at: 0)
        if log.count > 200 { log = Array(log.prefix(200)) }
        save(log, forKey: SharedConstants.activityLogKey)
        logger.notice("[Storage] logActivity: \(entry.method, privacy: .public) status=\(entry.status, privacy: .public) count \(before)→\(log.count)")
    }

    /// The activity entry id for a request waiting on approval.
    static func pendingActivityId(for requestId: String) -> String {
        "pending-\(requestId)"
    }

    /// Drop the "pending" entry of a request that was approved, denied or
    /// expired. Its outcome is logged on its own, so keeping both showed one
    /// request twice (issue 33).
    static func removePendingActivity(requestId: String) {
        locked {
            var log = getActivityLog()
            let id = pendingActivityId(for: requestId)
            let before = log.count
            log.removeAll { $0.id == id && $0.status == "pending" }
            guard log.count != before else { return }
            save(log, forKey: SharedConstants.activityLogKey)
        }
    }

    static func getActivityLog() -> [ActivityEntry] {
        let log: [ActivityEntry] = load(forKey: SharedConstants.activityLogKey) ?? []
        logger.notice("[Storage] getActivityLog: \(log.count) entries")
        return log
    }

    static func clearActivityLog() {
        defaults.removeObject(forKey: SharedConstants.activityLogKey)
    }

    // MARK: - Connected Clients

    static func updateClient(pubkey: String, name: String?, signer signerPubkeyHex: String) {
        locked {
            var clients = getConnectedClients()
            let now = Date().timeIntervalSince1970
            // Match on composite (signer, client) — same client paired with
            // multiple accounts produces distinct rows.
            if let idx = clients.firstIndex(where: {
                $0.signerPubkeyHex == signerPubkeyHex && $0.pubkey == pubkey
            }) {
                clients[idx].lastSeen = now
                clients[idx].requestCount += 1
                if let name, !name.isEmpty { clients[idx].name = name }
            } else {
                clients.append(ConnectedClient(
                    pubkey: pubkey,
                    name: name,
                    firstSeen: now,
                    lastSeen: now,
                    requestCount: 1,
                    signerPubkeyHex: signerPubkeyHex
                ))
            }
            save(clients, forKey: SharedConstants.connectedClientsKey)
            logger.notice("[Storage] updateClient: \(pubkey.prefix(8), privacy: .public) signer=\(signerPubkeyHex.prefix(8), privacy: .public) total=\(clients.count)")
        }
    }

    static func renameClient(pubkey: String, name: String?) {
        locked {
            var clients = getConnectedClients()
            if let idx = clients.firstIndex(where: { $0.pubkey == pubkey }) {
                clients[idx].name = name
                save(clients, forKey: SharedConstants.connectedClientsKey)
            }
        }
    }

    /// Persist the client's URI relay set locally. Mirrors the `/pair-client`
    /// payload that already gets sent to the proxy. Used by Layer 1's
    /// foreground subscription to build its target relay set.
    /// (Pre-L1 the field existed in `ConnectedClient` but was never
    /// populated — fixed here.)
    static func setClientRelayUrls(pubkey: String, relayUrls: [String], signer signerPubkeyHex: String) {
        locked {
            var clients = getConnectedClients()
            let cleaned = relayUrls.filter { !$0.isEmpty }
            // Match on composite (signer, client) — see updateClient rationale.
            if let idx = clients.firstIndex(where: {
                $0.signerPubkeyHex == signerPubkeyHex && $0.pubkey == pubkey
            }) {
                clients[idx].relayUrls = cleaned
                save(clients, forKey: SharedConstants.connectedClientsKey)
                logger.notice("[Storage] setClientRelayUrls: \(pubkey.prefix(8), privacy: .public) signer=\(signerPubkeyHex.prefix(8), privacy: .public) count=\(cleaned.count)")
            } else {
                // Client not yet known — create the entry so the relays are persisted.
                // updateClient will be called separately when the first request comes in.
                let now = Date().timeIntervalSince1970
                clients.append(ConnectedClient(
                    pubkey: pubkey,
                    name: nil,
                    firstSeen: now,
                    lastSeen: now,
                    requestCount: 0,
                    relayUrls: cleaned,
                    signerPubkeyHex: signerPubkeyHex
                ))
                save(clients, forKey: SharedConstants.connectedClientsKey)
                logger.notice("[Storage] setClientRelayUrls (new client): \(pubkey.prefix(8), privacy: .public) signer=\(signerPubkeyHex.prefix(8), privacy: .public) count=\(cleaned.count)")
            }
        }
    }

    static func getConnectedClients() -> [ConnectedClient] {
        load(forKey: SharedConstants.connectedClientsKey) ?? []
    }

    // MARK: - Re-pair offers (issue 33)

    /// A new client key paired with the same app name and url as an older
    /// row on the account. The user decides whether it is the same app.
    struct RepairOffer: Codable, Equatable, Identifiable {
        let signer: String
        let newClient: String
        let oldClient: String
        let createdAt: Double
        var id: String { "\(signer):\(newClient)" }
    }

    private static let repairOffersKey = "repairOffers"

    static func addRepairOffer(_ offer: RepairOffer) {
        locked {
            var all: [RepairOffer] = load(forKey: repairOffersKey) ?? []
            all.removeAll { $0.signer == offer.signer && $0.newClient == offer.newClient }
            all.append(offer)
            save(all, forKey: repairOffersKey)
        }
    }

    /// Open offers for this account whose two rows both still exist.
    static func repairOffers(for signer: String) -> [RepairOffer] {
        let all: [RepairOffer] = load(forKey: repairOffersKey) ?? []
        return all.filter {
            $0.signer == signer
                && getClientPermissions(signer: signer, client: $0.newClient) != nil
                && getClientPermissions(signer: signer, client: $0.oldClient) != nil
        }
    }

    static func dismissRepairOffer(_ offer: RepairOffer) {
        locked {
            var all: [RepairOffer] = load(forKey: repairOffersKey) ?? []
            all.removeAll { $0.id == offer.id }
            save(all, forKey: repairOffersKey)
        }
    }

    /// The user said the new key is the same app: give it the old row's
    /// trust, grants and name, then remove the old row. False when either
    /// row is gone (unpaired meanwhile); the offer is dropped either way.
    @discardableResult
    static func acceptRepairOffer(_ offer: RepairOffer) -> Bool {
        locked {
            dismissRepairOffer(offer)
            guard let old = getClientPermissions(signer: offer.signer, client: offer.oldClient),
                  var new = getClientPermissions(signer: offer.signer, client: offer.newClient) else { return false }
            new.trustLevel = old.trustLevel
            new.kindOverrides = old.kindOverrides
            new.methodPermissions = old.methodPermissions
            new.v3KindScopePermissions = old.v3KindScopePermissions
            new.name = old.name ?? new.name
            if new.imageURL == nil { new.imageURL = old.imageURL }
            saveClientPermissions(new)
            removeClientPermissions(signer: offer.signer, client: offer.oldClient)
            logger.notice("[Storage] re-pair confirmed: \(offer.oldClient.prefix(8), privacy: .public) -> \(offer.newClient.prefix(8), privacy: .public) trust=\(old.trustLevel.rawValue, privacy: .public)")
            return true
        }
    }

    // MARK: - Pending Requests

    /// Queues a request for a tap and returns the id of the row it waits in:
    /// its own, or the row already waiting on the same event from the same
    /// client (`PendingRequest.isAskedAgain`).
    @discardableResult
    static func queuePendingRequest(_ request: PendingRequest) -> String {
        let rowId: String = locked {
            var pending = getPendingRequests()
            if let i = pending.firstIndex(where: { $0.isAskedAgain(by: request) }) {
                pending[i].take(request)
                save(pending, forKey: SharedConstants.pendingRequestsKey)
                return pending[i].id
            }
            pending.append(request)
            if pending.count > 20 {
                // Evicted requests can't be answered any more: drop their
                // "pending" activity entries too, or they read pending forever.
                for dropped in pending.prefix(pending.count - 20) {
                    removePendingActivity(requestId: dropped.id)
                }
                pending = Array(pending.suffix(20))
            }
            save(pending, forKey: SharedConstants.pendingRequestsKey)
            return request.id
        }
        postPendingRequestsUpdated()
        return rowId
    }

    static func getPendingRequests() -> [PendingRequest] {
        load(forKey: SharedConstants.pendingRequestsKey) ?? []
    }

    /// Removes a row and returns it as stored, with every ask it stands for:
    /// a repeat may have joined after the caller read it.
    @discardableResult
    static func removePendingRequest(id: String) -> PendingRequest? {
        let removed: PendingRequest? = locked {
            var pending = getPendingRequests()
            let row = pending.first { $0.id == id }
            pending.removeAll { $0.id == id }
            save(pending, forKey: SharedConstants.pendingRequestsKey)
            return row
        }
        postPendingRequestsUpdated()
        return removed
    }

    /// Removes the row waiting on this very event or decrypt, once it was
    /// answered without a tap (the app was allowed more meanwhile). Returns it
    /// as stored.
    static func removePendingRequest(signer: String, client: String, method: String, eventTextHash: String) -> PendingRequest? {
        let cutoff = Date().timeIntervalSince1970 - PendingRequest.ttlSeconds
        guard let row = getPendingRequests().first(where: {
            $0.method == method && $0.eventTextHash == eventTextHash && $0.clientPubkey == client
                && $0.signerPubkeyHex == signer && $0.timestamp > cutoff
        }) else { return nil }
        return removePendingRequest(id: row.id)
    }

    static func clearPendingRequests() {
        defaults.removeObject(forKey: SharedConstants.pendingRequestsKey)
        postPendingRequestsUpdated()
    }

    // MARK: - Pending Pair Ops (HTTP failure retry queue)

    /// Queue an operation to be retried on next drain. FIFO, cap 10 — drops
    /// oldest on overflow.
    static func enqueuePendingPairOp(_ op: PairOp) {
        var queue = getPendingPairOps()
        queue.append(op)
        if queue.count > 10 { queue = Array(queue.suffix(10)) }
        save(queue, forKey: SharedConstants.pendingPairOpsKey)
        logger.notice("[Storage] enqueuePendingPairOp: \(op.kind.rawValue, privacy: .public) client=\(op.clientPubkey.prefix(8), privacy: .public) count=\(queue.count)")
    }

    static func getPendingPairOps() -> [PairOp] {
        load(forKey: SharedConstants.pendingPairOpsKey) ?? []
    }

    static func removePendingPairOp(id: String) {
        var queue = getPendingPairOps()
        queue.removeAll { $0.id == id }
        save(queue, forKey: SharedConstants.pendingPairOpsKey)
    }

    static func bumpPendingPairOpFailCount(id: String) {
        var queue = getPendingPairOps()
        guard let idx = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[idx].failCount += 1
        save(queue, forKey: SharedConstants.pendingPairOpsKey)
    }

    static func clearPendingPairOps() {
        defaults.removeObject(forKey: SharedConstants.pendingPairOpsKey)
    }

    // MARK: - Protected Kinds (Always Ask)

    /// Kinds a medium-trust app must ask for. Audit round 2, S2: besides
    /// profile, contacts, deletes, relay list and app data, the lists that
    /// move or hide DMs and relay AUTH as the user: 10050 (DM relays),
    /// 10000 (mute list), 22242 (NIP-42 AUTH), 10019 (nutzap info), 10006
    /// (blocked relays), 10007 (search relays).
    static let defaultProtectedKinds: Set<Int> = [0, 3, 5, 10002, 30078,
                                                  10050, 10000, 22242, 10019, 10006, 10007]

    /// Kinds added to the default in protected-kinds version 2. Installs
    /// that saved their own list before that get them once; a kind the user
    /// removes after that stays removed.
    static let protectedKindsAddedInV2: Set<Int> = [10050, 10000, 22242, 10019, 10006, 10007]
    private static let protectedKindsVersionKey = "protectedKindsVersion"
    private static let protectedKindsVersion = 2

    static func getProtectedKinds() -> Set<Int> {
        guard let arr = defaults.array(forKey: SharedConstants.blockedKindsKey) as? [Int] else {
            return defaultProtectedKinds
        }
        guard defaults.integer(forKey: protectedKindsVersionKey) < protectedKindsVersion else { return Set(arr) }
        // Migrate under the storage lock and re-read inside it, so an edit
        // the app or the tunnel writes meanwhile isn't overwritten.
        return locked {
            let current = Set(defaults.array(forKey: SharedConstants.blockedKindsKey) as? [Int] ?? arr)
            guard defaults.integer(forKey: protectedKindsVersionKey) < protectedKindsVersion else { return current }
            let migrated = current.union(protectedKindsAddedInV2)
            setProtectedKinds(migrated)
            return migrated
        }
    }

    static func setProtectedKinds(_ kinds: Set<Int>) {
        locked {
            defaults.set(Array(kinds), forKey: SharedConstants.blockedKindsKey)
            defaults.set(protectedKindsVersion, forKey: protectedKindsVersionKey)
        }
    }

    // MARK: - Multi-account filtered readers
    //
    // Added 2026-05-01 (feat/multi-account, Task 4). Pure filters over the
    // existing flat-array storage — matches noauth's "filter by foreign key"
    // pattern. Unfiltered readers (above) are intentionally kept; the merged
    // PendingApprovalsView (Phase 2) uses the unfiltered `getPendingRequests()`
    // and groups by signer at render time. Other unfiltered surfaces should
    // migrate to the `(for:)` variants in Task 7.

    static func getActivityLog(for signerPubkeyHex: String) -> [ActivityEntry] {
        getActivityLog().filter { $0.signerPubkeyHex == signerPubkeyHex }
    }

    static func getPendingRequests(for signerPubkeyHex: String) -> [PendingRequest] {
        getPendingRequests().filter { $0.signerPubkeyHex == signerPubkeyHex }
    }

    static func getConnectedClients(for signerPubkeyHex: String) -> [ConnectedClient] {
        getConnectedClients().filter { $0.signerPubkeyHex == signerPubkeyHex }
    }

    /// Count of distinct paired clients for a given signer pubkey. Used by
    /// the multi-mode picker to pre-flight the per-signer 5-pair cap.
    static func pairCountForSigner(_ signerPubkeyHex: String) -> Int {
        getConnectedClients(for: signerPubkeyHex).count
    }

    /// Note: argument label `forSigner:` (not `for:`) to disambiguate from
    /// the legacy single-arg `getClientPermissions(for: pubkey)` (which
    /// matches by client pubkey). Both `String` → Swift can't pick the
    /// right overload from the label `for:` alone. Kept this way until
    /// the legacy variant is deleted in a future task.
    static func getClientPermissions(forSigner signerPubkeyHex: String) -> [ClientPermissions] {
        getClientPermissions().filter { $0.signerPubkeyHex == signerPubkeyHex }
    }

    static func getClientPermissions(signer signerPubkeyHex: String, client clientPubkey: String) -> ClientPermissions? {
        getClientPermissions().first {
            $0.signerPubkeyHex == signerPubkeyHex && $0.pubkey == clientPubkey
        }
    }

    static func getPendingPairOps(for signerPubkeyHex: String) -> [PairOp] {
        getPendingPairOps().filter { $0.signerPubkeyHex == signerPubkeyHex }
    }

    // MARK: - Bunker Secrets (per-signer)
    //
    // Each account has its own bunker secret rotated independently. Stored
    // as `[signerPubkeyHex: secretHex]` under `bunkerSecretsKey`. Replaces
    // the legacy global `bunkerSecretKey` (still readable for one-shot
    // migration via the legacy-seed branch in `getBunkerSecret(for:)`).

    /// How long a sign-in secret works after it is made. A link that was
    /// copied, shown or pre-bound stops pairing after this, even unused.
    static let bunkerSecretTTL: TimeInterval = 600

    /// Returns the signer's current bunker secret, making a fresh one when
    /// there is none or it has expired (`bunkerSecretTTL`). A secret with no
    /// issue time (legacy, or the old global key) counts as expired: it is
    /// never inherited, because it could have been shared long ago.
    static func getBunkerSecret(for signerPubkeyHex: String, now: Date = Date()) -> String {
        locked {
            if let existing = bunkerSecretsDict()[signerPubkeyHex], !existing.isEmpty,
               let at = bunkerSecretIssuedDict()[signerPubkeyHex],
               now.timeIntervalSince1970 - at < bunkerSecretTTL, at <= now.timeIntervalSince1970 + 60 {
                return existing
            }
            return rotateBunkerSecret(for: signerPubkeyHex, now: now)
        }
    }

    /// When the signer's current secret stops working; nil when it has none.
    static func bunkerSecretExpiry(for signerPubkeyHex: String) -> Date? {
        guard let at = bunkerSecretIssuedDict()[signerPubkeyHex] else { return nil }
        return Date(timeIntervalSince1970: at + bunkerSecretTTL)
    }

    /// A new secret for the signer, valid for `bunkerSecretTTL`. Drops any
    /// pre-bind tied to the old one.
    @discardableResult
    static func rotateBunkerSecret(for signerPubkeyHex: String, now: Date = Date()) -> String {
        locked {
            var dict = bunkerSecretsDict()
            var issued = bunkerSecretIssuedDict()
            let secret = generateRandomHex(16)
            dict[signerPubkeyHex] = secret
            issued[signerPubkeyHex] = now.timeIntervalSince1970
            saveBunkerSecretsDict(dict)
            save(issued, forKey: bunkerSecretIssuedKey)
            var binds = preBindsDict()
            if binds.removeValue(forKey: signerPubkeyHex) != nil { save(binds, forKey: preBindsKey) }
            return secret
        }
    }

    enum SecretCheck: Equatable { case accepted, invalid, expired, boundToOtherClient }

    /// Checks a `connect` secret from `client` without using it up. Call it
    /// inside `locked` together with the pairing write and
    /// `rotateBunkerSecret`, so two connects can't both pass on one secret.
    static func checkBunkerSecret(_ provided: String, signer signerPubkeyHex: String,
                                  client clientPubkey: String, now: Date = Date()) -> SecretCheck {
        locked {
            guard !provided.isEmpty,
                  let current = bunkerSecretsDict()[signerPubkeyHex], !current.isEmpty,
                  constantTimeEqual(provided, current) else { return .invalid }
            guard let at = bunkerSecretIssuedDict()[signerPubkeyHex],
                  now.timeIntervalSince1970 - at < bunkerSecretTTL else { return .expired }
            if let bind = preBindsDict()[signerPubkeyHex], bind.secret == current,
               bind.expiresAt > now.timeIntervalSince1970, bind.client != clientPubkey.lowercased() {
                return .boundToOtherClient
            }
            return .accepted
        }
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    // MARK: - Pre-bind (spec §1.1)
    //
    // Scan/Paste of `meshign://connect?client=<hex>` stores a PENDING bind,
    // not a pairing: {client, secret, expiry}. The signer's secret is fresh
    // and works for that client only until it expires; the client still has
    // to `connect` with it. Nothing is granted before that connect.

    struct PreBind: Codable, Equatable {
        let client: String
        let secret: String
        let expiresAt: Double
    }

    enum PreBindOutcome: Equatable { case bound, alreadyPaired, capReached }

    private static let preBindsKey = "fipsPreBinds"
    private static let bunkerSecretIssuedKey = "bunkerSecretsIssuedAt"

    /// Binds a fresh secret to `client` for `signer`. Returns the secret in
    /// the outcome's link via `getBunkerSecret` (same value until it expires).
    @discardableResult
    static func preBind(client clientPubkey: String, signer signerPubkeyHex: String,
                        now: Date = Date()) -> PreBindOutcome {
        locked {
            let client = clientPubkey.lowercased()
            if getClientPermissions(signer: signerPubkeyHex, client: client) != nil { return .alreadyPaired }
            if getConnectedClients(for: signerPubkeyHex).count >= Account.maxClientsPerAccount { return .capReached }
            let secret = rotateBunkerSecret(for: signerPubkeyHex, now: now)
            var binds = preBindsDict()
            binds[signerPubkeyHex] = PreBind(client: client, secret: secret,
                                             expiresAt: now.timeIntervalSince1970 + bunkerSecretTTL)
            save(binds, forKey: preBindsKey)
            return .bound
        }
    }

    /// The signer's live pre-bind, if one is pending and not expired.
    static func pendingPreBind(for signerPubkeyHex: String, now: Date = Date()) -> PreBind? {
        guard let bind = preBindsDict()[signerPubkeyHex],
              bind.expiresAt > now.timeIntervalSince1970,
              bind.secret == bunkerSecretsDict()[signerPubkeyHex] else { return nil }
        return bind
    }

    private static func preBindsDict() -> [String: PreBind] {
        load(forKey: preBindsKey) ?? [:]
    }

    private static func bunkerSecretIssuedDict() -> [String: Double] {
        load(forKey: bunkerSecretIssuedKey) ?? [:]
    }

    private static func bunkerSecretsDict() -> [String: String] {
        load(forKey: SharedConstants.bunkerSecretsKey) ?? [:]
    }

    private static func saveBunkerSecretsDict(_ dict: [String: String]) {
        save(dict, forKey: SharedConstants.bunkerSecretsKey)
    }

    // MARK: - Paired Clients (legacy migration only)
    //
    // The `pairedClientsKey` UserDefaults set was the pre-V2 way to track
    // paired clients. Superseded by ClientPermissions (V2). The only
    // remaining caller is `migrateIfNeeded()` below, which reads the
    // legacy set on first launch after the V2 update and converts each
    // entry to a ClientPermissions row. Privatized in Task 4 — no
    // external surface.
    private static func getPairedClients() -> Set<String> {
        Set(defaults.stringArray(forKey: SharedConstants.pairedClientsKey) ?? [])
    }

    private static func generateRandomHex(_ byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Client Permissions

    static func getClientPermissions() -> [ClientPermissions] {
        load(forKey: SharedConstants.clientPermissionsKey) ?? []
    }

    /// Returns the FIRST ClientPermissions row matching the client pubkey,
    /// regardless of which signer it's paired with. Multi-account caveat:
    /// in true multi-account scenarios, the same client pubkey may have
    /// rows under multiple signers, and this returns whichever appears
    /// first in storage — which is non-deterministic. Use
    /// `getClientPermissions(signer:client:)` (Task 4) when the signer
    /// scope is known.
    ///
    /// Phase 1 callers (NSE, banner, view rows) still use this variant
    /// because the migrated single-account user has only one row per
    /// client pubkey, so the result is unambiguous. Task 7 + follow-up
    /// passes update these callers to the scoped variant.
    static func getClientPermissions(for pubkey: String) -> ClientPermissions? {
        getClientPermissions().first { $0.pubkey == pubkey }
    }

    /// Save a permissions row, matching for replacement on the composite
    /// `(signerPubkeyHex, pubkey)` key. Legacy rows with empty
    /// `signerPubkeyHex` are matched the same way (composite still works
    /// — empty signer matches empty signer). Without composite matching,
    /// the same client paired with two signers would clobber across.
    static func saveClientPermissions(_ permissions: ClientPermissions) {
        locked {
            var all = getClientPermissions()
            if let idx = all.firstIndex(where: {
                $0.signerPubkeyHex == permissions.signerPubkeyHex && $0.pubkey == permissions.pubkey
            }) {
                all[idx] = permissions
            } else {
                all.append(permissions)
            }
            save(all, forKey: SharedConstants.clientPermissionsKey)
            logger.notice("[Storage] saveClientPermissions: signer=\(permissions.signerPubkeyHex.prefix(8), privacy: .public) client=\(permissions.pubkey.prefix(8), privacy: .public) trust=\(permissions.trustLevel.rawValue, privacy: .public)")
        }
    }

    /// Scoped variant — removes ONE specific (signer, client) pair without
    /// touching other signers' rows for the same client. Replaces the
    /// pre-Task-4 single-arg `removeClientPermissions(for: pubkey)` which
    /// would clobber across signers.
    static func removeClientPermissions(signer signerPubkeyHex: String, client clientPubkey: String) {
        locked {
            var all = getClientPermissions()
            all.removeAll {
                $0.signerPubkeyHex == signerPubkeyHex && $0.pubkey == clientPubkey
            }
            save(all, forKey: SharedConstants.clientPermissionsKey)
            // Also remove the corresponding ConnectedClient row (legacy parity
            // with pre-Task-4 `unpairClient(_:)`, scoped here to the matching
            // signer).
            var clients = getConnectedClients()
            clients.removeAll {
                $0.signerPubkeyHex == signerPubkeyHex && $0.pubkey == clientPubkey
            }
            save(clients, forKey: SharedConstants.connectedClientsKey)
            logger.notice("[Storage] removeClientPermissions: signer=\(signerPubkeyHex.prefix(8), privacy: .public) client=\(clientPubkey.prefix(8), privacy: .public)")
        }
    }

    /// Clear all of a single signer's ClientPermissions and ConnectedClient
    /// rows. Replaces the pre-Task-4 global `unpairAllClients()` which
    /// nuked the legacy `pairedClientsKey` set across all signers — the
    /// multi-account `deleteAccount` (Task 5) MUST NOT call the global
    /// variant; it calls this scoped form instead.
    static func unpairAllClients(for signerPubkeyHex: String) {
        locked {
            var perms = getClientPermissions()
            let beforeP = perms.count
            perms.removeAll { $0.signerPubkeyHex == signerPubkeyHex }
            save(perms, forKey: SharedConstants.clientPermissionsKey)

            var clients = getConnectedClients()
            let beforeC = clients.count
            clients.removeAll { $0.signerPubkeyHex == signerPubkeyHex }
            save(clients, forKey: SharedConstants.connectedClientsKey)

            logger.notice("[Storage] unpairAllClients(for: \(signerPubkeyHex.prefix(8), privacy: .public)) perms=\(beforeP)→\(perms.count) clients=\(beforeC)→\(clients.count)")
        }
    }

    // MARK: - NIP-44 v3 permissions schema migration

    /// Current permissions-schema version. v3 adds per-(method, kind, scope?)
    /// grants on ClientPermissions. See `migrateToV3PermissionsSchemaIfNeeded`
    /// for the wipe-and-rebuild policy resolved 2026-06-02.
    static let currentPermissionsSchemaVersion: Int = 3

    /// One-time wipe of ClientPermissions on first launch after v3 ships.
    ///
    /// Rationale (BACKLOG NIP-44 v3 "permission migration RESOLVED"):
    /// the perpetual two-code-path tax of a parallel v2/v3 permission
    /// schema isn't justified at Clave's user-count. Wipe-and-rebuild
    /// instead. Users re-grant permissions naturally on the next request
    /// from each paired app; the approval UI shows a one-time explainer
    /// card on next launch (gated by `needsV3ExplainerCardKey`).
    ///
    /// What this DOES wipe:
    ///   - All ClientPermissions rows (trust levels, kind overrides,
    ///     method grants, the new v3KindScopePermissions field)
    ///
    /// What this does NOT touch:
    ///   - Accounts (Keychain-stored nsecs)
    ///   - ConnectedClients (the pair-connection metadata: pubkeys, names,
    ///     relays, lastSeen) — pairings stay alive, only the GRANTS get
    ///     reset. Users keep their app connections.
    ///   - Bunker secrets, APNs device token, proxy registrations
    ///   - Pending requests, activity log
    ///
    /// Idempotent: returns early once the stored schema version is
    /// `>= currentPermissionsSchemaVersion`.
    static func migrateToV3PermissionsSchemaIfNeeded() {
        let storedVersion = defaults.integer(forKey: SharedConstants.permissionsSchemaVersionKey)
        guard storedVersion < currentPermissionsSchemaVersion else { return }

        let perms = getClientPermissions()
        let beforeCount = perms.count

        // Wipe by removing the key entirely. Next read returns []
        // (getClientPermissions handles nil data gracefully). This is
        // simpler than `save([])` and produces a smaller UserDefaults
        // footprint on the recently-fresh-installed user.
        defaults.removeObject(forKey: SharedConstants.clientPermissionsKey)
        defaults.set(currentPermissionsSchemaVersion, forKey: SharedConstants.permissionsSchemaVersionKey)
        defaults.set(true, forKey: SharedConstants.needsV3ExplainerCardKey)

        logger.notice("[Storage] migrateToV3PermissionsSchemaIfNeeded: wiped \(beforeCount) ClientPermissions rows (storedVersion=\(storedVersion) → \(currentPermissionsSchemaVersion))")
    }

    /// Reads the one-time explainer-card flag set by the v3 migration.
    /// UI consumers should call `clearV3ExplainerCardFlag()` once the
    /// user has acknowledged the card so it doesn't redisplay on every
    /// app launch.
    static func needsV3ExplainerCard() -> Bool {
        defaults.bool(forKey: SharedConstants.needsV3ExplainerCardKey)
    }

    /// Clears the v3 explainer-card flag — called after the user
    /// dismisses the explainer card in the UI.
    static func clearV3ExplainerCardFlag() {
        defaults.set(false, forKey: SharedConstants.needsV3ExplainerCardKey)
    }

    /// Sets the v3 explainer-card flag back to true — used by the
    /// developer-settings re-show toggle so QA can verify the card
    /// renders correctly without having to redo the schema migration.
    /// Normal user-facing code never needs this; the flag is set by
    /// `migrateToV3PermissionsSchemaIfNeeded` and cleared by the card.
    static func setNeedsV3ExplainerCard() {
        defaults.set(true, forKey: SharedConstants.needsV3ExplainerCardKey)
    }

    /// Migrate legacy paired clients to ClientPermissions (one-time, on first launch after update)
    static func migrateIfNeeded() {
        // Skip if already migrated (clientPermissions key exists with data)
        if defaults.data(forKey: SharedConstants.clientPermissionsKey) != nil {
            return
        }
        let paired = getPairedClients()
        guard !paired.isEmpty else { return }

        let existingClients = getConnectedClients()
        var migrated: [ClientPermissions] = []

        for pubkey in paired {
            let existing = existingClients.first { $0.pubkey == pubkey }
            let permissions = ClientPermissions(
                pubkey: pubkey,
                trustLevel: .medium,
                kindOverrides: [:],
                methodPermissions: ClientPermissions.defaultMethodPermissions,
                name: existing?.name,
                url: nil,
                imageURL: nil,
                connectedAt: existing?.firstSeen ?? Date().timeIntervalSince1970,
                lastSeen: existing?.lastSeen ?? Date().timeIntervalSince1970,
                requestCount: existing?.requestCount ?? 0
            )
            migrated.append(permissions)
        }

        save(migrated, forKey: SharedConstants.clientPermissionsKey)
        logger.notice("[Storage] Migrated \(migrated.count) paired clients to ClientPermissions")
    }

    /// Scoped variant — update lastSeen and requestCount for the
    /// (signer, client) pair after a successful request. Replaces the
    /// pre-Task-4 `touchClient(pubkey:)` which matched by client only and
    /// could touch the wrong signer's row in multi-account scenarios.
    /// Caller (LightSigner.swift:564) derives the signer from
    /// `LightEvent.pubkeyHex(from: privateKey)` once per request.
    ///
    /// Runs under `locked`, the same lock unpair takes, so it re-reads the
    /// list inside the lock: a touch from the tunnel can't write back a row
    /// the app removed a moment before (audit #4).
    static func touchClient(pubkey: String, signer signerPubkeyHex: String) {
        locked {
            guard var perms = getClientPermissions(signer: signerPubkeyHex, client: pubkey) else { return }
            perms.lastSeen = Date().timeIntervalSince1970
            perms.requestCount += 1
            saveClientPermissions(perms)
        }
    }

    // MARK: - Last contact-list snapshot (kind:3 diff, per-signer)
    //
    // CRITICAL CORRECTNESS FIX from PR #19 in multi-account context: a
    // single global key would corrupt across accounts (account A's
    // snapshot diff'd against account B's new kind:3 → wildly wrong
    // follow summaries). Stored as
    // `[signerPubkeyHex: sortedPubkeys]` under `lastContactSetsKey`.

    /// The most-recently-signed kind:3 contact-list pubkey set for this
    /// signer, or nil if no kind:3 has been signed yet for this account.
    /// Used by `ActivitySummary` to compute add/remove diffs.
    static func getLastContactSet(for signerPubkeyHex: String) -> Set<String>? {
        let dict = lastContactSetsDict()
        guard let arr = dict[signerPubkeyHex] else { return nil }
        return Set(arr)
    }

    /// Replace this signer's snapshot with the given pubkey set. Stored
    /// as a sorted array per-signer for stable serialization. Pass `nil`
    /// to clear that signer's entry (other signers' entries unaffected).
    static func saveLastContactSet(_ set: Set<String>?, for signerPubkeyHex: String) {
        var dict = lastContactSetsDict()
        if let set {
            dict[signerPubkeyHex] = Array(set).sorted()
        } else {
            dict.removeValue(forKey: signerPubkeyHex)
        }
        saveLastContactSetsDict(dict)
    }

    private static func lastContactSetsDict() -> [String: [String]] {
        load(forKey: SharedConstants.lastContactSetsKey) ?? [:]
    }

    private static func saveLastContactSetsDict(_ dict: [String: [String]]) {
        save(dict, forKey: SharedConstants.lastContactSetsKey)
    }

    // MARK: - Per-signer register timestamps
    //
    // Each account registers with the proxy independently. Throttle +
    // cooldown for `AppState.ensureRegisteredFresh` are tracked
    // per-signer here. Stored as
    // `[signerPubkeyHex: ["succeeded": ts, "failed": ts]]` under
    // `lastRegisterTimesKey`. Replaces the legacy global
    // `lastRegisterSucceededAtKey` / `lastRegisterFailedAtKey`.

    static func getLastRegisterSucceededAt(for signerPubkeyHex: String) -> Double? {
        registerTimesDict()[signerPubkeyHex]?["succeeded"]
    }

    static func setLastRegisterSucceededAt(_ ts: Double, for signerPubkeyHex: String) {
        var dict = registerTimesDict()
        var inner = dict[signerPubkeyHex] ?? [:]
        inner["succeeded"] = ts
        dict[signerPubkeyHex] = inner
        saveRegisterTimesDict(dict)
    }

    static func getLastRegisterFailedAt(for signerPubkeyHex: String) -> Double? {
        registerTimesDict()[signerPubkeyHex]?["failed"]
    }

    static func setLastRegisterFailedAt(_ ts: Double, for signerPubkeyHex: String) {
        var dict = registerTimesDict()
        var inner = dict[signerPubkeyHex] ?? [:]
        inner["failed"] = ts
        dict[signerPubkeyHex] = inner
        saveRegisterTimesDict(dict)
    }

    private static func registerTimesDict() -> [String: [String: Double]] {
        load(forKey: SharedConstants.lastRegisterTimesKey) ?? [:]
    }

    private static func saveRegisterTimesDict(_ dict: [String: [String: Double]]) {
        save(dict, forKey: SharedConstants.lastRegisterTimesKey)
    }

    // MARK: - Per-event-id dedupe (cross-process via app-group UserDefaults)
    //
    // Used by LightSigner.handleRequest to short-circuit duplicate processing
    // when both NSE and the foreground app's WebSocket sub catch the same event.
    //
    // Lossy semantics across processes are acceptable: occasional double-publish
    // is harmless because NIP-46 clients dedupe responses by `id`. Within one
    // process, the lock ensures atomic check-and-insert.
    //
    // Audit D.1.1: insertion-ordered ring buffer (200 entries) + age bound
    // (60s based on event.created_at). Replaces the prior Set + .suffix(50)
    // logic that was duplicated inline in Clave/ClaveApp.swift and
    // ClaveNSE/NotificationService.swift; those call sites are removed once
    // LightSigner becomes the single dedupe choke point.

    enum ProcessedStatus { case markedNew, alreadyProcessed }

    /// The FIPS door takes events up to ±`requestMaxSkew` s from now
    /// (`FipsBunkerDoor.maxSkew`; change both together).
    static let requestMaxSkew: Double = 120
    /// Audit round 2, N1: an id is kept for at least 2 × the door's skew, so
    /// a request can't be replayed while the door would still take it. The
    /// cap is the door's own `seenIds` size, so a junk flood that flushes
    /// the door's list doesn't flush this one first.
    static let processedEventIDsCap = 1024
    static let processedEventIDsAgeWindow: Double = 2 * requestMaxSkew  // seconds

    #if DEBUG
    nonisolated(unsafe) private static var processedEventIDsKeyOverride: String?
    static func _setProcessedEventIDsKeyForTesting(_ key: String) { processedEventIDsKeyOverride = key }
    static func _resetProcessedEventIDsKeyForTesting() { processedEventIDsKeyOverride = nil }
    #endif

    private static var processedEventIDsKey: String {
        #if DEBUG
        return processedEventIDsKeyOverride ?? "processedEventIDs"
        #else
        return "processedEventIDs"
        #endif
    }

    private static let processedEventIDsLock = NSLock()  // intra-process only

    /// Stored format: array of `"<eventId>:<createdAt>"` strings, insertion order
    /// preserved by Array semantics. Cross-process races may produce duplicate
    /// inserts; NIP-46 client-side id-match handles the resulting double-response.
    static func markEventProcessed(eventId: String, createdAt: Double) -> ProcessedStatus {
        processedEventIDsLock.lock()
        defer { processedEventIDsLock.unlock() }

        let now = Date().timeIntervalSince1970
        var entries = defaults.stringArray(forKey: processedEventIDsKey) ?? []

        // Age-based eviction sweep on every call (cheap — bounded list).
        entries = entries.filter { entry in
            let parts = entry.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let ts = Double(parts[1]) else { return false }
            return (now - ts) <= processedEventIDsAgeWindow
        }

        // Check if eventId already present.
        let prefix = "\(eventId):"
        if entries.contains(where: { $0.hasPrefix(prefix) }) {
            // Refresh storage with the post-eviction list (may have changed).
            defaults.set(entries, forKey: processedEventIDsKey)
            return .alreadyProcessed
        }

        // Insert.
        entries.append("\(eventId):\(createdAt)")
        if entries.count > processedEventIDsCap {
            entries.removeFirst(entries.count - processedEventIDsCap)
        }
        defaults.set(entries, forKey: processedEventIDsKey)
        return .markedNew
    }

    // MARK: - Pending-requests change broadcast

    /// Posts an in-process NotificationCenter event so the main app's UI can
    /// refresh without waiting for scenePhase or onAppear. Posted from
    /// queue/remove/clear so any code path that mutates the pending-requests
    /// list triggers a UI update.
    ///
    /// In-process only: NSE and the main app are separate processes, so this
    /// notification does NOT cross between them. The main app picks up
    /// NSE-side writes via the MainTabView scenePhase observer when the app
    /// foregrounds (UserDefaults state is persistent across the process
    /// boundary; only the wake-up signal is missing). Within the main app
    /// process (L1 foreground sub, ApprovalSheet approve/deny, AppState),
    /// this notification gives the UI an immediate refresh signal.
    private static func postPendingRequestsUpdated() {
        NotificationCenter.default.post(name: .pendingRequestsUpdated, object: nil)
    }

    // MARK: - Cross-process lock
    //
    // The signer's lists live in the Keychain and are read, changed and
    // written whole. Until F2/M4 the FIPS Node tunnel wrote them too; now
    // only Meshign does, but the lock stays (an NSLock covers one process,
    // and the NSE is another). `locked` adds a lock item in the Keychain
    // group: SecItemAdd is atomic, so only one process holds it. A holder
    // that died leaves it behind, so a lock older than `lockStaleAfter` is
    // broken. Breaking matches the stale item's own token (kept in
    // kSecAttrGeneric, which a delete query can match), so a fresh lock
    // another process took meanwhile is never deleted (audit round 2).
    // If the Keychain lock can't be had, `locked` still runs the body under
    // the in-process lock (never deadlock the signer), but `lockedStrict`
    // refuses: the connect gate uses it and must not fail open.

    static let lockStaleAfter: TimeInterval = 3
    private static let lockService = "dev.nostr.clavefips.lock"
    private static let lockAccount = "storage"
    private static let processLock = NSRecursiveLock()
    nonisolated(unsafe) private static var lockDepth = 0       // under processLock
    nonisolated(unsafe) private static var lockToken: Data?     // under processLock

    /// Runs `body` while holding the storage lock in this process and in
    /// every other process that shares the Keychain group. Re-entrant.
    /// If the cross-process lock can't be had, `body` runs anyway under the
    /// in-process lock; use `lockedStrict` where that must not happen.
    nonisolated static func locked<T>(_ body: () throws -> T) rethrows -> T {
        processLock.lock()
        defer { processLock.unlock() }
        if lockDepth == 0 { lockToken = acquireKeychainLock() }
        lockDepth += 1
        defer {
            lockDepth -= 1
            if lockDepth == 0, let t = lockToken { releaseKeychainLock(t); lockToken = nil }
        }
        return try body()
    }

    /// Like `locked`, but returns nil without running `body` when the
    /// cross-process lock isn't held (it timed out under contention, or the
    /// Keychain can't be used). Fails closed.
    nonisolated static func lockedStrict<T>(_ body: () throws -> T) rethrows -> T? {
        try locked {
            guard lockToken != nil else {
                logger.error("[Storage] cross-process lock not held; refusing")
                return nil
            }
            return try body()
        }
    }

    nonisolated private static func lockQuery() -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: lockService,
            kSecAttrAccount as String: lockAccount,
        ]
        return q
    }

    /// The lock item's value (and kSecAttrGeneric): 8 bytes of time (ms
    /// since 1970) + 16 random.
    nonisolated private static func acquireKeychainLock() -> Data? {
        var rnd = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &rnd)
        let deadline = Date().addingTimeInterval(lockStaleAfter * 2)
        while true {
            var ms = UInt64(Date().timeIntervalSince1970 * 1000).bigEndian
            let token = Data(bytes: &ms, count: 8) + Data(rnd)
            var add = lockQuery()
            add[kSecValueData as String] = token
            add[kSecAttrGeneric as String] = token
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let st = SecItemAdd(add as CFDictionary, nil)
            if st == errSecSuccess { return token }
            guard st == errSecDuplicateItem else {
                logger.error("[Storage] lock unavailable (\(st)); in-process lock only")
                return nil
            }
            if let held = readLockItem(), held.value.count >= 8 {
                let heldMs = held.value.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                let age = Date().timeIntervalSince1970 - Double(heldMs) / 1000
                if age > lockStaleAfter || age < -lockStaleAfter {
                    logger.notice("[Storage] breaking stale lock (age \(age, format: .fixed(precision: 1))s)")
                    breakStaleLock(held)
                    continue
                }
            }
            if Date() > deadline {
                logger.error("[Storage] lock wait timed out; in-process lock only")
                return nil
            }
            usleep(2_000)
        }
    }

    /// Deletes the lock item only if it is still the one judged stale. The
    /// match on kSecAttrGeneric is part of the delete itself, so another
    /// process that broke the same stale lock and took a fresh one keeps it.
    /// An item with no kSecAttrGeneric was written by an older build, which
    /// never matches by token; it is deleted as before.
    nonisolated private static func breakStaleLock(_ held: (value: Data, generic: Data?)) {
        var q = lockQuery()
        if let g = held.generic { q[kSecAttrGeneric as String] = g }
        SecItemDelete(q as CFDictionary)
    }

    nonisolated private static func readLockItem() -> (value: Data, generic: Data?)? {
        var q = lockQuery()
        q[kSecReturnData as String] = true
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let dict = out as? [String: Any],
              let value = dict[kSecValueData as String] as? Data else { return nil }
        return (value, dict[kSecAttrGeneric as String] as? Data)
    }

    /// Removes the lock item only if it is still ours (it may have been
    /// broken as stale and taken by another process). The token match is
    /// in the delete query, so there is no gap between check and delete.
    nonisolated private static func releaseKeychainLock(_ token: Data) {
        var q = lockQuery()
        q[kSecAttrGeneric as String] = token
        SecItemDelete(q as CFDictionary)
    }

    #if DEBUG
    /// Tests: plant a lock item as another process would.
    /// `legacy`: no kSecAttrGeneric, as an older build writes it.
    /// Returns the token planted.
    @discardableResult
    static func _plantLockForTesting(ageSeconds: TimeInterval, legacy: Bool = false, fill: UInt8 = 7) -> Data {
        SecItemDelete(lockQuery() as CFDictionary)
        var ms = UInt64((Date().timeIntervalSince1970 - ageSeconds) * 1000).bigEndian
        let token = Data(bytes: &ms, count: 8) + Data(repeating: fill, count: 16)
        var add = lockQuery()
        add[kSecValueData as String] = token
        if !legacy { add[kSecAttrGeneric as String] = token }
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
        return token
    }
    /// Re-stamps the lock item in place as a live holder would (no gap in
    /// which another process could add its own).
    static func _refreshLockForTesting(fill: UInt8) {
        var ms = UInt64(Date().timeIntervalSince1970 * 1000).bigEndian
        let token = Data(bytes: &ms, count: 8) + Data(repeating: fill, count: 16)
        SecItemUpdate(lockQuery() as CFDictionary,
                      [kSecValueData as String: token, kSecAttrGeneric as String: token] as CFDictionary)
    }
    static func _removeLockForTesting() { SecItemDelete(lockQuery() as CFDictionary) }
    static var _lockItemExistsForTesting: Bool { readLockItem() != nil }
    static var _lockItemValueForTesting: Data? { readLockItem()?.value }
    /// Runs the stale-break step on `stale` as a racing process would after
    /// it read that item.
    static func _breakStaleLockForTesting(_ stale: Data) { breakStaleLock((stale, stale)) }
    static var _holdsCrossProcessLockForTesting: Bool { processLock.lock(); defer { processLock.unlock() }; return lockToken != nil }
    #endif

    // MARK: - Helpers

    /// Keys whose writes change what Home, Apps and Activity show.
    private static let signerDataKeys: Set<String> = [
        SharedConstants.activityLogKey,
        SharedConstants.connectedClientsKey,
        SharedConstants.clientPermissionsKey,
        repairOffersKey,
    ]

    private static func save<T: Encodable>(_ value: T, forKey key: String) {
        do {
            let data = try JSONEncoder().encode(value)
            defaults.set(data, forKey: key)
            if signerDataKeys.contains(key) {
                Task { @MainActor in SignerStorageChange.note() }
            }
            logger.notice("[Storage] save OK: \(key, privacy: .public) (\(data.count) bytes)")
        } catch {
            logger.error("[Storage] save FAILED: \(key, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
        }
    }

    private static func load<T: Decodable>(forKey key: String) -> T? {
        guard let data = defaults.data(forKey: key) else {
            logger.notice("[Storage] load: \(key, privacy: .public) — no data")
            return nil
        }
        do {
            let value = try JSONDecoder().decode(T.self, from: data)
            return value
        } catch {
            logger.error("[Storage] load FAILED: \(key, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}

// Defined in Shared/ so both NSE and the main app reference the same name.
// Currently only posted in-process (see SharedStorage.postPendingRequestsUpdated).
extension Notification.Name {
    static let pendingRequestsUpdated = Notification.Name("pendingRequestsUpdated")
}

extension Notification.Name {
    /// Posted (on main, at most every 0.2 s) after this process writes the
    /// activity log or the paired apps. Issue 33: the door and other paths
    /// write without posting `.signingCompleted`, so Home's counters lagged
    /// the Apps list.
    static let signerStorageChanged = Notification.Name("signerStorageChanged")
}

/// Coalesces storage writes into one `.signerStorageChanged` post: a single
/// request writes the log and touches its app row back to back.
@MainActor
enum SignerStorageChange {
    private static var scheduled = false

    static func note() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated {
                scheduled = false
                NotificationCenter.default.post(name: .signerStorageChanged, object: nil)
            }
        }
    }
}
