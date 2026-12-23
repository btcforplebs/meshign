import Foundation
import Observation
import UIKit
import os.log

private let logger = Logger(subsystem: "dev.nostr.clave", category: "locked-sign")

/// "Sign while locked": Meshign runs the FIPS door itself and FIPS Node only
/// parks requests for it while it sleeps (PLANS/MESHIGN_LOCKED_SIGN_BUILD_PLAN
/// _2026_12_18.md). The key never leaves Meshign; the node routes bytes.
///
/// Since F2 FIPS Node runs no signer: mesh :4846 is served only while
/// Meshign holds a `park.register`. So Meshign registers and opens the live
/// line every time it comes to the foreground, whatever the setting, and
/// signs on its own door. The setting (OFF by default) adds the parked
/// downloads that wake Meshign while it sleeps; off, a request that comes
/// while Meshign is suspended waits for it (the node's one alert says so).
@MainActor
@Observable
final class LockedSign {
    static let shared = LockedSign()

    static let enabledKey = "lockedSign.enabled"
    static let appName = "meshign"

    enum State: Equatable {
        case off
        /// FIPS Node doesn't have the parked service yet.
        case unsupported
        case ready(parked: Int)
        case failed(String)
    }

    private(set) var state: State = .off
    private(set) var lastWake: Date?
    private(set) var signedSinceLaunch = 0

