import UIKit
import XCTest
@testable import Clave

/// "Sign while locked" on or off, with the real `LockedSign` and its real
/// background sessions. FIPS Node answers no register here, so only what is
/// tested parks a download.
@MainActor
final class ParkSettingTests: XCTestCase {
    private let sign = LockedSign.shared
    private var saved: ParkWire.Registration?
    private var node: NodeRestartTests.FakeParkNode!

    override func setUp() async throws {
        saved = LockedSign.savedRegistration
        node = NodeRestartTests.FakeParkNode()
        try await node.start()
        LockedSign.savedRegistration = node.register()
        sign.isEnabled = false
        sign.slots.cancelAll()
        await wait("no download at the start") { $0 == 0 }
    }

    override func tearDown() async throws {
        sign.isEnabled = false
        sign.slots.cancelAll()
        LockedSign.savedRegistration = saved
    }

    private func parked() async -> Int {
        var n = 0
        for i in 0..<sign.slots.count {
            let p = await withCheckedContinuation { k in sign.slots.isParked(i) { k.resume(returning: $0) } }
            if p { n += 1 }
        }
        return n
    }

    private func wait(_ what: String, _ cond: (Int) -> Bool) async {
        var n = await parked()
        for _ in 0..<100 where !cond(n) {
            try? await Task.sleep(nanoseconds: 50_000_000)
            n = await parked()
        }
        XCTAssertTrue(cond(n), "\(what): \(n) parked")
    }

    private func leaveMeshign() {
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    func testLeavingMeshignFillsTheSlotsOnlyWithTheSettingOn() async {
        leaveMeshign()
        try? await Task.sleep(nanoseconds: 500_000_000)
        let off = await parked()
        XCTAssertEqual(off, 0, "the setting is off")

        sign.isEnabled = true
        leaveMeshign()
        await wait("filled when Meshign leaves the screen") { $0 == WakePool.size }
    }

    /// A refill under way when the setting goes off parks after `turnOff`
    /// cancelled everything.
    func testNothingIsParkedAfterTheSettingGoesOff() async {
        sign.isEnabled = true
        sign.slots.park(0)
        await wait("parked with the setting on") { $0 >= 1 }

        sign.isEnabled = false
        for i in 0..<sign.slots.count { sign.slots.park(i) }
        try? await Task.sleep(nanoseconds: 500_000_000)
        await wait("none left with the setting off") { $0 == 0 }
    }
}
