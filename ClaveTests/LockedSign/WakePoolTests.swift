import XCTest
@testable import Clave

/// Gate G2: a pool of 20 parked waits, every empty slot filled at each
/// refill, in the background too (12 mini off/on test, 12-22).
final class FakeSlots: WakeSlots, @unchecked Sendable {
    let count: Int
    private let lock = NSLock()
    private var parked: [Bool]
    private(set) var parkCalls: [Int] = []

    init(count: Int = WakePool.size, parked: Int = 0) {
        self.count = count
        self.parked = (0..<count).map { $0 < parked }
    }

    var parkedCount: Int { lock.withLock { parked.filter { $0 }.count } }
    func fire(_ n: Int) { lock.withLock { var k = n; for i in parked.indices where parked[i] && k > 0 { parked[i] = false; k -= 1 } } }

    func isParked(_ i: Int, _ done: @escaping @Sendable (Bool) -> Void) {
        let p = lock.withLock { parked[i] }
        DispatchQueue.global().async { done(p) }
    }

    func park(_ i: Int) { lock.withLock { parked[i] = true; parkCalls.append(i) } }
    func cancelAll() { lock.withLock { parked = parked.map { _ in false } } }
}

@MainActor
final class WakePoolTests: XCTestCase {
    func testThePoolIsTwenty() {
        XCTAssertEqual(WakePool.size, 20)
    }

    func testEveryEmptySlotIsFilled() {
        for have in [0, 1, 5, 6, 12, 19, 20] {
            let parked = (0..<20).map { $0 < have }
            XCTAssertEqual(WakePool.plan(parked: parked), Array(have..<20), "at \(have) left")
        }
    }

    private func refill(_ pool: WakePool) async -> (Int, Int) {
        await withCheckedContinuation { k in pool.refill { k.resume(returning: ($0, $1)) } }
    }

    func testEachRefillBringsThePoolBackToTwenty() async {
        let slots = FakeSlots()
        let pool = WakePool(slots: slots)
        var r = await refill(pool)
        XCTAssertEqual(r.0, 0); XCTAssertEqual(r.1, 20)
        for used in [1, 8, 20] {
            slots.fire(used)
            r = await refill(pool)
            XCTAssertEqual(r.0, 20 - used); XCTAssertEqual(r.1, used)
            XCTAssertEqual(slots.parkedCount, 20)
        }
    }

    func testOneRefillAtATime() async {
        let slots = FakeSlots()
        let pool = WakePool(slots: slots)
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
            pool.refill()
            pool.refill { _, _ in k.resume() } // while the first is asking: waits for it
        }
        // Each slot is parked exactly once: no slot gets two downloads.
        XCTAssertEqual(slots.parkCalls.sorted(), Array(0..<20))
    }
}
