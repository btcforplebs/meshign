import Foundation

/// Parked waits: `size` background URLSession downloads, ONE per session,
/// each held open by FIPS Node until it has requests for Meshign.
///
/// Why this shape (spike T6–T10, RESEARCH/FIPS_IOS_WAKE_SPIKE_2026_12_18.md):
/// - A held download that the node answers wakes a suspended Meshign in about
///   0.1 s, or relaunches one the system killed.
/// - 20 tasks in ONE session never woke the app: iOS waits until the whole
///   session is done. One task per session does.
/// - A task created in the background starts only 130–160 s later, so the pool
///   is filled in the foreground, and every wake fills all the slots that are
///   empty. A slot that has a download is not a slot that is connected: after
///   the node was off, iOS may not reconnect the old ones for minutes (12
///   mini, 12-22: `12 parked, 0 added` with none open at the node). New ones
///   are what gets through then, so they are made at the first chance and not
///   when the pool runs low.
nonisolated protocol WakeSlots: AnyObject, Sendable {
    var count: Int { get }
    /// Whether slot `i` has its download now.
    func isParked(_ i: Int, _ done: @escaping @Sendable (Bool) -> Void)
    /// Starts slot `i`'s download.
    func park(_ i: Int)
    /// Cancels every slot's download.
    func cancelAll()
}

@MainActor
final class WakePool {
    static let size = 20

    let slots: WakeSlots
    /// A refill or restart is running, up to when its downloads exist. A
    /// second one meanwhile waits: it would see a slot as empty that is about
    /// to get its download, and iOS wakes nobody for a session with two.
    private var busy = false
    private var nextRestart: [(Int) -> Void]?
    private var nextRefill: [(Int, Int) -> Void]?

    init(slots: WakeSlots) { self.slots = slots }

    /// Pure: which slots to fill, given which are parked now.
    nonisolated static func plan(parked: [Bool]) -> [Int] {
        parked.indices.filter { !parked[$0] }
    }

    /// After a node restart every parked download points at a dead port or
    /// token: cancel them all and park every slot again, in the background
    /// too (a background-made task starts late, but a stale one never works).
    func restart(done: ((Int) -> Void)? = nil) {
        guard !busy else { nextRestart = (nextRestart ?? []) + [done].compactMap { $0 }; return }
        busy = true
        slots.cancelAll()
        for i in 0..<slots.count { slots.park(i) }
        done?(slots.count)
        settle()
    }

    /// Asks every slot, then fills the empty ones. `done(have, added)`.
    func refill(done: ((Int, Int) -> Void)? = nil) {
        guard !busy else { nextRefill = (nextRefill ?? []) + [done].compactMap { $0 }; return }
        let n = slots.count
        guard n > 0 else { done?(0, 0); return }
        busy = true
        var parked = Array(repeating: false, count: n)
        var left = n
        for i in 0..<n {
            slots.isParked(i) { p in
                Task { @MainActor in
                    parked[i] = p
                    left -= 1
                    guard left == 0 else { return }
                    // A restart is waiting: it replaces them all.
                    let fill = self.nextRestart == nil ? Self.plan(parked: parked) : []
                    for k in fill { self.slots.park(k) }
                    done?(parked.filter { $0 }.count, fill.count)
                    self.settle()
                }
            }
        }
    }

    /// `park` makes its download in a main-actor task of its own: this one
    /// runs after those, then starts what waited.
    private func settle() {
        Task { @MainActor in
            busy = false
            if let d = nextRestart {
                nextRestart = nil
                restart { n in d.forEach { $0(n) } }
            } else if let d = nextRefill {
                nextRefill = nil
                refill { have, added in d.forEach { $0(have, added) } }
            }
        }
    }
}
