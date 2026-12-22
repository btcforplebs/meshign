import Network
import UIKit
import XCTest
@testable import Clave

/// The live line is closed before iOS suspends Meshign. FIPS Node trusts a
/// line for 5 s after its last heartbeat and sends a frame again only 5 s
/// after it went out, so a request sent to a line left open by a suspended
/// Meshign waited about 5 s, or twice that, for a parked download to take it
/// (meshign#33, the slow Full Trust post).
@MainActor
final class LiveLineCloseTests: XCTestCase {
    /// FIPS Node's delivery rules (fips-apple `ParkedService.deliver`,
    /// `ParkQueue.due`), on loopback: the live line while its heartbeat is at
    /// most 5 s old, else a parked download; again 5 s after, until `done`.
    final class ParkNode: @unchecked Sendable {
        static let liveStale: TimeInterval = 5
        static let resendAfter: TimeInterval = 5
        private struct Frame { let id: String, msg: String, queued: Date; var sent: Date? }

        private let q = DispatchQueue(label: "park-node")
        private let listener: NWListener
        private var pump: DispatchSourceTimer?
        private var live: NWConnection?
        private var heartbeat = Date.distantPast
        private var buffer = Data()
        private var frames: [Frame] = []
        private var answered: [String: TimeInterval] = [:]
        private var outs: [String] = []
        private var opened = 0
        private var frozen = false
        private var parked = true
        private var slowClose: TimeInterval = 0
        private(set) var port: UInt16 = 0

        init() throws { listener = try NWListener(using: .tcp, on: .any) }

        func start() async {
            let up = XCTestExpectation(description: "listening")
            listener.stateUpdateHandler = { if case .ready = $0 { up.fulfill() } }
            listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
            listener.start(queue: q)
            await XCTWaiter().fulfillment(of: [up], timeout: 3)
            port = listener.port?.rawValue ?? 0
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now(), repeating: 0.1)
            t.setEventHandler { [weak self] in self?.deliver() }
            t.resume()
            pump = t
        }

        func stop() { q.sync { pump?.cancel(); live?.cancel(); listener.cancel() } }

        /// iOS suspended the app: nothing it "sends" from now on is real.
        func freeze() { q.async { self.frozen = true } }
        /// No parked download is held ("Sign while locked" off, or iOS
        /// reopened none).
        func noWaits() { q.sync { parked = false } }
        /// The node takes this long to notice the app's close.
        func closeSlowly(_ s: TimeInterval) { q.sync { slowClose = s } }

        func request(_ id: String, msg: String = "[]") {
            q.async { self.frames.append(Frame(id: id, msg: msg, queued: Date())); self.deliver() }
        }

        /// Seconds a request waited for the parked download that took it.
        func waitTook(_ id: String) -> TimeInterval? { q.sync { answered[id] } }
        func isDone(_ id: String) -> Bool { q.sync { !frames.contains { $0.id == id } } }
        var hasLine: Bool { q.sync { live != nil } }
        var lines: Int { q.sync { opened } }
        var replies: [String] { q.sync { outs } }

        private func accept(_ c: NWConnection) {
            live?.cancel()
            live = c; opened += 1; buffer = Data(); heartbeat = Date(); frozen = false
            c.start(queue: q)
            read(c)
        }

