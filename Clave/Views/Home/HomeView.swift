import SwiftUI

struct HomeView: View {
    @Environment(AppState.self) private var appState
    @State private var clients: [ClientPermissions] = []
    @State private var activityLog: [ActivityEntry] = []
    @State private var repairOffers: [SharedStorage.RepairOffer] = []
    @State private var clientToUnpair: ClientPermissions?
    @State private var showAddAccountSheet = false
    @State private var showAccountCapAlert = false
    @State private var showInboxSheet = false
    @State private var navigationPath = NavigationPath()
    @State private var deeplinkApprovalURI: NostrConnectParser.ParsedURI?
    @State private var deeplinkAccountChoiceURI: NostrConnectParser.ParsedURI?
    @State private var deeplinkError: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var mesh = FipsMeshStore.shared
    @State private var node = FipsSignerNode.shared

    #if DEBUG
    /// Test hook: the paired and signed-today counters as this view shows them.
    static var onCountersShown: (([Int]) -> Void)?
    #endif

    private var signedTodayCount: Int {
        let startOfDay = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        return activityLog.filter { $0.status == "signed" && $0.timestamp >= startOfDay }.count
    }

    /// Drives the "Pending" stat card and the bell badge. Reads the
    /// freshness-filtered count from AppState so stale (>5 min) requests
    /// don't inflate the surface.
    private var pendingCount: Int {
        appState.pendingApprovalQueueDepth
    }


