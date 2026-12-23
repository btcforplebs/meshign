import XCTest
@testable import Clave

/// 12 mini, 12-22: after FIPS went off and on, only 1 of 3 posts was signed
/// without opening Meshign. Replays what the two phone logs show: what iOS
/// does with a download is `PhoneSlots`, and the pool and waker are the real
/// ones.
@MainActor
final class OffOnWakeTests: XCTestCase {
    /// Meshign's downloads as iOS treated them that day.
    /// - `open`: connected to the node. Ends when FIPS stops.
    /// - `retrying`: iOS holds it and may not reconnect it for minutes.
    /// - `new`: made in the background, not started yet (130–160 s).
    final class PhoneSlots: WakeSlots, @unchecked Sendable {
        enum Download { case open, retrying, new }
        let count = WakePool.size
        private let lock = NSLock()
        private var slots: [[Download]]
        weak var waker: ParkWaker?

        init(open: Int, retrying: Int) {
            slots = (0..<WakePool.size).map { $0 < open ? [.open] : $0 < open + retrying ? [.retrying] : [] }
        }

        func isParked(_ i: Int, _ done: @escaping @Sendable (Bool) -> Void) {
            let p = lock.withLock { !slots[i].isEmpty }
            DispatchQueue.global().async { done(p) }
        }
        /// A hop later, as URLSessionWakeSlots.
        func park(_ i: Int) { Task { @MainActor in self.lock.withLock { self.slots[i].append(.new) } } }
        func cancelAll() { lock.withLock { slots = slots.map { _ in [] } } }

        func count(_ d: Download) -> Int { lock.withLock { slots.joined().filter { $0 == d }.count } }
        var parked: Int { lock.withLock { slots.filter { !$0.isEmpty }.count } }
        var most: Int { lock.withLock { slots.map(\.count).max() ?? 0 } }

        private func end(_ d: Download) -> Bool {
            lock.withLock {
                guard let i = slots.firstIndex(where: { $0.contains(d) }) else { return false }
                slots[i].removeAll { $0 == d }
                return true
            }
        }

        /// iOS starts the downloads made in the background; they connect if
        /// the node is up.
        func startNew(nodeUp: Bool) {
            lock.withLock { slots = slots.map { $0.map { $0 == .new ? (nodeUp ? .open : .retrying) : $0 } } }
        }
        /// One held download reconnects.
        func oneComesBack() {
            lock.withLock {
                if let i = slots.firstIndex(where: { $0 == [.retrying] }) { slots[i] = [.open] }
            }
        }
        /// The node answers one open download. False if none is open.
        @MainActor func answer(_ msg: String) async -> Bool {
            guard end(.open) else { return false }
            let line = try! JSONSerialization.data(withJSONObject: ["op": "in", "id": msg, "conn": "m1", "msg": msg])
            await waker?.woke(body: line, status: 200)
            return true
        }
        /// FIPS stops: every open download ends with an empty 200, and all
        /// the wakes come together.
        @MainActor func fipsStops() -> [Task<Void, Never>] {
            var wakes: [Task<Void, Never>] = []
            while end(.open) { wakes.append(Task { @MainActor in await self.waker?.woke(body: Data(), status: 200) }) }
            return wakes
        }
    }

    private struct Rig {
        let slots: PhoneSlots, waker: ParkWaker, recovery: ParkRecovery
        let signed: () -> [String], held: () -> Int
    }

    private let reg = ParkWire.Registration(port: 51616, token: "t", waitKey: "w")

    private func rig(open: Int, retrying: Int, foreground: Bool = false,
                     register: @escaping () -> ParkWire.Registration? = { nil }) -> Rig {
        let slots = PhoneSlots(open: open, retrying: retrying)
        var signed: [String] = [], held = 0
        let recovery = ParkRecovery { register() }
        recovery.retryAfter = 0.01
        let waker = ParkWaker(pool: WakePool(slots: slots), recovery: recovery, foreground: { foreground },
                              onWake: { _, items in
                                  for case .frame(_, _, _, let msg) in items { signed.append(msg) }
                              })
        waker.holdTime = { held += 1; return { held -= 1 } }
        waker.registration = reg
        slots.waker = waker
        return Rig(slots: slots, waker: waker, recovery: recovery, signed: { signed }, held: { held })
    }

    /// Lets the pool finish: it asks every slot off the main actor.
    private func settle(_ r: Rig) async {
        for _ in 0..<100 where r.slots.parked < WakePool.size || r.held() > 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
    }

    /// Run 1, 23:47:16: 6 open and 13 waiting, and no answer to any of the
    /// registers. The 6 slots have to be filled all the same.
    func testFipsStopsWithTwelveWaitingAndTheEndedOnesAreParkedAgain() async {
        let r = rig(open: 6, retrying: 12)
        for w in r.slots.fipsStops() { await w.value }
        await settle(r)
        XCTAssertEqual(r.recovery.runs, 1)
        XCTAssertEqual(r.slots.count(.retrying), 12)
        XCTAssertEqual(r.slots.count(.new), 8, "every empty slot has a download again")
        XCTAssertEqual(r.held(), 0, "no background time left held")

        // FIPS is back and iOS reconnects none of the 12: the post's retry
        // still gets through on a new one.
        r.slots.startNew(nodeUp: true)
        let woke = await r.slots.answer("retry")
        XCTAssertTrue(woke, "nothing open at the node")
        XCTAssertEqual(r.signed(), ["retry"])
    }

