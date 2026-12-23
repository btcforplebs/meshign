import SwiftUI

/// Floating capsule tab bar (Night Vault): five tabs, the active one in
/// silver with a glowing dot under it.
struct NightTabBar: View {
    @Binding var selection: MainTab

    var body: some View {
        HStack(spacing: 0) {
            ForEach(MainTab.allCases, id: \.self) { tab in
                let on = tab == selection
                Button {
                    selection = tab
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 20, weight: on ? .semibold : .regular))
                            .frame(height: 24)
                        Text(tab.title)
                            .font(.system(size: 10, weight: .semibold))
                        Circle()
                            .fill(on ? NV.periwinkle : .clear)
                            .frame(width: 4, height: 4)
                            .shadow(color: on ? NV.periwinkle : .clear, radius: 4)
                    }
                    .foregroundStyle(on ? NV.silver : NV.silver.opacity(0.5))
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 64)
        .background(
            Capsule().fill(.ultraThinMaterial)
                .overlay(Capsule().fill(Color(hex: 0x0C0A28).opacity(0.78)))
                .overlay(Capsule().stroke(NV.periwinkle.opacity(0.22), lineWidth: 1))
                .shadow(color: .black.opacity(0.5), radius: 20, y: 18)
        )
        .padding(.horizontal, 22)
        .padding(.bottom, 4)
    }
}