    /// The "Sign while locked" setting. Off by default.
    var isEnabled: Bool = UserDefaults.standard.bool(forKey: LockedSign.enabledKey) {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled { Task { await foreground() } } else { turnOff() }
        }
    }

    @ObservationIgnored private var registration: ParkWire.Registration? {
        didSet { waker.registration = registration }
    }

    /// A new node run (ParkWaker.onNewRun): its frame ids (f1, f2…) and
    /// stream ids (m1, m2…) start over, so what was seen or attached before
    /// means nothing now. Without this a request after a node restart was
    /// dropped as a "resend" (12 mini, 12-18).
    private func newNodeRun() {
        ledger.newRun()
        for l in links.values { if let id = l.doorId { FipsBunkerDoor.shared.detachParked(id) } }
        links = [:]
    }
    @ObservationIgnored private(set) lazy var slots = URLSessionWakeSlots(owner: self)
    @ObservationIgnored private lazy var pool = WakePool(slots: slots)
    @ObservationIgnored private lazy var waker: ParkWaker = {
        let w = ParkWaker(
            pool: pool,
            recovery: ParkRecovery { [weak self] in await self?.register() },
            foreground: { UIApplication.shared.applicationState != .background },
            onWake: { [weak self] reg, items in self?.handleWake(reg, items) })
        w.onParked = { [weak self] n in self?.showParked(n) }
        w.onNewRun = { [weak self] in self?.newNodeRun() }
        return w
    }()
    @ObservationIgnored let line = LiveLine()
    @ObservationIgnored private let signing = SigningCount()
    @ObservationIgnored private var ledger = FrameLedger()
    @ObservationIgnored private var links: [String: ParkedLink] = [:]
    @ObservationIgnored private var handlers: [String: () -> Void] = [:]

    private init() {
        line.onLines = { [weak self] d in self?.take(ParkWire.parse(d)) }
        line.onClosed = { [weak self] in self?.linesClosed() }
        // Only with parked downloads to wake Meshign again.
        line.closesBeforeSuspend = { [weak self] in self?.isEnabled ?? false }
        line.signing = { [signing] in signing.count }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.line.enteredBackground()
                if self.isEnabled { self.waker.enteredBackground() }
            }
        }
    }

    // MARK: - App events

    /// On launch and each time Meshign comes to the foreground.
    func foreground() async {
        useDoor()
        ParkLog.note("foreground (locked signing \(isEnabled ? "on" : "off"))")
        let previous = registration ?? Self.savedRegistration
        guard let reg = await register() else {
            // The setting is off: the caption stays "Off.", not "not supported".
            if !isEnabled { state = .off }
            return
        }
        opened(reg)
        guard isEnabled else { state = .off; return }
        // A node restart while Meshign was away left every parked download
        // on a dead port or token: park them all again.
        if reg != previous {
            ParkLog.note("foreground: new registration, parking every slot")
            pool.restart { [weak self] n in self?.showParked(n) }
        } else {
            pool.refill { [weak self] have, added in
                ParkLog.note("foreground: \(have) parked, \(added) added")
                self?.showParked(have + added)
            }
        }
    }

    /// The setting can go off while the pool fills: then it stays "Off.".
    private func showParked(_ n: Int) {
        guard isEnabled else { return }
        state = .ready(parked: n)
    }

    /// Opens the line after a register. That takes up to a second, and the
    /// person may have left Meshign meanwhile: then the line still has to
    /// close before iOS suspends it (Tron, #40).
    func opened(_ reg: ParkWire.Registration,
                inBackground: Bool = UIApplication.shared.applicationState == .background) {
        line.open(reg)
        if inBackground { line.enteredBackground() } else { line.foregrounded() }
    }

    /// `handleEventsForBackgroundURLSession`: iOS woke or relaunched Meshign
    /// because the node answered a parked download.
    func backgroundEvents(_ identifier: String, completion: @escaping () -> Void) {
        handlers[identifier] = completion
        slots.attach(identifier)
        ParkLog.note("background events for \(identifier)")
    }

    func sessionEventsDone(_ identifier: String) {
        handlers.removeValue(forKey: identifier)?()
    }

    /// A parked download came back: the node's queue, or nothing (the node
    /// restarted or refused it: ParkWaker registers again).
    func woke(body: Data, status: Int) async {
        guard isEnabled, let reg = registration ?? Self.savedRegistration else {
            logger.notice("[wake] answered download, but locked signing is off")
            return
        }
        if registration == nil { registration = reg }
        useDoor()
        ParkLog.note("woke: \(body.count) bytes, status \(status), app state \(UIApplication.shared.applicationState.rawValue)")
        await waker.woke(body: body, status: status)
    }

    func downloadFailed() async {
        guard isEnabled, let reg = registration ?? Self.savedRegistration else { return }
        if registration == nil { registration = reg }
        useDoor()
        await waker.failed()
    }

    private func handleWake(_ reg: ParkWire.Registration, _ items: [ParkWire.In]) {
        if !items.isEmpty { lastWake = Date() }
        // A FRESH live line first, never the old one: what comes next
        // arrives on it, not as a wake. The old one died while Meshign was
        // suspended (the node drops a line with no heartbeat for 5 s), so
        // replies written to it were lost (G3, 12 mini, 12-18). Reopening also
        // takes the background time the sign and its reply run under.
        line.reopen(reg)
        take(items)
    }

    // MARK: - Frames

    /// Frames handled per wait body or line batch; the rest get no `done`,
    /// so the node sends them again.
    static let maxFramesPerTake = 256
    /// A wait body or an unfinished line over this is dropped (a squatter
    /// on loopback, or a broken node, can't grow Meshign's memory).
    nonisolated static let maxBodyBytes = 1 << 20

    private func take(_ items: [ParkWire.In]) {
        for item in items.prefix(Self.maxFramesPerTake) {
            switch item {
            case .frame(let id, let conn, _, let msg):
                // The node re-sends a frame that got no `done` within 5 s:
                // each one is handed to the door once.
                if ledger.firstTime(id) {
                    link(for: conn).map { FipsBunkerDoor.shared.receiveParked(Data(msg.utf8), on: $0) }
                    signedSinceLaunch += 1
                }
                line.send(ParkWire.done(id))
            case .closed(let conn):
                if let l = links.removeValue(forKey: conn), let id = l.doorId { FipsBunkerDoor.shared.detachParked(id) }
            }
        }
    }

    private func link(for conn: String) -> UInt64? {
        if let l = links[conn], let id = l.doorId { return id }
        let l = ParkedLink(conn: conn, line: line) { [weak self] closed in
            // The door closed it (deadline, evict, unproven): forget it, so
            // the stream's next frame opens a new door connection.
            if self?.links[closed.conn] === closed { self?.links.removeValue(forKey: closed.conn) }
        }
        guard let id = FipsBunkerDoor.shared.attachParked(l) else { return nil }
        l.doorId = id
        links[conn] = l
        return id
    }

    private func linesClosed() {
        // Door connections stay: the node keeps the mesh streams, and a reply
        // sent while the line is down is queued on the line until it reopens.
    }

    // MARK: - Door and node

    private var doorWired = false

    /// Replies go to the in-app door, the only one since F2.
    private func useDoor() {
        guard !doorWired else { return }
        doorWired = true
        FipsResponseRoute.setDeliver { await FipsBunkerDoor.shared.deliver($0) }
        FipsBunkerDoor.dispatch = signing.counting(FipsBunkerDoor.dispatch) { [weak self] in
            self?.line.signed()
        }
        FipsDoorDispatch.onResult = { result in
            if result?.status == "pending" { SharedSignal.post(SharedSignal.pending) }
        }
    }

    /// The setting went off: the parked downloads are cancelled so the node
    /// stops waking Meshign. The registration, live line and door stay: they
    /// are how Meshign signs at all while it is open.
    private func turnOff() {
        state = .off
        slots.cancelAll()
    }

    private func register() async -> ParkWire.Registration? {
        // Renew with the credentials we hold; a restarted node in standby takes them by hash.
        let held = registration ?? Self.savedRegistration
        let req = ParkWire.registerRequest(app: Self.appName, token: held?.token, waitKey: held?.waitKey)
        let reply = await Task.detached { FipsNodeBridge.ask(req, timeout: 1) }.value
        switch reply.flatMap(ParkWire.parseRegister) {
        case .ok(let r):
            ParkLog.note("registered: app port \(r.port)")
            registration = r
            Self.savedRegistration = r
            return r
        case .unsupported, .none:
            ParkLog.note(reply == nil ? "register: no answer from FIPS Node" : "register: unsupported")
            state = .unsupported
        case .refused(let why):
            ParkLog.note("register refused: \(why)")
            state = .failed(why)
        }
        return nil
    }

    /// The last registration, for a relaunch straight into a wake. In
    /// Meshign's Keychain group (`SharedKV`), not UserDefaults: the FIPS Node
    /// keeps serving the app that registered last, even after it is turned
    /// off and on, and takes its held requests only with this token, so it
    /// must outlive a reinstall. The test wipe deletes it with the rest.
    static var savedRegistration: ParkWire.Registration? {
        get {
            let kv = SharedConstants.sharedDefaults, d = UserDefaults.standard
            if kv.integer(forKey: "lockedSign.port") == 0, d.integer(forKey: "lockedSign.port") > 0 {
                // Saved by an older build: move it.
                kv.set(d.integer(forKey: "lockedSign.port"), forKey: "lockedSign.port")
                kv.set(d.string(forKey: "lockedSign.token"), forKey: "lockedSign.token")
                d.removeObject(forKey: "lockedSign.port"); d.removeObject(forKey: "lockedSign.token")
            }
            let p = kv.integer(forKey: "lockedSign.port")
            guard p > 0, let t = kv.string(forKey: "lockedSign.token") else { return nil }
            return ParkWire.Registration(port: UInt16(p), token: t, waitKey: kv.string(forKey: "lockedSign.waitKey") ?? "")
        }
        set {
            let kv = SharedConstants.sharedDefaults
            kv.set(newValue.map { Int($0.port) }, forKey: "lockedSign.port")
            kv.set(newValue?.token, forKey: "lockedSign.token")
            kv.set(newValue?.waitKey, forKey: "lockedSign.waitKey")
        }
    }

    var parkedWaitURL: (Int) -> URL? {
        { [weak self] slot in
            guard let r = self?.registration ?? Self.savedRegistration else { return nil }
            return ParkWire.waitURL(r, slot: slot)
        }
    }
}