    var body: some View {
        NavigationStack(path: $navigationPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    NightTopline { inboxButton }
                        .padding(.top, 8)
                    if appState.accounts.count > 1 {
                        AccountStripView(onAddTapped: handleAddAccountTap)
                            .padding(.top, 12)
                    }
                    hero
                        .padding(.top, 22)
                    FipsStatusRow(status: FipsHomeStatus(node.state))
                        .padding(.top, 18)
                    #if os(macOS)
                    MacDoorNotice()
                    #endif
                    SignerModeRow()
                        .padding(.top, 12)
                    ForEach(repairOffers) { offer in
                        RepairOfferCard(offer: offer) { refreshData() }
                            .padding(.top, 18)
                    }
                    NightStats(items: [
                        .init(value: "\(clients.count)", label: clients.count == 1 ? "app paired" : "apps paired"),
                        .init(value: "\(signedTodayCount)", label: "signed today"),
                        .init(value: meshPeersValue, label: "mesh peers"),
                    ])
                    #if DEBUG
                    .onChange(of: [clients.count, signedTodayCount], initial: true) { _, shown in
                        Self.onCountersShown?(shown)
                    }
                    #endif
                    .padding(.top, 18)
                    activityThread
                        .padding(.top, 22)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
            .nightPage()
            .toolbar(.hidden, for: .navigationBar)
            .task {
                mesh.startPolling()
                await node.start()
            }
            .refreshable {
                refreshData()
                await appState.refreshAllProfiles()
            }
            .onAppear {
                refreshData()
                appState.fetchProfilesForAllAccountsIfNeeded()
                // Drain a connect URI that was set BEFORE this view mounted —
                // the brand-new-user onboarding replay (promotion sets
                // pendingNostrconnectURI as ContentView flips to MainTabView)
                // and cold-launch deeplinks. `.onChange` never fires for a
                // value already present at first mount, so without this the
                // replay would be silently lost. Presenting clears the value,
                // so the onChange path below can't double-present it.
                presentPendingConnectIfNeeded()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { refreshData() }
            }
            // Bug H fix: refresh clients + activity when the user switches
            // account via the strip pills. Without this, the npub label
            // (read directly from appState.currentAccount) updates correctly
            // but the @State `clients` and `activityLog` arrays were only
            // reloaded by refreshData() — which fired on appear / scenePhase
            // / signingCompleted but never on currentAccount change.
            .onChange(of: appState.currentAccount?.pubkeyHex) { _, _ in
                refreshData()
            }
            .onChange(of: appState.pendingDetailPubkey) { _, newValue in
                if let pubkey = newValue {
                    navigationPath.append(AccountNavTarget.detail(pubkey: pubkey))
                    appState.pendingDetailPubkey = nil
                }
            }
            .onChange(of: appState.pendingNostrconnectURI?.id) { _, _ in
                presentPendingConnectIfNeeded()
            }
            .onChange(of: appState.pendingDeeplinkAccountChoice?.id) { _, _ in
                if let uri = appState.pendingDeeplinkAccountChoice {
                    deeplinkAccountChoiceURI = uri
                    appState.pendingDeeplinkAccountChoice = nil
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .signingCompleted)) { _ in
                refreshData()
            }
            .onReceive(NotificationCenter.default.publisher(for: .signerStorageChanged)) { _ in
                refreshData()
            }
            .navigationDestination(for: AccountNavTarget.self) { target in
                switch target {
                case .detail(let pubkey):
                    AccountDetailView(pubkeyHex: pubkey)
                }
            }
            .sheet(isPresented: $showAddAccountSheet) {
                AddAccountSheet()
            }
            .sheet(isPresented: $showInboxSheet) {
                InboxView()
            }
            .sheet(item: $deeplinkAccountChoiceURI) { uri in
                ConnectAccountPicker(mode: .single, parsedURI: uri) { pubkeys in
                    guard let pubkey = pubkeys.first else { return }
                    appState.deeplinkBoundAccount = pubkey
                    let captured = uri
                    deeplinkAccountChoiceURI = nil  // dismiss picker first
                    DispatchQueue.main.async {
                        // Defer approval sheet present to the next run loop so the
                        // picker dismiss animation completes before the new sheet
                        // tries to present (SwiftUI sheet-chain race fix).
                        deeplinkApprovalURI = captured
                    }
                }
            }
            .sheet(item: $deeplinkApprovalURI) { uri in
                // Resolve the bound signer for the deeplink path. Auto-skip
                // (1 account) leaves deeplinkBoundAccount nil; fall back to
                // the current account so ApprovalSheet's in-sheet handshake
                // has a non-empty signer set. If both are nil
                // (zero-account device — shouldn't reach this sheet) the
                // empty array propagates and handleNostrConnect throws
                // ClaveError.noSignerKey, which the in-sheet runHandshake
                // converts to an all-failure result.
                let bound = appState.deeplinkBoundAccount
                    ?? appState.currentAccount?.pubkeyHex
                ApprovalSheet(
                    parsedURI: uri,
                    boundAccountPubkeys: bound.map { [$0] } ?? []
                ) { result in
                    // Task 10 contract: ApprovalSheet now runs the handshake
                    // internally. Parent just routes the outcome. Deeplink
                    // flow is always single-mode (one bound account), so
                    // isPartialFailure is impossible — only isAllSuccess /
                    // isAllFailure.
                    deeplinkApprovalURI = nil
                    appState.deeplinkBoundAccount = nil
                    if result.isAllFailure {
                        deeplinkError = result.failed.first?.errorMessage ?? "Unknown error"
                    }
                }
            }
            .alert("Connection Failed", isPresented: .init(
                get: { deeplinkError != nil },
                set: { if !$0 { deeplinkError = nil } }
            )) {
                Button("OK") { deeplinkError = nil }
            } message: {
                Text(deeplinkError ?? "Unknown error")
            }
            .alert("Account limit reached", isPresented: $showAccountCapAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(AccountError.accountCapReached.errorDescription ?? "")
            }
            .alert(swipeUnpairAlertTitle, isPresented: Binding(
                get: { clientToUnpair != nil },
                set: { if !$0 { clientToUnpair = nil } }
            )) {
                Button("Unpair", role: .destructive) {
                    if let client = clientToUnpair {
                        withAnimation {
                            // Task 4: scoped variant — removes only this
                            // (signer, client) pair, never another account's
                            // row for the same client. Phase 1 = single
                            // account in field, so currentAccount.pubkeyHex
                            // is unambiguous.
                            SharedStorage.removeClientPermissions(
                                signer: appState.signerPubkeyHex,
                                client: client.pubkey
                            )
                            refreshData()
                        }
                    }
                    clientToUnpair = nil
                }
                Button("Cancel", role: .cancel) {
                    clientToUnpair = nil
                }
            } message: {
                Text("This connection will no longer be able to sign for this account.")
            }
        }
        .animation(.easeInOut(duration: 0.3), value: appState.currentAccount?.pubkeyHex)
    }