        private func read(_ c: NWConnection) {
            c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] d, _, fin, err in
                guard let self, self.live === c else { return }
                if let d, !self.frozen { self.take(d) }
                if fin || err != nil {
                    self.q.asyncAfter(deadline: .now() + self.slowClose) {
                        c.cancel()
                        if self.live === c { self.live = nil; self.deliver() }
                    }
                    return
                }
                self.read(c)
            }
        }

        private func take(_ d: Data) {
            buffer.append(d)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let raw = Data(buffer[..<nl])
                buffer = Data(buffer[buffer.index(after: nl)...])
                guard let o = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { continue }
                switch o["op"] as? String {
                case "live": deliver()
                case "hb": heartbeat = Date()
                case "done": frames.removeAll { $0.id == o["id"] as? String }
                case "out": outs.append(o["msg"] as? String ?? "")
                default: break
                }
            }
        }

        private func deliver() {
            let now = Date()
            let due = frames.indices.filter { i in frames[i].sent.map { now.timeIntervalSince($0) >= Self.resendAfter } ?? true }
            if let live, now.timeIntervalSince(heartbeat) <= Self.liveStale {
                for i in due {
                    frames[i].sent = now
                    let o: [String: Any] = ["op": "in", "id": frames[i].id, "conn": "m1", "msg": frames[i].msg]
                    var d = (try? JSONSerialization.data(withJSONObject: o)) ?? Data()
                    d.append(0x0A)
                    live.send(content: d, completion: .contentProcessed { _ in })
                }
                return
            }
            live?.cancel(); live = nil
            guard parked else { return }
            for i in due {
                frames[i].sent = now
                if answered[frames[i].id] == nil { answered[frames[i].id] = now.timeIntervalSince(frames[i].queued) }
            }
        }
    }

    /// The app side of one test: a line whose frames are marked done, as
    /// `LockedSign.take` does, until iOS suspends it.
    @MainActor
    private final class App {
        let line = LiveLine()
        let node: ParkNode
        var suspended = false
        var got: [String] = []
        var onFrame: ((String) -> Void)?

        init(_ node: ParkNode, idle: TimeInterval = 0.6) {
            self.node = node
            line.idleSeconds = idle
            line.background = { true }
            line.beginTask = { [weak self] _ in self?.suspended = false; return UIBackgroundTaskIdentifier(rawValue: 9) }
            line.endTask = { [weak self] _ in self?.suspended = true; node.freeze() }
            line.closesBeforeSuspend = { true }
            line.onLines = { [weak self] d in
                guard let self, !self.suspended else { return }
                for case .frame(let id, _, _, _) in ParkWire.parse(d) {
                    self.got.append(id)
                    self.line.send(ParkWire.done(id))
                    self.onFrame?(id)
                }
            }
        }

        var reg: ParkWire.Registration { ParkWire.Registration(port: node.port, token: "t0k") }
    }

    private func until(_ what: String, _ seconds: TimeInterval = 5, _ cond: @escaping () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !cond(), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(cond(), what)
    }

    /// The gap itself: a request right after Meshign is suspended.
    func testARequestRightAfterSuspendGoesStraightToAWait() async throws {
        let node = try ParkNode(); await node.start()
        let app = App(node)
        app.line.reopen(app.reg)               // a wake
        await until("the line is up") { node.hasLine }
        node.request("r1")
        await until("the wake's request is handled on the line") { node.isDone("r1") }
        await until("background time ended") { app.suspended }
        node.request("r2")
        await until("a parked download takes the request", 12) { node.waitTook("r2") != nil }
        let took = node.waitTook("r2") ?? .infinity
        XCTAssertLessThan(took, 1, "the node must not trust a suspended Meshign's line")
        node.stop()
    }

    /// The person switches from Meshign to Nostr Vault and posts.
    func testLeavingTheAppClosesTheLineBeforeSuspend() async throws {
        let node = try ParkNode(); await node.start()
        let app = App(node)
        var inFront = true
        app.line.background = { !inFront }
        app.line.open(app.reg)
        await until("the line is up") { node.hasLine }
        XCTAssertFalse(app.line.holdsBackgroundTime)
        inFront = false
        app.line.enteredBackground()
        XCTAssertTrue(app.line.holdsBackgroundTime, "it runs on until the line is closed")
        node.request("soon")
        await until("a request in Meshign's last seconds is still handled on the line") { node.isDone("soon") }
        await until("suspended") { app.suspended }
        XCTAssertFalse(node.hasLine, "the node saw the close before Meshign was suspended")
        node.request("post")
        await until("a parked download takes it", 12) { node.waitTook("post") != nil }
        XCTAssertLessThan(node.waitTook("post") ?? .infinity, 1)
        node.stop()
    }

    /// The person leaves Meshign while it is still registering (Tron, #40):
    /// the line opens in the background and must still close before suspend.
    func testLeavingWhileRegisteringStillClosesTheLine() async throws {
        let node = try ParkNode(); await node.start()
        let line = LockedSign.shared.line
        let old = (line.idleSeconds, line.background, line.beginTask, line.endTask, line.closesBeforeSuspend)
        defer {
            line.close("test end")
            (line.idleSeconds, line.background, line.beginTask, line.endTask, line.closesBeforeSuspend) = old
            node.stop()
        }
        line.close("test start")
        var suspended = false
        line.idleSeconds = 0.6
        line.background = { true }
        line.beginTask = { _ in suspended = false; return UIBackgroundTaskIdentifier(rawValue: 9) }
        line.endTask = { _ in suspended = true; node.freeze() }
        line.closesBeforeSuspend = { true }

        LockedSign.shared.opened(ParkWire.Registration(port: node.port, token: "t0k"), inBackground: true)
        XCTAssertTrue(line.holdsBackgroundTime, "it runs on until the line is closed")
        await until("the line is up") { node.hasLine }
        await until("suspended") { suspended }
        XCTAssertFalse(line.isOpen)
        node.request("post")
        await until("a parked download takes it", 12) { node.waitTook("post") != nil }
        XCTAssertLessThan(node.waitTook("post") ?? .infinity, 1)

        // Still in front: the line stays, with no background time.
        LockedSign.shared.opened(ParkWire.Registration(port: node.port, token: "t0k"), inBackground: false)
        XCTAssertFalse(line.holdsBackgroundTime)
        XCTAssertTrue(line.isOpen)
    }

    /// The line never closes under a request at the signer, and its reply
    /// goes out before it does.
    func testTheLineStaysWhileARequestIsSigned() async throws {
        let node = try ParkNode(); await node.start()
        let app = App(node, idle: 0.3)
        let signing = SigningCount()
        app.line.signing = { signing.count }
        let line = app.line
        let dispatch = signing.counting({ _, _ in
            try? await Task.sleep(nanoseconds: 1_500_000_000) // five times the idle time
            // As ParkedLink.send: the reply hops to the main actor on its own.
            Task { @MainActor in line.send(ParkWire.out(conn: "m1", msg: Data("signed".utf8))) }
        }, done: { line.signed() })
        app.onFrame = { _ in Task.detached { await dispatch([:], "") } }
        line.reopen(app.reg)
        await until("the line is up") { node.hasLine }
        node.request("slow")
        await until("at the signer") { signing.count == 1 }
        try? await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertTrue(line.isOpen, "idle three times over, but a request is being signed")
        XCTAssertFalse(app.suspended)
        await until("the reply went out") { node.replies == ["signed"] }
        await until("then it closes") { app.suspended && !node.hasLine }
        XCTAssertEqual(signing.count, 0)
        XCTAssertEqual(node.lines, 1, "the reply went out on the same line")
        node.stop()
    }

    /// A request the node sent before it saw the close is handled at once, on
    /// a new line, and Meshign keeps its background time meanwhile.
    func testARequestThatCrossesTheCloseIsHandled() async throws {
        let node = try ParkNode(); await node.start()
        node.closeSlowly(0.6)
        let app = App(node)
        app.line.reopen(app.reg)
        await until("the line is up") { node.hasLine }
        await until("Meshign closed its end") { !app.line.isOpen }
        XCTAssertFalse(app.suspended, "not suspended before the node closed too")
        XCTAssertTrue(node.hasLine, "the node still trusts the line")
        node.request("crossing")
        await until("handled") { app.got == ["crossing"] }
        await until("its done goes out on a new line", 2) { node.isDone("crossing") }
        XCTAssertEqual(node.lines, 2)
        await until("closed again") { app.suspended && !node.hasLine }
        XCTAssertNil(node.waitTook("crossing"), "no wait was needed")
        node.stop()
    }

    /// The node never answers the close in time: a request it then sends to
    /// the dead line is not taken by Meshign, so a wait gets it.
    func testARequestAfterTheCloseWaitStillReachesAWait() async throws {
        let node = try ParkNode(); await node.start()
        node.closeSlowly(2)
        let app = App(node)
        app.line.closeWait = 0.2
        app.line.reopen(app.reg)
        await until("the line is up") { node.hasLine }
        await until("suspended") { app.suspended }
        XCTAssertTrue(node.hasLine, "the node still trusts the line")
        node.request("lost")
        await until("a parked download takes it", 12) { node.waitTook("lost") != nil }
        XCTAssertEqual(app.got, [], "never half-handled: a seen request is not signed twice")
        node.stop()
    }

    /// "Sign while locked" off: no parked downloads, so nothing changes. The
    /// line stays open and takes requests as long as Meshign still runs.
    func testWithNoParkedDownloadsTheLineIsLeftAlone() async throws {
        XCTAssertFalse(LiveLine().closesBeforeSuspend(), "off unless LockedSign turns it on")
        XCTAssertFalse(LockedSign.shared.isEnabled)
        XCTAssertFalse(LockedSign.shared.line.closesBeforeSuspend(), "the setting is off")
        let node = try ParkNode(); await node.start()
        node.noWaits()
        let app = App(node)
        app.line.closesBeforeSuspend = { false }
        var inFront = true
        app.line.background = { !inFront }
        app.line.open(app.reg)
        await until("the line is up") { node.hasLine }
        inFront = false
        app.line.enteredBackground()
        XCTAssertFalse(app.line.holdsBackgroundTime, "no background time is taken")
        try? await Task.sleep(nanoseconds: 1_200_000_000) // twice the idle time
        XCTAssertTrue(app.line.isOpen)
        node.request("r")
        await until("still handled on the line") { node.isDone("r") }
        XCTAssertEqual(node.lines, 1)
        app.line.close("test end"); node.stop()
    }

    /// An approval from the lock screen after the line closed: its reply
    /// opens a new line instead of being dropped.
    func testAReplyAfterTheCloseOpensANewLine() async throws {
        let node = try ParkNode(); await node.start()
        let app = App(node)
        app.line.reopen(app.reg)
        await until("the line is up") { node.hasLine }
        await until("suspended") { app.suspended }
        ParkedLink(conn: "m2", line: app.line) { _ in }.close()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(node.lines, 1, "the door closing a connection opens no line")
        app.line.send(ParkWire.out(conn: "m1", msg: Data("approved".utf8)))
        await until("the reply goes out") { node.replies == ["approved"] }
        XCTAssertEqual(node.lines, 2)
        await until("closed again") { app.suspended && !node.hasLine }
        node.stop()
    }
}
