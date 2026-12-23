import SwiftUI
import XCTest
@testable import Clave

/// A request that arrives while the "Sign while locked" offer is opening used
/// to stay hidden, and so did the offer: iOS dropped the request's alert while
/// SwiftUI believed it was up. Real alerts in a real window, laid out as
/// `MainTabView` does it.
@MainActor
final class LockedSignOfferAlertTests: XCTestCase {

    @Observable final class Queue { var ids: [String] = [] }

    private struct Root: View {
        let queue: Queue
        let offer: LockedSignOffer

        var body: some View {
            Color.clear
                .alert("Request", isPresented: Binding(
                    get: { !queue.ids.isEmpty && !offer.isOnScreen }, set: { _ in }
                ), presenting: queue.ids.first) { _ in
                    Button("Approve") {}
                } message: { Text($0) }
                .lockedSignOffer(offer, held: !queue.ids.isEmpty)
        }
    }

    private let signer = String(repeating: "a", count: 64)
    private let app = String(repeating: "b", count: 64)
    private var window: UIWindow!
    private var queue = Queue()
    private var offer: LockedSignOffer!

    override func setUp() async throws {
        try await super.setUp()
        wipe()
        SharedStorage.saveClientPermissions(ClientPermissions(
            pubkey: app, trustLevel: .full, kindOverrides: [:], methodPermissions: [], name: "Vault", url: nil,
            imageURL: nil, connectedAt: 1, lastSeen: 1, requestCount: 0, signerPubkeyHex: signer))
        queue = Queue()
        offer = LockedSignOffer(isOn: { false }, turnOn: {})
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Root(queue: queue, offer: offer))
        window.makeKeyAndVisible()
    }

    override func tearDown() async throws {
        window.rootViewController?.dismiss(animated: false)
        window.isHidden = true
        window = nil
        wipe()
        try await super.tearDown()
    }

    private func wipe() {
        SharedStorage._removeLockForTesting()
        for k in [SharedConstants.clientPermissionsKey, LockedSignOffer.answeredKey] {
            SharedConstants.sharedDefaults.removeObject(forKey: k)
        }
    }

    /// The alert a person sees, once it has settled.
    private func waitForAlert(_ title: String) async -> Bool {
        for _ in 0..<100 {
            if let a = window.rootViewController?.presentedViewController as? UIAlertController,
               a.title == title, !a.isBeingPresented, !a.isBeingDismissed { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    func testARequestArrivingWhileTheOfferOpensIsShown() async throws {
        for gap in [60, 170, 400] {
            queue.ids = ["first"]
            let first = await waitForAlert("Request")
            XCTAssertTrue(first)
            offer.trustSaved(signer: signer, client: app)

            queue.ids = []
            try await Task.sleep(for: .milliseconds(gap))
            queue.ids = ["second"]
            let second = await waitForAlert("Request")
            XCTAssertTrue(second, "the second request stays hidden after \(gap) ms")
            XCTAssertNotNil(offer.asking, "being withdrawn isn't an answer")
        }
    }

    func testTheOfferComesBackAfterTheRequest() async throws {
        offer.trustSaved(signer: signer, client: app)
        let up = await waitForAlert(LockedSignOffer.title)
        XCTAssertTrue(up)
        queue.ids = ["request"]
        let request = await waitForAlert("Request")
        XCTAssertTrue(request, "a request goes first")
        try await Task.sleep(for: .milliseconds(500))
        queue.ids = []
        let back = await waitForAlert(LockedSignOffer.title)
        XCTAssertTrue(back)
    }
}
