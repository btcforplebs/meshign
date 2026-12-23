import SwiftUI

/// Help sheet from the Connect tab: how FIPS sign-in works, in three steps,
/// plus what Meshign refuses. Names the link's literal prefix (`bunker://`
/// with `fips=`) so people recognize it in other apps.
struct ConnectHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Meshign signs for other Nostr apps over the FIPS mesh only.")
                        .font(.body)

                    VStack(alignment: .leading, spacing: 12) {
                        step(1, "Copy the sign-in link, or let the other app scan its code.")
                        step(2, "Paste it where the app asks for a bunker link. That app needs FIPS on its device too.")
                        step(3, "The app reaches this \(Here.device) through the mesh, on the signer's door (port 4846).")
                        step(4, "Meshign asks you before each of that app's requests. To let it sign without asking, raise it in Apps.")
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))

                    linkCard

                    refusedCallout
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .navigationTitle("FIPS sign-in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(.systemGroupedBackground))
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.teal))
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(n). \(text)")
    }

    private var linkCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What the link holds")
                .font(.headline)
            Text("bunker://<key>?fips=<node>&fips_port=4846&secret=…")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 6))
            Text("Your Nostr public key, this \(Here.device)'s FIPS node, and a one-time secret. No relay and no IP address.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private var refusedCallout: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "nosign")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("No relays")
                    .font(.subheadline.weight(.semibold))
            }
            Text("Meshign doesn't take nostrconnect:// links or relay bunker links, and never answers through a relay. If the mesh can't reach this \(Here.device), the request fails.")
                .font(.footnote)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.orange.opacity(0.3), lineWidth: 1)
        )
    }
}

#Preview {
    Text("Tap to show")
        .sheet(isPresented: .constant(true)) {
            ConnectHelpSheet()
        }
}
