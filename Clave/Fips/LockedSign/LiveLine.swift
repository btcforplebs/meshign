import Foundation
import Network
import UIKit
import os.log

private let logger = Logger(subsystem: "dev.nostr.clave", category: "locked-sign")

/// Meshign's line to FIPS Node's parked service while it is awake: the node
/// sends requests here instead of waking Meshign, and Meshign's replies go
/// back the same way.
///
/// - A heartbeat every 2 s. The node treats a line with no heartbeat for 5 s as
///   gone (a suspended app sends no FIN), and wakes a parked download instead.
/// - In the background it closes once nothing is left to do, just before iOS
///   suspends Meshign (`closeBeforeSuspend`), so the node wakes a parked
///   download at once instead of trusting a dead line for 5 s and sending
///   again 5 s after that. Never while a request is being signed or a reply
///   is going out.
/// - Otherwise only when iOS ends the background time (the expiration handler)
///   or the socket fails. No "close early when little time is left": in spike
///   T10 later wakes got 3–4 s, and that rule killed the line on every one.
@MainActor
final class LiveLine {
    static let heartbeatSeconds: TimeInterval = 2

    private var conn: NWConnection?
    private var hb: Timer?
    private var bg: UIBackgroundTaskIdentifier = .invalid
    private var buffer = Data()
    private var outbox: [Data] = []
    private var ready = false
    private var connectedAt: Date?
    private var current: ParkWire.Registration?
    private var idle: Timer?
    /// Writes the socket has not taken yet.
    private var writing = 0
    /// A line Meshign closed, until the node closes its end: a request it
    /// sent before it saw the close is still on it.
    private var closing: NWConnection?
    private var closingBuffer = Data()
    private var closingTimer: Timer?
    /// Closed before a suspend: a reply that comes later (an approval from
    /// the lock screen) opens a new line instead of being dropped.
    private var closedForSuspend = false

    /// A line made this recently is kept by a wake: a second wake right after
    /// the first (two waits answered together) must not drop the first's
    /// queued replies (Tron, #27). Older than this, the node may have dropped
    /// it (it treats 5 s without a heartbeat as gone).
    var freshFor: TimeInterval = 5
    /// Background time ends after this long with no frame in or reply out
    /// and nothing queued: the budget drains across wakes (spike T9).
    var idleSeconds: TimeInterval = 3

    /// Whether the line closes before Meshign is suspended: only while parked
    /// downloads can wake it. With none, a request sent to the line in
    /// Meshign's last seconds awake is better than one held until it opens.
    var closesBeforeSuspend: () -> Bool = { false }
    /// Requests at the signer now: the line stays while there are any.
    var signing: () -> Int = { 0 }
    /// How long to wait for the node to close its end.
    var closeWait: TimeInterval = 1
    var onLines: ((Data) -> Void)?
    var onClosed: (() -> Void)?

    /// Seams for tests; the app uses UIApplication.
    var background: () -> Bool = { UIApplication.shared.applicationState != .active }
    var beginTask: (@escaping () -> Void) -> UIBackgroundTaskIdentifier = { done in
        UIApplication.shared.beginBackgroundTask(withName: "meshign-live-line", expirationHandler: done)
    }
    var endTask: (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
    /// Whether background time is held now.
    var holdsBackgroundTime: Bool { bg != .invalid }

    var isOpen: Bool { conn != nil }

    /// Opens the line if none is open (foreground: keeps a working line).
    func open(_ reg: ParkWire.Registration) {
        guard conn == nil else { return }
        connect(reg)
    }

    /// On a wake: always a new connection. A line object left from before
    /// Meshign was suspended looks open but the node has dropped it, so it
    /// is closed first and nothing is written to it again.
    /// A line opened in the last `freshFor` seconds (by an earlier wake) is
    /// kept. Queued sends survive a reopen and go out on the new line.
    func reopen(_ reg: ParkWire.Registration) {
        // Kept only if it is to the same registration: after a node restart
        // the port and token are new, and the old line goes nowhere.
        if conn != nil, current == reg, let at = connectedAt, Date().timeIntervalSince(at) < freshFor {
            takeBackgroundTime()
            touch()
            return
        }
        if conn != nil { close("wake: fresh line", keepBackgroundTime: true, keepOutbox: true) }
        connect(reg)
    }

    /// Number of connections made, for tests.
    private(set) var connects = 0

    private func connect(_ reg: ParkWire.Registration) {
        guard let port = NWEndpoint.Port(rawValue: reg.port) else { return }
        connects += 1
        current = reg
        takeBackgroundTime()
        let c = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        conn = c
        connectedAt = Date()
        ready = false
        writing = 0
        closedForSuspend = false
        touch()
        c.stateUpdateHandler = { [weak self] st in
            Task { @MainActor in
                guard let self, self.conn === c else { return }
                switch st {
                case .ready:
                    self.ready = true
                    self.write(ParkWire.hello(token: reg.token))
                    let queued = self.outbox
                    self.outbox = []
                    queued.forEach { self.write($0) }
                case .failed(let e): self.close("failed: \(e.localizedDescription)")
                case .cancelled: self.close("cancelled")
                default: break
                }
            }
        }
        c.start(queue: .main)
        read(c)
        hb = Timer.scheduledTimer(withTimeInterval: Self.heartbeatSeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.send(ParkWire.heartbeat(), activity: false) }
        }
        logger.notice("[live] open to :\(reg.port, privacy: .public)")
        ParkLog.note("live line open")
    }

    /// Sends now, or once the line is up. A heartbeat is not `activity`.
    func send(_ line: Data, activity: Bool = true) {
        if conn == nil, activity, closedForSuspend, let reg = current {
            outbox.append(line)
            connect(reg)
            return
        }
        guard conn != nil else { return }
        if activity { touch() }
        if ready { write(line) } else { outbox.append(line) }
    }

