import Foundation
import Observation
import SwiftUI
import UIKit

/// Offers "Sign while locked" once an app has been given Full Trust. The
/// setting is off by default and easy to miss, and without it a Full Trust
/// app's requests wait until Meshign is opened (meshign#33).
///
/// It is only an offer: nothing but a tap on "Turn on" changes the setting,
/// and what an app may sign is never touched here. One answer per app, either
/// way; an offer that goes away unanswered changes nothing and isn't counted.
///
/// `MainTabView` shows it, so it outlives the page or card that granted the
/// trust, and a pairing is over before it appears.
@MainActor
@Observable
final class LockedSignOffer {
    static let shared = LockedSignOffer()

    /// Client pubkeys of the apps that were answered for. With the pairings
    /// (`SharedKV`), not in UserDefaults: it names paired apps.
    nonisolated static let answeredKey = "lockedSign.offerAnswered"

    static let title = "Sign while locked?"
    /// The setting is one switch for the whole app: the parked downloads wake
    /// Meshign for any paired app's request, and `LightSigner` then applies
    /// that app's own trust. So it says every app, not only Full Trust ones.
    /// It doesn't name the app, whose name is only what it calls itself.
    static let message = """
        This app now has Full Trust, but its requests can wait until you open Meshign.

        Turn this on and Meshign can also sign while your phone is locked or nobody is looking. It covers every paired app: each can get whatever you already let it have without asking.

        After a long lock it can still take minutes. You can change this in Settings.
        """

    /// The app being asked about, by client pubkey.
    private(set) var asking: String?

    /// The alert is up, or still closing. Another root alert opened in that
    /// time is dropped by iOS while SwiftUI believes it is showing, so neither
    /// one is seen. Whatever takes the offer's place waits for this to end.
    fileprivate(set) var isOnScreen = false

    @ObservationIgnored private let isOn: @MainActor () -> Bool
    @ObservationIgnored private let turnOn: @MainActor () -> Void

    init(isOn: @escaping @MainActor () -> Bool = { LockedSign.shared.isEnabled },
         turnOn: @escaping @MainActor () -> Void = { LockedSign.shared.isEnabled = true }) {
        self.isOn = isOn
        self.turnOn = turnOn
    }

    // MARK: - Where Full Trust is granted

    /// A trust level was picked on the app's page and saved.
    func trustSaved(signer: String, client: String) {
        offer(client: client, signers: [signer])
    }

    /// The pairing sheet is gone. `result` is nil when it was denied or
    /// cancelled; only accounts that really paired count.
    func pairingClosed(client: String, result: HandshakeResult?) {
        offer(client: client, signers: result?.succeeded ?? [])
    }

    /// "Same app" handed an old connection's trust to its new key. The same
    /// app, so an answer given for the old key still stands.
    func repaired(_ offer: SharedStorage.RepairOffer, accepted: Bool) {
        guard accepted else { return }
        if answered.contains(offer.oldClient) { remember(offer.newClient) }
        self.offer(client: offer.newClient, signers: [offer.signer])
    }

    /// Reads the saved row: what was granted, not what was picked.
    private func offer(client: String, signers: [String]) {
        guard !isOn(), !answered.contains(client),
              signers.contains(where: {
                  SharedStorage.getClientPermissions(signer: $0, client: client)?.trustLevel == .full
              }) else { return }
        asking = client
    }

    // MARK: - The answer

    func accept() {
        guard let client = asking else { return }
        asking = nil
        remember(client)
        turnOn()
    }

    func decline() {
        guard let client = asking else { return }
        asking = nil
        remember(client)
    }

    private var answered: [String] {
        SharedConstants.sharedDefaults.stringArray(forKey: Self.answeredKey) ?? []
    }

    private func remember(_ client: String) {
        let all = answered
        guard !all.contains(client) else { return }
        SharedConstants.sharedDefaults.set(all + [client], forKey: Self.answeredKey)
    }
}

extension View {
    /// Shows `offer`'s question. `held` keeps it back while something more
    /// urgent (a request to approve) is waiting; it comes back after. That
    /// something must itself wait for `offer.isOnScreen` to end.
    func lockedSignOffer(_ offer: LockedSignOffer, held: Bool) -> some View {
        modifier(LockedSignOfferAlert(offer: offer, held: held))
    }
}

private struct LockedSignOfferAlert: ViewModifier {
    let offer: LockedSignOffer
    let held: Bool
    @State private var isPresented = false

    private var wanted: Bool { offer.asking != nil && !held }

    func body(content: Content) -> some View {
        content
            .alert(LockedSignOffer.title, isPresented: Binding(
                get: { isPresented && wanted },
                // Only a button answers. Being withdrawn isn't an answer.
                set: { _ in }
            )) {
                Button("Turn on") { offer.accept() }
                Button("Not now", role: .cancel) { offer.decline() }
            } message: {
                Text(LockedSignOffer.message)
            }
            .task(id: wanted) {
                if !wanted {
                    isPresented = false
                    guard offer.isOnScreen else { return }
                }
                // One alert at a time, both ways: let the one before finish
                // closing. SwiftUI doesn't say when it has, so look.
                repeat { try? await Task.sleep(for: .milliseconds(50)) }
                    while !Task.isCancelled && Self.alertIsUp
                guard !Task.isCancelled else { return }
                offer.isOnScreen = wanted
                isPresented = wanted
            }
    }

    private static var alertIsUp: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            .contains { window in
                var top = window.rootViewController?.presentedViewController
                while let shown = top {
                    if shown is UIAlertController { return true }
                    top = shown.presentedViewController
                }
                return false
            }
    }
}
