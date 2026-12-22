import SwiftUI

struct ContentView: View {
    @State private var appState = AppState()
    @State private var signerMode = SignerMode.shared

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
        // Signer mode: a request that waits for a tap changes the saver's
        // line. The lock follows the scene in SignerSaverWindow.
        .onChange(of: appState.activeApprovalRequest?.id) { _, _ in
            signerMode.refreshWaiting()
        }
        // The last account is gone: no key to guard, and no Home to turn it
        // off from.
        .onChange(of: appState.isKeyImported) { had, has in
            if had, !has { signerMode.endWithNothingToGuard() }
        }
        .onAppear {
            signerMode.requestWaits = { [appState] in appState.activeApprovalRequest != nil }
            appState.loadState()
            signerMode.refreshWaiting()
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