    // MARK: - Night Vault pieces

    private var inboxButton: some View {
        Button {
            showInboxSheet = true
        } label: {
            Image(systemName: pendingCount > 0 ? "bell.badge.fill" : "bell")
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(pendingCount > 0 ? NV.amber : NV.silver.opacity(0.7))
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel(pendingCount > 0 ? "Pending requests: \(pendingCount)" : "Pending requests")
    }

    private var meshPeersValue: String {
        let s = mesh.status
        guard s.reachability == .running, s.peerFeed else { return "–" }
        return "\(s.linkedCount)/\(s.peers.count)"
    }

    /// The key bow as a silver medallion, the account's initial inside.
    private var hero: some View {
        let account = appState.currentAccount
        return HStack(spacing: 18) {
            Button {
                if let pk = account?.pubkeyHex { navigationPath.append(AccountNavTarget.detail(pubkey: pk)) }
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .fill(NV.plate)
                        .frame(width: 120, height: 120)
                        .shadow(color: .black.opacity(0.55), radius: 12, y: 10)
                    Circle().fill(Color(hex: 0x2A1F8A)).frame(width: 60, height: 60)
                    if let account {
                        CachedAccountAvatarView(pubkeyHex: account.pubkeyHex,
                                                displayLabel: account.displayLabel, size: 56)
                            .clipShape(Circle())
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Account details")

            VStack(alignment: .leading, spacing: 0) {
                Eyebrow("Signing as")
                Text(account?.displayLabel ?? "No key")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(NV.silver)
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .padding(.top, 4)
                Text(account.map { shortNpub($0.pubkeyHex) } ?? "")
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(NV.muted)
                    .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
    }

    private var recentActivity: [ActivityEntry] {
        Array(activityLog.sorted { $0.timestamp > $1.timestamp }.prefix(6))
    }

    /// Activity as one glowing mesh thread with a node per request.
    private var activityThread: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Eyebrow("Signing activity")
                Spacer()
                if !activityLog.isEmpty {
                    NavigationLink {
                        ActivityView()
                    } label: {
                        Text("See all").font(.system(size: 13, weight: .semibold)).foregroundStyle(NV.periwinkle)
                    }
                }
            }
            if recentActivity.isEmpty {
                Text("Nothing signed yet. Pair an app from **Connect**, and what it asks for shows here.")
                    .font(.subheadline)
                    .foregroundStyle(NV.muted)
                    .padding(.top, 4)
            } else {
                ZStack(alignment: .topLeading) {
                    LinearGradient(colors: [NV.periwinkle, NV.periwinkle.opacity(0.05)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(width: 2)
                        .padding(.leading, 6).padding(.top, 8).padding(.bottom, 26)
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(recentActivity) { entry in
                            NavigationLink {
                                ActivityDetailView(entry: entry)
                            } label: {
                                threadRow(entry)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func threadRow(_ entry: ActivityEntry) -> some View {
        let color: Color
        switch entry.status {
        case "signed": color = NV.periwinkle
        case "pending": color = NV.amber
        default: color = NV.coral
        }
        let filled = entry.status == "signed"
        let title = (entry.signedSummary?.isEmpty == false ? entry.signedSummary! : ActivityRowView.methodLabel(entry.method))
        let prefix = entry.status == "signed" ? "" : (entry.status == "pending" ? "Asked: " : "Refused: ")
        return HStack(alignment: .top, spacing: 16) {
            Circle()
                .strokeBorder(color, lineWidth: 2)
                .background(Circle().fill(filled ? color : NV.ink))
                .frame(width: 13, height: 13)
                .shadow(color: color.opacity(0.4), radius: 5)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(prefix + title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(NV.silver)
                        .lineLimit(1)
                    Spacer()
                    Text(relativeTime(entry.timestamp))
                        .font(.system(size: 13))
                        .foregroundStyle(NV.muted)
                }
                Text(ActivityRowView.clientLabel(for: entry))
                    .font(.system(size: 13))
                    .foregroundStyle(NV.muted)
                    .lineLimit(1)
            }
        }
        .padding(.bottom, 18)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func shortNpub(_ hex: String) -> String {
        guard let npub = try? Nip19.encodeNpub(pubkeyHex: hex), npub.count > 16 else { return truncatedPubkey(hex) }
        return "\(npub.prefix(10))…\(npub.suffix(4))"
    }

    // MARK: - Add-account routing

    private func handleAddAccountTap() {
        if appState.accounts.count >= Account.maxAccountsPerDevice {
            showAccountCapAlert = true
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        } else {
            showAddAccountSheet = true
        }
    }

    // MARK: - Unpair alert helpers

    private var swipeUnpairAlertTitle: String {
        let clientName = clientToUnpair?.name ?? "this connection"
        let label = appState.currentAccount?.displayLabel
            ?? String(appState.signerPubkeyHex.prefix(8))
        return "Unpair \(clientName) from @\(label)?"
    }

    // MARK: - Helpers

    /// Present ApprovalSheet for a pending nostrconnect replay, if one is set.
    /// Called from both `.onAppear` (catches a value set before this view
    /// mounted — the onboarding promotion / cold-launch race) and
    /// `.onChange` (catches a value set while mounted). Presenting clears the
    /// value so the two callers can never double-present the same URI.
    private func presentPendingConnectIfNeeded() {
        guard let uri = appState.pendingNostrconnectURI else { return }
        // Consume immediately (single replay) so onAppear + onChange can't
        // both schedule a present.
        appState.pendingNostrconnectURI = nil
        // Defer the .sheet(item:) set past the current view transition / any
        // competing modal. Setting the binding while another presentation is
        // animating in (the cold-launch onboarding→MainTabView root swap, or
        // the launch-time notification-permission alert) is silently dropped
        // by UIKit — this was the pre-existing "Universal Link opens but no
        // ApprovalSheet" bug. Letting the hierarchy settle first makes the
        // present reliable (verified on-device via the new-user replay).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            deeplinkApprovalURI = uri
        }
    }

    private func refreshData() {
        SharedStorage.migrateIfNeeded()
        // Task 7: scope to the current account. Phase 1 single-account
        // user sees the same data as before; Phase 2 multi-account user
        // sees only the current account's activity.
        clients = SharedStorage.getClientPermissions(forSigner: appState.signerPubkeyHex)
        activityLog = SharedStorage.getActivityLog(for: appState.signerPubkeyHex)
        repairOffers = SharedStorage.repairOffers(for: appState.signerPubkeyHex)
        #if DEBUG
        // Design stills: sample activity, in memory only (never stored).
        if ProcessInfo.processInfo.environment["MESHIGN_STILL"] == "home-demo" {
            let now = Date().timeIntervalSince1970
            let c = String(repeating: "ab", count: 32)
            activityLog = [
                ActivityEntry(id: "d1", method: "sign_event", eventKind: 1, clientPubkey: c, timestamp: now - 120, status: "signed", errorMessage: nil, signedSummary: "Signed a note"),
                ActivityEntry(id: "d2", method: "nip44_encrypt", eventKind: nil, clientPubkey: c, timestamp: now - 540, status: "signed", errorMessage: nil),
                ActivityEntry(id: "d3", method: "sign_event", eventKind: 7, clientPubkey: c, timestamp: now - 840, status: "signed", errorMessage: nil, signedSummary: "Reacted ❤"),
                ActivityEntry(id: "d4", method: "sign_event", eventKind: 5, clientPubkey: c, timestamp: now - 1860, status: "pending", errorMessage: nil),
                ActivityEntry(id: "d5", method: "sign_event", eventKind: 0, clientPubkey: c, timestamp: now - 3600, status: "blocked", errorMessage: nil),
            ]
        }
        #endif
        appState.refreshPendingRequests()
        appState.refreshBunkerSecret()
    }

    private func truncatedPubkey(_ hex: String) -> String {
        guard hex.count > 12 else { return hex }
        return String(hex.prefix(8)) + "..." + String(hex.suffix(4))
    }

    private func relativeTime(_ timestamp: Double) -> String {
        RelativeTime.label(timestamp)
    }
}
