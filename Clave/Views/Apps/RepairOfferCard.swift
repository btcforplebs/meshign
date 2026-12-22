import SwiftUI

/// Issue 33: a new sign-in paired with the same app name as an older
/// connection. Only this tap carries the old connection's trust over and
/// removes it; until then the new one asks every time and both stay paired.
struct RepairOfferCard: View {
    let offer: SharedStorage.RepairOffer
    var onDone: () -> Void

    private var old: ClientPermissions? {
        SharedStorage.getClientPermissions(signer: offer.signer, client: offer.oldClient)
    }

    private var name: String {
        AppsModel.displayName(old?.name, pubkey: offer.oldClient)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Is this the same \(name)?", systemImage: "arrow.triangle.2.circlepath")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(NV.silver)
            Text("New sign-in …\(String(offer.newClient.suffix(6)))")
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(NV.faint)
            Text("A new sign-in calling itself \(name) just paired. It asks every time for now. If it's your \(name) signing in again, it can take over the old connection's trust (\(AppsModel.trustSummary(old?.trustLevel ?? .low).lowercased())) and the old connection is removed.")
                .font(.subheadline)
                .foregroundStyle(NV.muted)
                .fixedSize(horizontal: false, vertical: true)
            Text("Only say yes if you just signed in to \(name) yourself, on this same device. On another device? Tap Keep both.")
                .font(.footnote)
                .foregroundStyle(NV.amber)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Keep both") {
                    SharedStorage.dismissRepairOffer(offer)
                    onDone()
                }
                .buttonStyle(NightOutlineButtonStyle())
                .accessibilityIdentifier("repair-keep-both")
                Button("Same app") {
                    let accepted = SharedStorage.acceptRepairOffer(offer)
                    LockedSignOffer.shared.repaired(offer, accepted: accepted)
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    onDone()
                }
                .buttonStyle(NightOutlineButtonStyle())
                .background(NV.keyIndigo, in: Capsule())
                .accessibilityIdentifier("repair-same-app")
                .accessibilityHint("Gives the new sign-in the old connection's trust and removes the old connection")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NV.night.opacity(0.7), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(NV.amber.opacity(0.45), lineWidth: 1))
    }
}