struct MainTabView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.scenePhase) private var scenePhase

    /// Pending stop deferred during the .inactive grace window. Cancelled if
    /// .active resumes within 2s (e.g. control-center swipe, app-switcher peek).
    @State private var pendingStopTask: Task<Void, Never>? = nil

    /// Drives the one-time v3 schema-migration explainer sheet. Initialized
    /// from `SharedStorage.needsV3ExplainerCard()` on first appear of the
    /// tab root (i.e. once per cold launch after onboarding); the card
    /// itself clears the underlying flag on dismiss so subsequent
    /// foregrounds skip the sheet.
    @State private var showV3ExplainerCard = false

    var body: some View {
        @Bindable var appState = appState
        TabView(selection: $appState.selectedTab) {
            HomeView()
                .tag(MainTab.home)
                .toolbar(.hidden, for: .tabBar)

            ConnectTabView()
                .tag(MainTab.connect)
                .toolbar(.hidden, for: .tabBar)

            AppsTabView()
                .tag(MainTab.apps)
                .toolbar(.hidden, for: .tabBar)

            MeshTabView()
                .tag(MainTab.mesh)
                .toolbar(.hidden, for: .tabBar)

            SettingsView()
                .tag(MainTab.settings)
                .toolbar(.hidden, for: .tabBar)
        }
        // Night Vault floating tab bar. The system bar is hidden per tab;
        // the inset keeps every tab's content clear of this one.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            NightTabBar(selection: $appState.selectedTab)
        }
        .onChange(of: scenePhase) { _, phase in
            handleScenePhase(phase)
        }
        // Root pending-approval alert. Lives at MainTabView level so it
        // presents over any tab (Home, Activity, Settings) and any pushed
        // child route (AccountDetailView, ClientDetailView). Pre-this
        // change the only approval UI was the orange card on Home — out
        // of sight on every other tab. The alert auto-chains: SwiftUI
        // re-evaluates the binding whenever pendingRequests mutates, so
        // after Approve/Deny the next request in queue presents
        // immediately, with "(N of M)" reflecting remaining count.
        //
        // The presenting: overload (race-safe pattern from SettingsView's
        // delete-account alert, build 48 fix `1729ada`) captures the
        // current request value at present-time so the action closures
        // operate on a stable snapshot even if the underlying queue
        // mutates mid-flight (e.g. lock-screen Approve fires on the same
        // request while the alert is still on screen).
        .alert(
            appState.approvalAlertTitle,
            isPresented: Binding(
                // A request that arrives over the "Sign while locked" offer
                // waits for that alert to close, or neither would show.
                get: { appState.activeApprovalRequest != nil && !LockedSignOffer.shared.isOnScreen },
                set: { _ in
                    // No-op setter is critical for auto-chain. SwiftUI
                    // calls setter(false) synchronously when ANY button is
                    // tapped (including Approve/Deny — they're not the
                    // .cancel role but SwiftUI dismisses the alert on tap
                    // regardless). At that moment the async approve/deny
                    // Task hasn't run yet, so pendingRequests still has the
                    // current request, and any "if request still active,
                    // treat as dismissal" logic here would incorrectly add
                    // the in-flight id to dismissedAlertRequestIds — which
                    // breaks the chain because the next request would then
                    // re-arm but SwiftUI is already in dismissal animation.
                    //
                    // Auto-chain works because the binding's getter re-
                    // evaluates as `pendingRequests` mutates (Task completes
                    // → request removed → next freshPendingRequests.first
                    // becomes activeApprovalRequest); the alert's
                    // `presenting:` value rotates to the next request and
                    // SwiftUI updates content in place. No dismissal,
                    // no re-presentation.
                    //
                    // Explicit dismissal happens via the "Not now" button
                    // calling `dismissActiveAlert()` directly. System-
                    // driven dismissals (backgrounding) don't fire setter
                    // because iOS alerts persist across foreground state.
                }
            ),
            presenting: appState.activeApprovalRequest
        ) { request in
            Button("Not now", role: .cancel) {
                // Explicit "I'll handle the whole batch via the bell" —
                // dismisses all currently-fresh pending alerts, not just
                // the active one. Per-request dismissal would auto-chain
                // to the next request's alert immediately, which is the
                // very "alert keeps popping back up" UX this button is
                // supposed to escape. Bell badge / inbox sheet still
                // surface every dismissed request.
                appState.dismissAllActiveAlerts()
            }
            Button("Deny", role: .destructive) {
                appState.denyPendingRequest(request)
            }
            Button("Approve") {
                Task { _ = await appState.approvePendingRequest(request) }
            }
        } message: { request in
            Text(appState.approvalAlertMessage(for: request))
        }
        // Asked at the root for the same reason; a request goes first.
        .lockedSignOffer(LockedSignOffer.shared, held: appState.activeApprovalRequest != nil)
        .onAppear {
            #if DEBUG
            // Design stills: keep the explainer sheet off the screen.
            if let still = ProcessInfo.processInfo.environment["MESHIGN_STILL"] {
                // After ContentView's own still routing, which runs on appear too.
                if still.hasPrefix("apps") {
                    DispatchQueue.main.async { appState.selectedTab = .apps }
                }
                return
            }
            #endif
            if SharedStorage.needsV3ExplainerCard() {
                showV3ExplainerCard = true
            }
        }
        .sheet(isPresented: $showV3ExplainerCard) {
            V3ExplainerCardView()
        }
    }

    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            // Cancel any pending stop and start the foreground subscription.
            pendingStopTask?.cancel()
            pendingStopTask = nil
            Task { @MainActor in
                appState.startForegroundSubscription()
            }
            // Pull cross-process pending-requests writes (NSE while we were
            // backgrounded). The in-process .pendingRequestsUpdated observer
            // in AppState handles the L1 path; this catches NSE-side queues.
            //
            // Purge stale (>5 min) entries on every foregrounding so the
            // root alert never fires for requests the client has already
            // given up on, and writes "expired" ActivityEntry rows for
            // visibility in the activity log. Order matters: purge first,
            // then refresh — otherwise the @Observable pendingRequests
            // surface would briefly contain stale rows on first wake.
            appState.purgeStalePendingRequests()
            appState.refreshPendingRequests()
            // Sweep blank NC entries (see NotificationCenterSweep.swift).
            sweepBlankNotifications()
        case .inactive:
            // 2s grace window for app-switcher peeks / control-center swipes.
            pendingStopTask?.cancel()
            pendingStopTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                appState.stopForegroundSubscription()
            }
            // Also sweep on tap-away — catches the case where a tester opens
            // NC via swipe-down WHILE Clave is the most-recent foreground app
            // but isn't currently `.active`. Small additional cost (one async
            // get + filter); harmless in the common case where there are no
            // blank entries.
            sweepBlankNotifications()
        case .background:
            // Confirmed background — stop immediately.
            pendingStopTask?.cancel()
            pendingStopTask = nil
            Task { @MainActor in
                appState.stopForegroundSubscription()
            }
        @unknown default:
            break
        }
    }
}
