import SwiftUI
import XCTest
@testable import Clave

/// Issue 33, point 7: Home's counters follow what is stored. A write by the
/// door posts no `.signingCompleted`, so they used to lag the Apps list.
@MainActor
final class HomeCountersRefreshTests: XCTestCase {

    private let signer = String(repeating: "a1", count: 32)
    private var window: UIWindow?

    override func setUp() async throws {
        try await super.setUp()
        wipe()
    }

    override func tearDown() async throws {
        HomeView.onCountersShown = nil
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        FipsSignerNode.shared.stop()
        FipsMeshStore.shared.stopPolling()
        wipe()
        try await super.tearDown()
    }

    private func wipe() {
        for k in [SharedConstants.connectedClientsKey, SharedConstants.clientPermissionsKey,
                  SharedConstants.activityLogKey, SharedConstants.pendingRequestsKey] {
            SharedConstants.sharedDefaults.removeObject(forKey: k)
        }
    }

    private func pair(_ client: String) {
        SharedStorage.saveClientPermissions(ClientPermissions(
            pubkey: String(repeating: client, count: 32), trustLevel: .full, kindOverrides: [:],
            methodPermissions: [], name: "Vault", url: nil, imageURL: nil,
            connectedAt: 1, lastSeen: 1, requestCount: 0, signerPubkeyHex: signer))
    }

    private func log(_ status: String) {
        SharedStorage.logActivity(ActivityEntry(
            id: UUID().uuidString, method: "sign_event", eventKind: 1, clientPubkey: String(repeating: "b2", count: 32),
            timestamp: Date().timeIntervalSince1970, status: status, errorMessage: nil, signerPubkeyHex: signer))
    }

    func testCountersOnScreenFollowEachWrite() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let app = AppState()
        app.currentAccount = Account(pubkeyHex: signer, addedAt: 1)
        pair("b2")

        var shown: [Int] = []
        HomeView.onCountersShown = { shown = $0 }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: HomeView().environment(app))
        window.isHidden = false
        self.window = window

        func wait(for counters: [Int], _ why: String) async throws {
            for _ in 0..<100 where shown != counters { try await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertEqual(shown, counters, why)
        }
        try await wait(for: [1, 0], "one app, nothing signed yet")
        // Let the launch refreshes settle, so only the writes below can move them.
        try await Task.sleep(nanoseconds: 1_000_000_000)

        log("signed")
        try await wait(for: [1, 1], "a signature shows without leaving Home")
        pair("c3")
        try await wait(for: [2, 1], "so does a new app")
        log("blocked")
        log("signed")
        try await wait(for: [2, 2], "only signatures count")
    }
}
