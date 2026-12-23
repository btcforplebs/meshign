import Foundation

/// What the Apps tab shows, kept apart from the view so tests can read it.
enum AppsModel {

    /// One row in "Connected to Meshign": a paired app for the current key.
    struct ConnectedApp: Identifiable, Equatable {
        let pubkey: String
        let name: String
        let imageURL: String?
        let trust: TrustLevel
        let lastSeen: Double
        var id: String { pubkey }
    }

    /// The current key's paired apps, most recently used first. Reads the
    /// same permission rows `ClientDetailView` edits.
    static func connectedApps(_ all: [ClientPermissions], signer: String) -> [ConnectedApp] {
        all.filter { $0.signerPubkeyHex == signer }
            .sorted { $0.lastSeen > $1.lastSeen }
            .map {
                ConnectedApp(pubkey: $0.pubkey,
                             name: displayName($0.name, pubkey: $0.pubkey),
                             imageURL: $0.imageURL,
                             trust: $0.trustLevel,
                             lastSeen: $0.lastSeen)
            }
    }

    static func displayName(_ name: String?, pubkey: String) -> String {
        if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { return n }
        return "App …\(pubkey.suffix(6))"
    }

    /// Plain words for a trust level, matching the choices on the app's page.
    static func trustSummary(_ trust: TrustLevel) -> String {
        switch trust {
        case .full: "Signs everything"
        case .medium: "Asks for sensitive kinds"
        case .low: "Asks every time"
        }
    }

    // MARK: - Explore FIPS apps

    struct FipsApp: Identifiable, Equatable {
        let id: String
        let name: String
        let line: String
        let symbol: String
        let linkTitle: String
        let url: URL
    }

    /// Nostr Vault's TestFlight public link (App Store Connect group "Nostr").
    static let nostrVaultURL = URL(string: "https://testflight.apple.com/join/kN3zE1H1")!

    static let explore: [FipsApp] = [
        FipsApp(id: "nostr-vault",
                name: "Nostr Vault",
                line: "Notes, DMs, groups and voice rooms. Signs in with Meshign over the mesh.",
                symbol: "lock.shield",
                linkTitle: "Get Nostr Vault (TestFlight)",
                url: nostrVaultURL),
        FipsApp(id: "fips-node",
                name: "FIPS Node",
                line: "Puts this \(Here.device) on the FIPS mesh. Meshign signs through it.",
                symbol: "point.3.filled.connected.trianglepath.dotted",
                linkTitle: FipsHomeStatus.getNodeTitle,
                url: FipsHomeStatus.getNodeURL),
    ]
}
