import SwiftUI

struct ContentView: View {
    @State private var appState = AppState()
    @State private var signerMode = SignerMode.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if appState.isKeyImported {
                MainTabView()
            } else {
                OnboardingView()
            }
        }
        .sheet(item: $appState.pendingConnectHandoff) { handoff in
            ConnectHandoffSheet(handoff: handoff)
                .environment(appState)
                .preferredColorScheme(.dark)
        }
        .environment(appState)
        // Night Vault is a dark look throughout.
        .preferredColorScheme(.dark)
        .tint(NV.periwinkle)
        // Signer mode: the saver window follows the mode, a request that
        // waits for a tap shows the app, and leaving the app gives the
        // brightness back.
        .onChange(of: signerMode.saverShown) { _, _ in
            SignerSaverWindow.sync(signerMode)
        }
        .onChange(of: appState.activeApprovalRequest?.id) { _, id in
            if id != nil { signerMode.wake() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: signerMode.sceneBecameActive()
            case .background: signerMode.sceneLeftForeground()
            default: break
            }
        }
        .onAppear {
            signerMode.holdsSaver = { [appState] in appState.activeApprovalRequest != nil }
            appState.loadState()
            #if DEBUG
            FipsTestHooks.run(appState)
            if let still = ProcessInfo.processInfo.environment["MESHIGN_STILL"] {
                // `home-signer-saver` starts Signer mode, so the saver shows.
                if still == "home-signer-saver" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { signerMode.turnOn() }
                }
                appState.selectedTab = still.hasPrefix("connect") ? .connect
                    : still.hasPrefix("mesh") ? .mesh
                    : still.hasPrefix("home") || still.hasPrefix("account") ? .home : .settings
                // `account…` stills open the current account's page from Home.
                if still.hasPrefix("account") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        appState.pendingDetailPubkey = appState.currentAccount?.pubkeyHex
                    }
                }
            }
            #endif
        }
    }
}
