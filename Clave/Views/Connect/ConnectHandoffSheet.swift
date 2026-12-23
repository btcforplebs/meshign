import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// The same-phone Allow sheet (spec §1.1) for `meshign://connect…&return=`.
/// Same ask as Scan/Paste's pre-bind card: who (the link's own name, never
/// verified, so "calls itself"), which account, the app key small, and Allow
/// held for 3 s. On Allow it pre-binds that client and opens the return URL
/// with the FIPS bunker link. Cancel opens nothing. Whatever app owns the
/// `nostrvault://` scheme gets that link, and Meshign can't check which one
/// (audit round 2, M1), so the pairing it makes starts at `.low`
/// (`ClientPermissions.secretPairingTrust`) and the sheet says so.
struct ConnectHandoffSheet: View {
    let handoff: ConnectHandoff

    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var node = FipsSignerNode.shared
    @State private var allowReady = false
    @State private var problem: ConnectHandoff.Result?

    private var signer: Account? { appState.currentAccount ?? appState.accounts.first }
    private var nodeReady: Bool { node.state == .running && !node.nodeNpub.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(handoff.link.label, systemImage: "person.badge.key")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(NV.periwinkle)
                .padding(.top, 28)
            Text(signer.map { "Let it sign as \($0.displayLabel)?" } ?? "Add a Nostr key in Meshign first.")
                .font(.title3.weight(.semibold))
                .foregroundStyle(NV.silver)
                .fixedSize(horizontal: false, vertical: true)
            Text("App key \(handoff.link.shortClient)")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(NV.muted)
            Text("On Allow, Meshign sends a sign-in link only this app key can use, for the next 10 minutes. Meshign can't check which app opens it, so the app asks you before every request until you raise it in Meshign. It signs over FIPS, never relays.")
                .font(.subheadline)
                .foregroundStyle(NV.silver.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)

            if let note = statusNote {
                Label(note, systemImage: "exclamationmark.triangle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NV.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack(spacing: 12) {
                Button("Cancel") { dismiss() }
                    .buttonStyle(NightOutlineButtonStyle())
                Button(allowReady ? "Allow" : "Allow…") { allow() }
                    .buttonStyle(NightOutlineButtonStyle())
                    .disabled(!canAllow)
                    .opacity(canAllow ? 1 : 0.45)
                    .accessibilityHint("Opens the app that asked, to finish signing in")
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(NV.ink.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(false)
        .task { await node.start() }
        .task(id: handoff.id) {
            allowReady = false
            try? await Task.sleep(for: .seconds(3))
            allowReady = true
        }
    }

    private var canAllow: Bool { allowReady && signer != nil && nodeReady && problem == nil }

    private var statusNote: String? {
        switch problem {
        case .capReached?:
            return "You've reached the \(Account.maxClientsPerAccount)-app cap on this account. Unpair an app in Settings › Paired apps, then try again."
        case .notBound?:
            return "That sign-in didn't hold. Start it again from Nostr Vault."
        case .nodeOff?:
            return "FIPS Node isn't running. Turn it on, then try again."
        case .open?, nil:
            break
        }
        guard signer != nil, allowReady else { return nil }
        if !nodeReady {
            if case .failed(let why) = node.state { return why }
            return "Checking for FIPS Node…"
        }
        return nil
    }

    private func allow() {
        guard let signer else { return }
        let result = handoff.complete(signer: signer.pubkeyHex, nodeNpub: node.nodeNpub)
        appState.bunkerSecretsTick += 1 // the secret was renewed for this client
        switch result {
        case .open(let url):
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            dismiss()
            UIApplication.shared.open(url)
        default:
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            withAnimation { problem = result }
        }
    }
}