/// Requests at the signer now, so the live line is not closed under one.
nonisolated final class SigningCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.withLock { n } }

    /// `dispatch`, counted from its start until its reply was handed to the
    /// door; then `done`, on the main actor after that reply's own hop there.
    func counting(_ dispatch: @escaping @Sendable ([String: Any], String) async -> Void,
                  done: @escaping @MainActor @Sendable () -> Void) -> @Sendable ([String: Any], String) async -> Void {
        // A function, not a closure: it runs in its caller's isolation, as
        // the door's own `dispatch` does.
        @Sendable nonisolated(nonsending) func counted(_ ev: [String: Any], _ account: String) async {
            lock.withLock { n += 1 }
            await dispatch(ev, account)
            await done()
            lock.withLock { n -= 1 }
        }
        return counted
    }
}

/// Frame ids already handed to the door (the node re-sends until `done`).
nonisolated struct FrameLedger {
    static let keep = 2048
    private var order: [String] = []
    private var seen: Set<String> = []

    /// The node restarted: its ids start over, so none seen before counts.
    mutating func newRun() {
        order = []
        seen = []
    }

    /// True the first time `id` is seen.
    mutating func firstTime(_ id: String) -> Bool {
        guard seen.insert(id).inserted else { return false }
        order.append(id)
        if order.count > Self.keep { seen.remove(order.removeFirst()) }
        return true
    }
}