    /// Run 1, 23:48:07: one of 13 comes back and is used up (`12 parked, 0
    /// added`). The retry 28 s later found nothing open, then or later.
    func testOneConnectionComesBackAndTheNextRequestStillWakes() async {
        let r = rig(open: 0, retrying: 13)
        r.slots.oneComesBack()
        let first = await r.slots.answer("held")
        XCTAssertTrue(first)
        await settle(r)
        XCTAssertEqual(r.slots.count(.retrying), 12)
        XCTAssertEqual(r.slots.count(.new), 8)

        r.slots.startNew(nodeUp: true)
        let second = await r.slots.answer("retry")
        XCTAssertTrue(second, "nothing open at the node")
        XCTAssertEqual(r.signed(), ["held", "retry"])
    }

    /// Run 3: the wakes before it used up every open download, so FIPS
    /// stopping woke nobody, and none of the old ones came back for 5
    /// minutes. The wakes before it must have left new ones.
    func testNoneComeBackAndTheRequestStillWakes() async {
        let r = rig(open: 2, retrying: 9)
        for m in ["a", "b"] {
            let ok = await r.slots.answer(m)
            XCTAssertTrue(ok)
        }
        await settle(r)
        XCTAssertEqual(r.slots.fipsStops().count, 0, "nothing open: no wake from the stop")
        XCTAssertEqual(r.slots.count(.new), 11)

        r.slots.startNew(nodeUp: true)
        let woke = await r.slots.answer("retry")
        XCTAssertTrue(woke, "nothing open at the node")
        XCTAssertEqual(r.signed(), ["a", "b", "retry"])
    }

    /// The second stop comes inside `ParkRecovery.minGap`, so no register is
    /// asked: its slots are filled all the same, and none gets two downloads.
    func testTwoQuickOffOnsLeaveEverySlotWithOneDownload() async {
        var up = false
        let reg = reg
        let r = rig(open: 6, retrying: 12) { up ? reg : nil }
        let first = r.slots.fipsStops()
        up = true
        for w in first { await w.value }
        await settle(r)
        XCTAssertEqual(r.slots.count(.new), 8)

        r.slots.startNew(nodeUp: true)
        XCTAssertEqual(r.slots.count(.open), 8)
        for w in r.slots.fipsStops() { await w.value }
        await settle(r)
        XCTAssertEqual(r.recovery.runs, 1, "the second stop is inside minGap")
        XCTAssertEqual(r.slots.parked, WakePool.size)
        XCTAssertEqual(r.slots.most, 1, "iOS wakes nobody for a session with two downloads")

        r.slots.startNew(nodeUp: true)
        let woke = await r.slots.answer("retry")
        XCTAssertTrue(woke)
        XCTAssertEqual(r.signed(), ["retry"])
    }

    /// The next wake can come before the last refill's downloads exist: its
    /// refill must not see those slots as empty.
    func testARefillRightAfterAnotherLeavesOneDownloadPerSlot() async {
        let r = rig(open: 0, retrying: 12)
        r.waker.pool.refill { _, _ in r.waker.pool.refill() }
        await settle(r)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(r.slots.count(.new), 8)
        XCTAssertEqual(r.slots.most, 1)
    }

    /// A restart (new port) asked for while a refill runs replaces its
    /// downloads, one per slot.
    func testARestartDuringARefillLeavesOneDownloadPerSlot() async {
        let r = rig(open: 0, retrying: 12)
        r.waker.pool.refill()
        r.waker.pool.restart()
        r.waker.pool.refill()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(r.slots.count(.retrying), 0, "the old ones are cancelled")
        XCTAssertEqual(r.slots.count(.new), WakePool.size)
        XCTAssertEqual(r.slots.most, 1)
    }

    /// FIPS stops with Meshign on screen and stays off longer than Meshign
    /// asks for it. Leaving Meshign fills the slots.
    func testLeavingMeshignFillsWhatFipsEndedOnScreen() async {
        let r = rig(open: 6, retrying: 12, foreground: true)
        for w in r.slots.fipsStops() { await w.value }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(r.slots.parked, 12, "nothing is filled on screen with no answer")

        r.waker.enteredBackground()
        await settle(r)
        XCTAssertEqual(r.slots.count(.new), 8)
        XCTAssertEqual(r.slots.most, 1)
        XCTAssertEqual(r.held(), 0)
        r.slots.startNew(nodeUp: true)
        let woke = await r.slots.answer("retry")
        XCTAssertTrue(woke, "nothing open at the node")
    }

    /// A refused wait (403) is not parked again with the same key, and an
    /// empty one not in the foreground, where it starts at once: either
    /// could go round and round.
    func testARefusedOrForegroundEmptyWaitIsNotParkedAgainByItself() async {
        let refused = rig(open: 0, retrying: 12)
        await refused.waker.woke(body: Data(), status: 403)
        let front = rig(open: 0, retrying: 12, foreground: true)
        await front.waker.woke(body: Data(), status: 200)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(refused.slots.count(.new), 0)
        XCTAssertEqual(front.slots.count(.new), 0)
    }
}
