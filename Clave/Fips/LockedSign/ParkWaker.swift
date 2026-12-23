import Foundation
import UIKit
import os.log

private let logger = Logger(subsystem: "dev.nostr.clave", category: "locked-sign")

/// What a parked download's answer means, and what Meshign does about it.
///
/// A wait the node answers with frames is a wake: Meshign signs them. A wait
/// that comes back with NO frames (the node closed it, or refused it: 403), or
/// fails to connect, most likely means FIPS Node restarted (12 mini, 12-18:
/// five waits came back empty at once and the next request never woke
/// Meshign). A restarted node has a new token and a new app port, so every
/// parked wait and the live line point at nothing, and Meshign used to stay
/// deaf until it was opened. Now it registers again right away, from the
/// background too, opens a live line on the new port (the node hands it what
/// it held meanwhile), and parks every slot again.
@MainActor
final class ParkWaker {
    /// The node's registration Meshign holds now. A different one is a new
    /// node run (each register after a restart gets a new app port), whose
    /// frame and stream ids start over: `onNewRun`.
    var registration: ParkWire.Registration? {
        didSet { if registration != oldValue, oldValue != nil { onNewRun?() } }
    }
    var onNewRun: (() -> Void)?

    let pool: WakePool
    let recovery: ParkRecovery
    /// Whether Meshign is in the foreground.
    var foreground: () -> Bool
    /// Frames to handle (may be empty: a re-register after a restart) and
    /// the registration to open the live line on.
    var onWake: (ParkWire.Registration, [ParkWire.In]) -> Void
    var onParked: ((Int) -> Void)?
    /// Holds background time while it registers again (the node may take
    /// seconds to come back); returns the call that ends it. A seam for tests.
    var holdTime: () -> (() -> Void) = {
        guard UIApplication.shared.applicationState != .active else { return {} }
        var id: UIBackgroundTaskIdentifier = .invalid
        id = UIApplication.shared.beginBackgroundTask(withName: "meshign-park-recover") {
            UIApplication.shared.endBackgroundTask(id); id = .invalid
        }
        return { if id != .invalid { UIApplication.shared.endBackgroundTask(id); id = .invalid } }
    }

    init(pool: WakePool, recovery: ParkRecovery, foreground: @escaping () -> Bool,
         onWake: @escaping (ParkWire.Registration, [ParkWire.In]) -> Void) {
        self.pool = pool
        self.recovery = recovery
        self.foreground = foreground
        self.onWake = onWake
    }

    /// A parked download came back. `status`: its HTTP status (0 if none).
    func woke(body: Data, status: Int) async {
        let items = status == 200 ? ParkWire.parse(body) : []
        if !items.isEmpty, let reg = registration {
            onWake(reg, items)
            refill()
            return
        }
        logger.notice("[wake] no frames (status \(status, privacy: .public)): the node may have restarted")
        ParkLog.note("wake with no frames (status \(status)): registering again")
        // The node closed it, as when FIPS is turned off. Fill the slot now:
        // the node may be off longer than Meshign may keep asking, and with
        // no answer nothing else fills it before Meshign is opened (12 mini,
        // 12-22). The saved port and wait key still hold when the node is
        // back; if not, `restart` replaces these. Not for a refused wait, and
        // not in the foreground: there a new one starts at once, and could
        // end the same way again and again.
        if status == 200, !foreground() { refill() }
        await recover()
    }

    /// A parked download failed (not cancelled by Meshign).
    func failed() async {
        await recover()
    }

    /// Meshign left the screen. Slots that FIPS emptied while it was on
    /// screen are still empty if FIPS Node didn't answer since, and only a
    /// wake would fill them: with none connected, none comes.
    func enteredBackground() {
        refill()
    }

    private func recover() async {
        let release = holdTime()
        defer { release() }
        guard let r = await recovery.run(current: registration) else { ParkLog.note("register again: skipped or no answer"); return }
        ParkLog.note("registered again (node restarted: \(r.changed))")
        registration = r.reg
        // A fresh line on the (maybe new) port: it takes the background time
        // and gets what the node held while nothing was registered.
        onWake(r.reg, [])
        if r.changed {
            logger.notice("[wake] node restarted: registered again, parking every slot on :\(r.reg.port, privacy: .public)")
            pool.restart { [weak self] n in self?.onParked?(n) }
        } else {
            refill()
        }
    }

    private func refill() {
        let release = holdTime()
        pool.refill { [weak self] have, added in
            ParkLog.note("refill: \(have) parked, \(added) added")
            self?.onParked?(have + added)
            release()
        }
    }
}

/// Registers again after a suspected node restart, at most once per `minGap`
/// and never two at a time: five waits closed together register once.
///
/// The waits close the moment the node goes down, before it is back: on the
/// 12 mini (12-18) the one register asked at once got no answer and the node
/// was up 16 s later. So a run keeps asking every `retryAfter` s, up to
/// `tries` times (about 30 s, the background time a wake gets).
@MainActor
final class ParkRecovery {
    static let minGap: TimeInterval = 10
    static let tries = 10
    static let retryAfter: TimeInterval = 2

    var tries = ParkRecovery.tries
    var retryAfter = ParkRecovery.retryAfter
    /// Registers attempted, for tests.
    private(set) var attempts = 0

    private let register: () async -> ParkWire.Registration?
    private let now: () -> Date
    private var running = false
    private var last: Date?
    /// Registers asked for, for tests.
    private(set) var runs = 0

    init(now: @escaping () -> Date = Date.init, register: @escaping () async -> ParkWire.Registration?) {
        self.now = now
        self.register = register
    }

    /// The new registration, and whether it differs from `current` (the
    /// node restarted). Nil if one ran in the last `minGap` s, one is
    /// running, or the node did not answer any of `tries` asks.
    func run(current: ParkWire.Registration?) async -> (reg: ParkWire.Registration, changed: Bool)? {
        let t = now()
        guard !running else { return nil }
        if let last, t.timeIntervalSince(last) < Self.minGap { return nil }
        running = true
        last = t
        runs += 1
        defer { running = false }
        for i in 0..<max(1, tries) {
            if i > 0 { try? await Task.sleep(nanoseconds: UInt64(retryAfter * 1_000_000_000)) }
            attempts += 1
            if let r = await register() { return (r, r != current) }
        }
        return nil
    }
}
