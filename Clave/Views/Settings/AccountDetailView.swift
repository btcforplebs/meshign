import SwiftUI
import NostrSDK

/// Per-account detail screen. Reachable from:
///   • Home's account medallion and the account strip
///   • Settings › Account rows
///
/// Night Vault look (same pieces as Home): the account as a silver
/// medallion, a stats line, then eyebrow sections with hairline rows on
/// the dark backdrop. Screen only: the actions call the same AppState and
/// SharedStorage paths as before.
struct AccountDetailView: View {
    let pubkeyHex: String

    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var showDeleteAlert = false
    @State private var showRotateBunkerAlert = false
    @State private var showClearConnectionsAlert = false
    @State private var showExportSheet = false
    @State private var isAboutExpanded: Bool = false
    @State private var copiedNpub = false

    /// The Account this view is for. Reads from appState.accounts each time
    /// so rename / delete from elsewhere update the view live. nil if account
    /// was deleted while viewing — view dismisses on appearance of nil.
    private var account: Account? {
        appState.accounts.first { $0.pubkeyHex == pubkeyHex }
    }

    private var isCurrent: Bool {
        pubkeyHex == appState.currentAccount?.pubkeyHex
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            if let account {
                VStack(alignment: .leading, spacing: 0) {
                    Eyebrow("Account")
                        .padding(.top, 4)
                    hero(for: account)
                        .padding(.top, 14)
                    NightStats(items: [
                        .init(value: "\(connectionCount)", label: connectionCount == 1 ? "app paired" : "apps paired"),
                        .init(value: "\(signedTodayCount)", label: "signed today"),
                    ])
                    .padding(.top, 22)
                    profileSection
                        .padding(.top, 30)
                    keySection
                        .padding(.top, 30)
                    dangerSection
                        .padding(.top, 30)
                    // Clears the floating tab bar.
                    Color.clear.frame(height: 110).id("end")
                }
                .padding(.horizontal, 24)
            }
        }
        .onAppear { runStillHook(proxy) }
        }
        .nightPage()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .animation(.easeInOut(duration: 0.3), value: appState.currentAccount?.pubkeyHex)
        .onChange(of: account == nil) { _, isNil in
            if isNil { dismiss() }
        }
        .onChange(of: account?.profile?.about) { _, _ in
            // Reset expansion when the bio changes (account switch, pull-to-
            // refresh updating the cached profile). Prevents stale-state cases
            // where a long bio was expanded, then the next bio is short and
            // the toggle pill disappears but lineLimit(nil) is still applied.
            isAboutExpanded = false
        }
        .alert("Delete \(deleteAlertNameSnippet)?",
               isPresented: $showDeleteAlert) {
            Button("Delete", role: .destructive) { performDelete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(deleteAlertMessage)
        }
        .alert("New sign-in secret for \(deleteAlertNameSnippet)?",
               isPresented: $showRotateBunkerAlert) {
            Button("Make new") { performRotateBunker() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Makes a new FIPS sign-in link for this account. Apps already paired keep working.")
        }
        .alert("Unpair all apps from \(deleteAlertNameSnippet)?",
               isPresented: $showClearConnectionsAlert) {
            Button("Unpair \(connectionCount) app\(connectionCount == 1 ? "" : "s")",
                   role: .destructive) { performClearConnections() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Paired apps lose access right away and must pair again to sign for this account. The account stays on this \(Here.device).")
        }
        .sheet(isPresented: $showExportSheet) {
            ExportKeySheet()
        }
    }

    // MARK: - Hero

    /// Same medallion as Home: silver plate, the account's picture inside.
    private func hero(for account: Account) -> some View {
        HStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .fill(NV.plate)
                    .frame(width: 104, height: 104)
                    .shadow(color: .black.opacity(0.55), radius: 12, y: 10)
                Circle().fill(Color(hex: 0x2A1F8A)).frame(width: 56, height: 56)
                CachedAccountAvatarView(pubkeyHex: account.pubkeyHex,
                                        displayLabel: account.displayLabel, size: 52)
                    .clipShape(Circle())
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                Text(account.displayLabel)
                    .font(.system(size: 28, weight: .bold))
                    .tracking(-0.4)
                    .foregroundStyle(NV.metal)
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .accessibilityAddTraits(.isHeader)
                Button {
                    UIPasteboard.general.string = npubString(for: account)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    copiedNpub = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedNpub = false }
                } label: {
                    HStack(spacing: 6) {
                        Text(copiedNpub ? "Copied" : truncatedNpub(for: account))
                            .font(.system(size: 13, design: .monospaced))
                        Image(systemName: copiedNpub ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(copiedNpub ? NV.mint : NV.muted)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy npub")
                .padding(.top, 2)
                GlowPill(text: isCurrent ? "Signing now" : "Not in use now",
                         color: isCurrent ? NV.mint : NV.periwinkle,
                         filled: true)
                    .padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - Profile

    /// The profile shown: the cached kind:0, or sample text for design
    /// stills (DEBUG, in memory only, never saved).
    private var profile: CachedProfile? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MESHIGN_STILL"]?.contains("-demo") == true {
            return CachedProfile(displayName: "Night Owl", name: "nightowl",
                                 about: "Signs from the mesh. Keys stay on this \(Here.device); apps ask over FIPS and never see the nsec. Night shifts, long walks, and too many relays.",
                                 nip05: "owl@example.com", lud16: "owl@example.com",
                                 fetchedAt: Date().timeIntervalSince1970)
        }
        #endif
        return account?.profile
    }

    @ViewBuilder
    private var profileSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow("Profile")
                .padding(.bottom, 10)
            Hairline()
            if let displayName = profile?.displayName, !displayName.isEmpty {
                infoRow("Display name", value: displayName)
            }
            // kind:0 short handle.
            if let name = profile?.name, !name.isEmpty {
                infoRow("Username", value: "@\(name)")
            }
            if let about = profile?.about, !about.isEmpty {
                aboutRow(about)
            }
            if let nip05 = profile?.nip05, !nip05.isEmpty {
                infoRow("NIP-05", value: nip05)
            }
            if let lud16 = profile?.lud16, !lud16.isEmpty {
                infoRow("Lightning", value: lud16, mono: true)
            }
            if profileIsEmpty {
                Text("No profile here. Meshign doesn't ask relays for it.")
                    .font(.system(size: 14))
                    .foregroundStyle(NV.muted)
                    .padding(.vertical, 14)
                Hairline()
            }
        }
    }

    private func infoRow(_ label: String, value: String, mono: Bool = false) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(label)
                    .font(.system(size: 14))
                    .foregroundStyle(NV.muted)
                Spacer(minLength: 8)
                Text(value)
                    .font(mono ? .system(size: 14, design: .monospaced) : .system(size: 15, weight: .medium))
                    .foregroundStyle(NV.silver)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 13)
            .accessibilityElement(children: .combine)
            Hairline()
        }
    }

    /// About: two lines, tap to see all.
    private func aboutRow(_ about: String) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("About")
                    .font(.system(size: 14))
                    .foregroundStyle(NV.muted)
                Text(about)
                    .font(.system(size: 15))
                    .foregroundStyle(NV.silver)
                    .lineLimit(isAboutExpanded ? nil : 2)
                if aboutOverflowsCap {
                    Text(isAboutExpanded ? "Show less" : "Show more")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(NV.periwinkle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
            .onTapGesture {
                guard aboutOverflowsCap else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    isAboutExpanded.toggle()
                }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            Hairline()
        }
    }

    private var connectionCount: Int {
        guard let account else { return 0 }
        return SharedStorage.getConnectedClients(for: account.pubkeyHex).count
    }

    private var signedTodayCount: Int {
        let startOfDay = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        return SharedStorage.getActivityLog(for: pubkeyHex)
            .filter { $0.status == "signed" && $0.timestamp >= startOfDay }.count
    }

    /// Heuristic for "About text likely overflows two lines on iPhone".
    private var aboutOverflowsCap: Bool {
        (profile?.about?.count ?? 0) > 80
    }

    /// True when the profile cache has no user-meaningful content.
    private var profileIsEmpty: Bool {
        guard let profile else { return true }
        return (profile.displayName?.isEmpty ?? true)
            && (profile.name?.isEmpty ?? true)
            && (profile.about?.isEmpty ?? true)
            && (profile.nip05?.isEmpty ?? true)
            && (profile.lud16?.isEmpty ?? true)
    }

    // MARK: - Key

    private var keySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow("Key")
                .padding(.bottom, 10)
            Hairline()
            actionRow(icon: "arrow.triangle.2.circlepath",
                      title: "New sign-in secret",
                      detail: "A new FIPS sign-in link. Paired apps keep working.") {
                showRotateBunkerAlert = true
            }
            if isCurrent {
                actionRow(icon: "key.viewfinder",
                          title: "Export private key",
                          detail: "Shows your nsec after \(DeviceOwnerAuthenticator.exportName).",
                          color: NV.amber) {
                    showExportSheet = true
                }
            }
        }
    }

    // MARK: - Unpair + delete

    private var dangerSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow("Remove")
                .padding(.bottom, 10)
            Hairline()
            // Hidden when the account has no paired apps (nothing to unpair).
            if connectionCount > 0 {
                actionRow(icon: "link.badge.minus",
                          title: "Unpair all apps",
                          detail: "Unpairs \(connectionCount) app\(connectionCount == 1 ? "" : "s") from this account. They must pair again to sign. The account stays on this \(Here.device).",
                          color: NV.coral) {
                    showClearConnectionsAlert = true
                }
            }
            actionRow(icon: "trash",
                      title: "Delete account",
                      detail: "Deletes the private key from this \(Here.device) and unpairs every app on this account. This can't be undone, so back up your nsec first if you may need it.",
                      color: NV.coral) {
                showDeleteAlert = true
            }
        }
    }

    /// Icon, title and a short line under it, then a hairline.
    private func actionRow(icon: String, title: String, detail: String,
                           color: Color = NV.periwinkle,
                           action: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Button(action: action) {
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(color)
                        .frame(width: 24)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(color == NV.periwinkle ? NV.silver : color)
                        Text(detail)
                            .font(.system(size: 13))
                            .foregroundStyle(NV.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            Hairline()
        }
    }

    // MARK: - Actions (unchanged)

    private func performRotateBunker() {
        guard let account else { return }
        _ = SharedStorage.rotateBunkerSecret(for: account.pubkeyHex)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func performClearConnections() {
        guard let account else { return }
        appState.clearAllClients(for: account.pubkeyHex)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    private var deleteAlertNameSnippet: String {
        guard let account else { return "this account" }
        return "@\(account.displayLabel)"
    }

    private var deleteAlertMessage: String {
        let pairsClause = connectionCount == 0
            ? ""
            : " and unpairs \(connectionCount) app\(connectionCount == 1 ? "" : "s")"
        return "Permanently removes the key\(pairsClause). This cannot be undone."
    }

    private func performDelete() {
        guard let account else { return }
        appState.deleteAccount(pubkey: account.pubkeyHex)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        // Dismissal happens via .onChange(of: account == nil) in body — once
        // appState.accounts no longer contains this pubkey, the computed
        // `account` returns nil and the onChange modifier triggers dismiss().
    }

    // MARK: - Simulator stills (DEBUG)

    /// `MESHIGN_STILL=account-export` opens the export sheet;
    /// `account-demo-bottom` scrolls to the end. DEBUG only.
    private func runStillHook(_ proxy: ScrollViewProxy) {
        #if DEBUG
        let still = ProcessInfo.processInfo.environment["MESHIGN_STILL"] ?? ""
        if still.hasPrefix("account-export"), isCurrent {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { showExportSheet = true }
        }
        if still.hasSuffix("-bottom") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                withAnimation { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        #endif
    }

    // MARK: - Helpers

    private func npubString(for account: Account) -> String {
        guard let pk = try? PublicKey.parse(publicKey: account.pubkeyHex) else {
            return account.pubkeyHex
        }
        return (try? pk.toBech32()) ?? account.pubkeyHex
    }

    private func truncatedNpub(for account: Account) -> String {
        let n = npubString(for: account)
        guard n.count > 24 else { return n }
        return String(n.prefix(14)) + "…" + String(n.suffix(8))
    }
}