    /// Not active (a wake relaunches Meshign in the background, or it is
    /// still inactive): the sign and its reply run under background time,
    /// until `idleSeconds` pass with nothing to do, iOS ends it, the line
    /// closes, or Meshign is foregrounded.
    private func takeBackgroundTime() {
        guard background(), bg == .invalid else { return }
        bg = beginTask { [weak self] in
            MainActor.assumeIsolated { self?.close("background time ended") }
        }
    }

    /// Meshign left the screen: it runs on under background time until it is
    /// idle, then the line closes, instead of being suspended with it open.
    func enteredBackground() {
        guard conn != nil, closesBeforeSuspend() else { return }
        takeBackgroundTime()
        touch()
    }

    /// A request left the signer: its reply gets the full idle time to go out.
    func signed() {
        if bg != .invalid { touch() }
    }

    /// Something happened on the line: restart the idle clock.
    private func touch() {
        idle?.invalidate()
        idle = Timer.scheduledTimer(withTimeInterval: idleSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.idleDone() }
        }
    }

    private func idleDone() {
        guard bg != .invalid else { return }
        // Not yet sent: wait for the line, unless iOS ends the time first.
        if !outbox.isEmpty { touch(); return }
        if conn != nil, closesBeforeSuspend() {
            // A request at the signer, or a reply the socket has not taken.
            if signing() > 0 || writing > 0 { touch(); return }
            closeBeforeSuspend()
            return
        }
        endTask(bg); bg = .invalid
        logger.notice("[live] background time ended early: idle")
        ParkLog.note("background time ended: idle")
    }

    /// Closes Meshign's end and keeps the background time until the node has
    /// closed its own (or `closeWait`), so iOS can't suspend Meshign with the
    /// node still trusting the line. What the node sent before it saw the
    /// close is handled on a new line (`late`); anything after goes to a
    /// parked download.
    private func closeBeforeSuspend() {
        guard let c = conn else { return }
        logger.notice("[live] idle: closing before suspend")
        ParkLog.note("live line closing before suspend: idle")
        hb?.invalidate(); hb = nil
        idle?.invalidate(); idle = nil
        endClosing()
        closing = c
        closingBuffer = buffer
        conn = nil
        buffer = Data()
        ready = false
        connectedAt = nil
        closedForSuspend = true
        c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        closingTimer = Timer.scheduledTimer(withTimeInterval: closeWait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.closed() }
        }
        onClosed?()
    }

    /// Read from a line Meshign is closing.
    private func late(_ data: Data?, ended: Bool) {
        if let data, !data.isEmpty {
            closingBuffer.append(data)
            if closingBuffer.count > LockedSign.maxBodyBytes { closed(); return }
            if let nl = closingBuffer.lastIndex(of: UInt8(ascii: "\n")) {
                let whole = Data(closingBuffer[...nl])
                closingBuffer = Data(closingBuffer[closingBuffer.index(after: nl)...])
                if conn == nil, let reg = current { connect(reg) }
                onLines?(whole)
            }
        }
        if ended { closed() }
    }

    /// The node closed its end, or `closeWait` passed: Meshign may be
    /// suspended now, unless a new line is open.
    private func closed() {
        guard closing != nil else { return }
        endClosing()
        guard conn == nil, bg != .invalid else { return }
        endTask(bg); bg = .invalid
        ParkLog.note("background time ended: line closed")
    }

    private func endClosing() {
        closingTimer?.invalidate(); closingTimer = nil
        closing?.cancel(); closing = nil
        closingBuffer = Data()
    }

    /// When the app comes to the foreground: it no longer needs the
    /// background time, and the line stays.
    func foregrounded() {
        idle?.invalidate(); idle = nil
        if bg != .invalid { endTask(bg); bg = .invalid }
    }

    /// A reopen on a wake keeps the time it runs under and what is queued.
    func close(_ why: String, keepBackgroundTime: Bool = false, keepOutbox: Bool = false) {
        endClosing()
        guard conn != nil || bg != .invalid else { return }
        logger.notice("[live] closed: \(why, privacy: .public)")
        ParkLog.note("live line closed: \(why)")
        hb?.invalidate(); hb = nil
        let c = conn
        conn = nil
        ready = false
        connectedAt = nil
        if !keepOutbox { outbox = [] }
        buffer = Data()
        c?.cancel()
        if !keepBackgroundTime {
            idle?.invalidate(); idle = nil
            if bg != .invalid { endTask(bg); bg = .invalid }
        }
        onClosed?()
    }

    private func write(_ d: Data) {
        guard let c = conn else { return }
        writing += 1
        c.send(content: d, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in
                guard let self, self.conn === c else { return }
                self.writing -= 1
            }
        })
    }

    private func read(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, fin, err in
            Task { @MainActor in
                guard let self else { return }
                if self.closing === c {
                    self.late(data, ended: fin || err != nil)
                    if self.closing === c { self.read(c) }
                    return
                }
                guard self.conn === c else { return }
                if let data, !data.isEmpty {
                    self.touch()
                    self.buffer.append(data)
                    // A line with no end in sight: not the node's protocol.
                    if self.buffer.count > LockedSign.maxBodyBytes { self.close("line too long"); return }
                    if let nl = self.buffer.lastIndex(of: UInt8(ascii: "\n")) {
                        let whole = self.buffer[...nl]
                        self.buffer = Data(self.buffer[self.buffer.index(after: nl)...])
                        self.onLines?(Data(whole))
                    }
                }
                if fin || err != nil { self.close(fin ? "node closed it" : "read error"); return }
                self.read(c)
            }
        }
    }
}