/// A client's mesh stream, held by FIPS Node, as one door connection.
final class ParkedLink: DoorLink {
    let conn: String
    nonisolated(unsafe) var doorId: UInt64?
    private weak var line: LiveLine?
    private let onClose: @MainActor (ParkedLink) -> Void

    init(conn: String, line: LiveLine, onClose: @escaping @MainActor (ParkedLink) -> Void) {
        self.conn = conn; self.line = line; self.onClose = onClose
    }

    nonisolated func send(_ text: Data) {
        let out = ParkWire.out(conn: conn, msg: text)
        Task { @MainActor [weak self] in self?.line?.send(out) }
    }

    nonisolated func close() {
        let out = ParkWire.close(conn: conn)
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Not activity: only a reply opens a line again after it closed
            // for a suspend, not the door dropping a stranger's connection.
            self.line?.send(out, activity: false)
            self.onClose(self)
        }
    }
}

/// The real slots: background sessions `meshign.wake.<i>`, one download each.
final class URLSessionWakeSlots: NSObject, WakeSlots, URLSessionDownloadDelegate, @unchecked Sendable {
    static let prefix = "meshign.wake."
    nonisolated let count = WakePool.size
    private weak var owner: LockedSign?
    nonisolated(unsafe) private var sessions: [String: URLSession] = [:]
    private let lock = NSLock()

    init(owner: LockedSign) { self.owner = owner }

    nonisolated private func session(_ id: String) -> URLSession {
        lock.lock(); defer { lock.unlock() }
        if let s = sessions[id] { return s }
        let c = URLSessionConfiguration.background(withIdentifier: id)
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        c.timeoutIntervalForRequest = 7 * 86400
        c.timeoutIntervalForResource = 7 * 86400
        c.allowsCellularAccess = true
        let s = URLSession(configuration: c, delegate: self, delegateQueue: nil)
        sessions[id] = s
        return s
    }

    nonisolated func attach(_ identifier: String) {
        guard identifier.hasPrefix(Self.prefix) else { return }
        _ = session(identifier)
    }

    nonisolated func isParked(_ i: Int, _ done: @escaping @Sendable (Bool) -> Void) {
        session(Self.prefix + "\(i)").getAllTasks { done(!$0.isEmpty) }
    }

    nonisolated func park(_ i: Int) {
        Task { @MainActor [weak self] in
            // The setting can go off while a refill or a register runs.
            guard let self, self.owner?.isEnabled == true else { return }
            guard let url = self.owner?.parkedWaitURL(i) else { ParkLog.note("park slot \(i): no registration"); return }
            self.session(Self.prefix + "\(i)").downloadTask(with: url).resume()
            ParkLog.note("park slot \(i) (app state \(UIApplication.shared.applicationState.rawValue))")
        }
    }

    nonisolated func cancelAll() {
        for i in 0..<count { session(Self.prefix + "\(i)").getAllTasks { $0.forEach { $0.cancel() } } }
    }

    nonisolated func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Over the cap, or a size it can't read: dropped unread (the node
        // re-sends what got no `done`).
        let size = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? .max
        let body = size <= LockedSign.maxBodyBytes ? ((try? Data(contentsOf: location)) ?? Data()) : Data()
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        Task { @MainActor [weak self] in await self?.owner?.woke(body: body, status: status) }
    }

    nonisolated func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, (error as NSError).code != NSURLErrorCancelled else { return }
        let e = error as NSError
        ParkLog.note("download failed on \(s.configuration.identifier ?? "?"): \(e.domain) \(e.code)")
        Task { @MainActor [weak self] in await self?.owner?.downloadFailed() }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession s: URLSession) {
        let id = s.configuration.identifier ?? ""
        Task { @MainActor [weak self] in self?.owner?.sessionEventsDone(id) }
    }
}
