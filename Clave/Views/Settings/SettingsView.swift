import SwiftUI
import LocalAuthentication
import NostrSDK

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var showAddSheet = false
    @State private var showCapAlert = false
    @State private var accountToDelete: Account?
    @State private var devSettings = DeveloperSettings.shared
    @State private var versionTapTimes: [Date] = []
    @State private var showCopyLogsConfirmation = false
    @State private var showClearAllConnectionsAlert = false
    @State private var showForgetNodeConfirm = false
    @State private var node = FipsSignerNode.shared
    #if os(iOS)
    @State private var lockedSign = LockedSign.shared
    #endif
    @State private var path = NavigationPath()
    @State private var mesh = FipsMeshStore.shared
    @State private var didRunStillHook = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
                Form {
                    #if os(macOS)
                    // A Mac draws a card behind every row, not behind a header.
                    Section {} header: { pageTitle.padding(.bottom, 18) }
                    #else
                    Section { pageTitle }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                    #endif
                    Group {
                        accountsSection.id(SettingsAnchor.keys)
                        fipsNodeSection.id(SettingsAnchor.mesh)
                        #if os(macOS)
                        MacSettingsSection()
                        #endif
                        pairedAppsSection.id(SettingsAnchor.paired)
                        permissionsSection
                        aboutSection
                        if devSettings.developerMenuUnlocked {
                            developerSection
                        }
                    }
                    // Night Vault: no cards, hairlines between rows.
                    .listRowBackground(Color.clear)
                    .listRowSeparatorTint(NV.hairline)
                }
                .nightPage()
                .toolbar(.hidden, for: .navigationBar)
                .onAppear {
                    mesh.startPolling()
                    runStillHook(proxy)
                }
            }
            .navigationTitle("Settings")
            .navigationDestination(for: MeshNavTarget.self) { target in
                switch target {
                case .node: MeshNodeView()
                case .peers: MeshPeersView()
                case .peer(let npub): MeshPeerDetailView(npub: npub)
                }
            }
            // Stage C: route AccountNavTarget.detail to AccountDetailView.
            // Per Apple's NavigationStack docs, .navigationDestination must be
            // placed on a view inside the NavigationStack but OUTSIDE any
            // container view (Form/List/Section). When placed on a Section
            // (as in earlier Task 6 wiring), iOS may fail to resolve the
            // route — the NavigationLink fires but the destination handler
            // never matches. Hoisted to the Form level here.
            .navigationDestination(for: AccountNavTarget.self) { target in
                switch target {
                case .detail(let pubkey):
                    AccountDetailView(pubkeyHex: pubkey)
                }
            }
        }
    }

    private var pageTitle: some View {
        VStack(alignment: .leading, spacing: 14) {
            NightTopline()
            MetalTitle("Settings")
        }
        .padding(.top, 8)
    }

    // MARK: - Accounts (Stage C: replaces single-account "Signer Key" section)

    private var accountsSection: some View {
        Section {
            ForEach(appState.accounts) { account in
                NavigationLink(value: AccountNavTarget.detail(pubkey: account.pubkeyHex)) {
                    HStack(spacing: 12) {
                        accountAvatarSmall(for: account)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.displayLabel)
                                .font(.subheadline.bold())
                            Text(truncatedNpub(for: account))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if account.pubkeyHex == appState.currentAccount?.pubkeyHex {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                        }
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    // Plain button + red tint, NOT role: .destructive — a
                    // destructive swipe-action button makes SwiftUI animate
                    // the row out on tap, assuming the tap deleted the item.
                    // This one only opens a confirmation alert, so the row
                    // would vanish and spring back. Same fix as HomeView's
                    // unpair action.
                    Button {
                        accountToDelete = account
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .tint(.red)
                }
            }
            Button {
                if appState.accounts.count >= Account.maxAccountsPerDevice {
                    showCapAlert = true
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                } else {
                    showAddSheet = true
                }
            } label: {
                Label("Add Account", systemImage: "plus.circle")
            }
        } header: {
            Eyebrow("Account")
        } footer: {
            Text("Your Nostr identities. Paired apps ask these keys to sign; they stay on this \(Here.device) and never reach the mesh node.")
        }
        .sheet(isPresented: $showAddSheet) {
            AddAccountSheet()
        }
        .alert("Account limit reached", isPresented: $showCapAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(AccountError.accountCapReached.errorDescription ?? "")
        }
        // Use the .alert(_:isPresented:presenting:actions:message:) overload —
        // the `presenting:` parameter captures the optional's value at
        // present-time and passes the unwrapped Account into the closures
        // by-value. Earlier code re-read `accountToDelete` inside the Delete
        // button action via `if let account = accountToDelete`, which silently
        // failed when SwiftUI's Binding-backed alert dismissal setter fired
        // mid-flight (triggered by Section re-renders from any appState.accounts
        // mutation: profile fetch landing, L1 wake, pull-to-refresh, etc.).
        // The captured `account` here survives even if accountToDelete is
        // nil'd by the setter — race eliminated.
        .alert(
            deleteAlertTitle,
            isPresented: Binding(
                get: { accountToDelete != nil },
                set: { if !$0 { accountToDelete = nil } }
            ),
            presenting: accountToDelete
        ) { account in
            Button("Delete", role: .destructive) {
                withAnimation {
                    appState.deleteAccount(pubkey: account.pubkeyHex)
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                }
                accountToDelete = nil
            }
            Button("Cancel", role: .cancel) {
                accountToDelete = nil
            }
        } message: { _ in
            Text(deleteAlertMessage)
        }
    }

    // MARK: - Connections (cross-account bulk clear)

    /// Cross-account "Clear all connections" surface. Hidden when there are
    /// zero paired clients across all accounts (nothing to clear). Distinct
    /// from per-account clear (lives on AccountDetailView): this one wipes
    /// every pairing on the device in a single confirmation. Accounts
    /// themselves stay paired with this device.
    private var pairedAppsSection: some View {
        let clients = pairedClients
        return Section {
            if clients.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No apps paired yet").font(.subheadline)
                    Text("Pair a Nostr app from the Connect tab.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                ForEach(clients) { client in
                    NavigationLink(destination: ClientDetailView(pubkey: client.pubkey)) {
                        pairedAppRow(client)
                    }
                }
                Button(role: .destructive) {
                    showClearAllConnectionsAlert = true
                } label: {
                    Label("Unpair all apps", systemImage: "link.badge.minus")
                }
            }
        } header: {
            Eyebrow("Paired apps")
        } footer: {
            Text("Apps that send signing requests to your keys over the mesh.")
        }
        .alert("Clear all connections?",
               isPresented: $showClearAllConnectionsAlert) {
            Button("Clear \(totalConnectionCount) connection\(totalConnectionCount == 1 ? "" : "s")",
                   role: .destructive) {
                performClearAllConnections()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(clearAllConnectionsMessage)
        }
    }

    private func pairedAppRow(_ client: ConnectedClient) -> some View {
        let owner = appState.accounts.first { $0.pubkeyHex == client.signerPubkeyHex }
        let ago = MeshFormat.ago(Date(timeIntervalSince1970: client.lastSeen))
        return HStack(spacing: 12) {
            AvatarView(pubkeyHex: client.pubkey, name: client.name ?? "", size: 32)
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(client.name ?? "Unnamed app").font(.subheadline.bold())
                Text("signs as \(owner?.displayLabel ?? "an account") · used \(ago)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text("\(client.requestCount)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("\(client.requestCount) requests")
        }
    }

    /// Every paired app on the device, most recently used first.
    private var pairedClients: [ConnectedClient] {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MESHIGN_MOCK_PAIRED"] == "1" {
            return MockPairedApps.clients(signer: appState.currentAccount?.pubkeyHex ?? "")
        }
        #endif
        return appState.accounts
            .flatMap { SharedStorage.getConnectedClients(for: $0.pubkeyHex) }
            .sorted { $0.lastSeen > $1.lastSeen }
    }

    // MARK: - At a glance

    /// Three tiles that answer "am I on the mesh, which key signs, who is
    /// paired" before any scrolling. Tapping a tile jumps to its section.
    /// FIPS Node: one status row that opens the Mesh tab.
    private var fipsNodeSection: some View {
        let s = mesh.status
        return Section {
            Button {
                appState.selectedTab = .mesh
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                        .foregroundStyle(NV.periwinkle)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(meshStatusTitle(s)).foregroundStyle(NV.silver)
                        Text(meshStatusSubtitle(s)).font(.caption).foregroundStyle(NV.muted)
                    }
                    Spacer()
                    StatusDot(color: s.reachability == .running ? NV.mint : NV.amber, size: 8)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(NV.faint)
                }
            }
            .accessibilityHint("Opens the Mesh tab")
            if FipsNodePin.pinned != nil || node.state == .failed(FipsNodeBridge.notYours) {
                Button(role: .destructive) {
                    showForgetNodeConfirm = true
                } label: {
                    Label("Trust a new FIPS Node", systemImage: "arrow.triangle.2.circlepath")
                }
                .accessibilityHint("Forgets the FIPS Node Meshign trusts")
            }
            #if os(iOS)
            Toggle(isOn: $lockedSign.isEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sign while locked").foregroundStyle(NV.silver)
                    Text(lockedSign.state.caption).font(.caption).foregroundStyle(NV.muted)
                }
            }
            .tint(NV.periwinkle)
            .accessibilityIdentifier("settings.lockedSign")
            #endif
        } header: {
            Eyebrow("FIPS Node")
        } footer: {
            Text(node.state == .failed(FipsNodeBridge.notYours)
                 ? "Another FIPS Node key answered. If you reset or reinstalled FIPS Node, trust the new one."
                 : "Meshign signs through the FIPS Node app's mesh.")
        }
        .alert("Trust a new FIPS Node?", isPresented: $showForgetNodeConfirm) {
            Button("Forget and trust next", role: .destructive) {
                Task { await node.forgetPinnedNode() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Meshign forgets the FIPS Node it trusts and trusts the next one that answers on this \(Here.device). Do this only after you reset or reinstalled FIPS Node, with FIPS Node turned on. Paired apps keep their pairing but need the new link.")
        }
    }

    private func meshStatusColor(_ s: FipsMeshStatus) -> Color {
        switch s.reachability {
        case .running: s.linkedCount > 0 ? .green : .orange
        case .stopped: .orange
        case .unreachable: .red
        }
    }

    private func meshStatusTitle(_ s: FipsMeshStatus) -> String {
        switch s.reachability {
        case .running: s.linkedCount > 0 ? "On the mesh" : "Looking for peers"
        case .stopped: "FIPS Node is off"
        case .unreachable: "FIPS Node not found"
        }
    }

    private func meshStatusSubtitle(_ s: FipsMeshStatus) -> String {
        switch s.reachability {
        case .running:
            let fastest = s.sortedPeers.first?.srttMs.map { " · best \($0) ms" } ?? ""
            guard s.peerFeed else { return "Node running" }
            return "\(s.linkedCount) of \(s.peers.count) peers linked\(fastest)"
        case .stopped: return "Turn it on in FIPS Node to sign"
        case .unreachable: return "Install FIPS Node and turn it on"
        }
    }

    // MARK: - Simulator stills (DEBUG)

    /// `MESHIGN_STILL=node|peer|peers|scroll-keys|scroll-paired` opens Settings
    /// on that screen, for design stills. DEBUG only.
    private func runStillHook(_ proxy: ScrollViewProxy) {
        #if DEBUG
        guard !didRunStillHook, let still = ProcessInfo.processInfo.environment["MESHIGN_STILL"] else { return }
        didRunStillHook = true
        Task { @MainActor in
            await mesh.refresh()
            switch still {
            case "node", "node-relays": path.append(MeshNavTarget.node)
            case "peers": path.append(MeshNavTarget.peers)
            case "peer", "peer-nearby":
                let peers = mesh.status.sortedPeers
                let pick = still == "peer-nearby"
                    ? peers.first { $0.origin == .nearby }
                    : peers.first { $0.advertRelays.count > 1 && $0.origin == .discovered }
                if let p = pick {
                    path.append(MeshNavTarget.node)
                    path.append(MeshNavTarget.peer(npub: p.npub))
                }
            case "scroll-keys":
                try? await Task.sleep(nanoseconds: 400_000_000)
                proxy.scrollTo(SettingsAnchor.keys, anchor: .top)
            case "scroll-paired":
                try? await Task.sleep(nanoseconds: 400_000_000)
                proxy.scrollTo(SettingsAnchor.paired, anchor: .top)
            default: break
            }
        }
        #endif
    }

    /// Sum of paired clients across every account on this device. Drives
    /// both the section's visibility and the alert's count copy.
    private var totalConnectionCount: Int {
        appState.accounts.reduce(0) { total, account in
            total + SharedStorage.getConnectedClients(for: account.pubkeyHex).count
        }
    }

    /// Number of accounts that actually have at least one paired client —
    /// drives "X across N accounts" copy. An account with zero clients
    /// doesn't need to appear in the count phrasing.
    private var accountsWithConnectionsCount: Int {
        appState.accounts.filter {
            !SharedStorage.getConnectedClients(for: $0.pubkeyHex).isEmpty
        }.count
    }

    private var clearAllConnectionsMessage: String {
        let acrossClause = accountsWithConnectionsCount > 1
            ? " across \(accountsWithConnectionsCount) accounts"
            : ""
        return "Unpairs every connected client\(acrossClause). Paired apps will need to re-pair to keep signing. Accounts themselves stay on this device."
    }

    private func performClearAllConnections() {
        appState.clearAllClientsForAllAccounts()
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    /// Avatar treatment matches the Home strip / slim banner: cached PFP with
    /// opaque backing if available, AvatarView pubkey-hue fallback otherwise.
    /// Per design-system.md treatment A → B selection rule.
    @ViewBuilder
    private func accountAvatarSmall(for account: Account) -> some View {
        ZStack {
            if let img = cachedAvatar(for: account) {
                Color(.systemBackground)
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                AvatarView(pubkeyHex: account.pubkeyHex,
                           name: account.displayLabel,
                           size: 32)
            }
        }
        .frame(width: 32, height: 32)
        .clipShape(Circle())
    }

    /// Per-account cached profile image (same source as AccountStripView /
    /// SlimIdentityBar / AccountDetailView).
    private func cachedAvatar(for account: Account) -> UIImage? {
        let container = SharedConstants.containerURL
        let url = container.appendingPathComponent("cached-profile-\(account.pubkeyHex).dat")
        guard let data = try? Data(contentsOf: url),
              let img = UIImage(data: data) else { return nil }
        return img
    }

    private func truncatedNpub(for account: Account) -> String {
        let n = npubString(for: account)
        guard n.count > 20 else { return n }
        return String(n.prefix(12)) + "…" + String(n.suffix(6))
    }

    private func npubString(for account: Account) -> String {
        guard let pk = try? PublicKey.parse(publicKey: account.pubkeyHex) else {
            return account.pubkeyHex
        }
        return (try? pk.toBech32()) ?? account.pubkeyHex
    }

    private var deleteAlertTitle: String {
        let name = accountToDelete?.displayLabel ?? "this account"
        return "Delete @\(name)?"
    }

    private var deleteAlertMessage: String {
        guard let account = accountToDelete else { return "" }
        let pairs = SharedStorage.getConnectedClients(for: account.pubkeyHex).count
        let pairsClause = pairs == 0 ? "" : " and unpairs \(pairs) connection\(pairs == 1 ? "" : "s")"
        return "Permanently removes the key\(pairsClause). This cannot be undone."
    }

    // MARK: - Permissions

    private var permissionsSection: some View {
        Section {
            NavigationLink {
                ProtectedKindsEditor()
            } label: {
                HStack {
                    Text("Protected Event Kinds")
                    Spacer()
                    let count = SharedStorage.getProtectedKinds().count
                    Text("\(count) kinds")
                        .foregroundStyle(.secondary)
                }
            }

            Text("These event kinds require in-app approval for clients set to Medium Trust.")
                .font(.caption2)
                .foregroundStyle(NV.muted)
        } header: {
            Eyebrow("Approvals")
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        Section {
            HStack {
                Text("Version")
                Spacer()
                Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                versionTapTimes.append(Date())
                // Keep only the most recent 10 to bound memory
                if versionTapTimes.count > 10 {
                    versionTapTimes = Array(versionTapTimes.suffix(10))
                }
                if DeveloperSettings.tapGateSatisfied(timestamps: versionTapTimes, window: 3.0, required: 7) {
                    if !devSettings.developerMenuUnlocked {
                        devSettings.developerMenuUnlocked = true
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                    versionTapTimes = []
                }
            }
        } header: {
            Eyebrow("About")
        }
    }

    // MARK: - Developer

    private var developerSection: some View {
        Section("Developer") {
            Button {
                Task.detached(priority: .userInitiated) {
                    let entries = LogExporter.fetchRecentLogs(since: Date().addingTimeInterval(-3600))
                    let logs = LogExporter.format(entries: entries)
                    await MainActor.run {
                        // This phone only, gone in 2 minutes: logs never
                        // reach Universal Clipboard (audit round 2, N5).
                        UIPasteboard.general.setItems(
                            [["public.utf8-plain-text": logs.isEmpty ? "(no logs in the last hour)" : logs]],
                            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        showCopyLogsConfirmation = true
                    }
                }
            } label: {
                Label("Copy Recent Logs (last hour)", systemImage: "doc.on.clipboard")
            }

            Text("Captures Meshign app logs only. Signing runs in the FIPS Node tunnel, a separate process; use Console.app for its logs. Paste on this \(Here.device) within 2 minutes.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            NavigationLink {
                MultiAccountDiagnosticsView()
            } label: {
                Label("Multi-Account", systemImage: "person.2.circle")
            }

            Button(role: .destructive) {
                devSettings.developerMenuUnlocked = false
                versionTapTimes = []
            } label: {
                Label("Lock Developer Menu", systemImage: "lock")
            }
        }
        .alert("Logs copied", isPresented: $showCopyLogsConfirmation) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("On this \(Here.device) only, for 2 minutes.")
        }
    }
}
