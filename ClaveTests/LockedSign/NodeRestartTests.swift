import Network
import XCTest
@testable import Clave

/// 12 mini, 12-18: right after pairing, five parked waits came back empty in
/// the same second and the next request never woke Meshign. Most likely FIPS
/// Node restarted: new token, new app port, and Meshign only registered again
/// when it was opened. A node restart must not leave Meshign deaf: the empty
/// waits make it register again and park every slot on the new port, so the
/// next request still wakes it.
@MainActor
final class NodeRestartTests: XCTestCase {
    /// A parked-service stand-in: `park.register`, held `GET /park/wait`s
    /// (403 for a stale token), `restart()` and `request()`.
    final class FakeParkNode: @unchecked Sendable {
        private let lock = NSLock()
        private var listener: NWListener?
        private var held: [(conn: NWConnection, token: String)] = []
        private(set) var port: UInt16 = 0
        private(set) var token = ""
        private(set) var registers = 0
        private var gen = 0
        /// Between going down and coming back: `park.register` gets no answer.
        private(set) var down = false

        func start() async throws {
            let l = try NWListener(using: .tcp, on: .any)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            let ready = XCTestExpectation(description: "listening")
            l.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
            l.start(queue: .global())
            await XCTWaiter().fulfillment(of: [ready], timeout: 3)
            lock.withLock {
                listener = l
                port = l.port?.rawValue ?? 0
                gen += 1
                token = "tok\(gen)"
            }
        }

        /// The node's answer to `park.register` (none while it is down).
        func register() -> ParkWire.Registration? {
            lock.withLock {
                registers += 1
                return down ? nil : ParkWire.Registration(port: port, token: token, waitKey: "w" + token)
            }
        }

        /// A tunnel restart: every wait closed (the app reads an empty body),
        /// the app port gone, a new port and token.
        func restart(downFor: TimeInterval = 0) async throws {
            let (old, waits): (NWListener?, [NWConnection]) = lock.withLock {
                defer { held = []; down = true }
                return (listener, held.map(\.conn))
            }
            waits.forEach { $0.cancel() }
            old?.cancel()
            if downFor > 0 { try await Task.sleep(nanoseconds: UInt64(downFor * 1_000_000_000)) }
            try await start()
            lock.withLock { down = false }
        }

        /// Held waits with the current token.
        var parked: Int { lock.withLock { held.filter { $0.token == token }.count } }

        /// A client request: answers the newest held wait with one frame.
        func request(_ msg: String) -> Bool {
            guard let w: NWConnection = lock.withLock({ held.isEmpty ? nil : held.removeLast().conn }) else { return false }
            var body = Data([0x0A])
            body.append(try! JSONSerialization.data(withJSONObject: ["op": "in", "id": "f1", "conn": "m1", "msg": msg]))
            body.append(0x0A)
            w.send(content: body, isComplete: true, completion: .contentProcessed { _ in w.cancel() })
            return true
        }

        /// As the node's `watchWait`: a wait the app cancelled isn't held.
        private func forgetWhenClosed(_ c: NWConnection) {
            c.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                guard let self else { return }
                self.lock.withLock { self.held.removeAll { $0.conn === c } }
            }
        }

        private func accept(_ c: NWConnection) {
            c.start(queue: .global())
            readHead(c, Data())
        }

        private func readHead(_ c: NWConnection, _ got: Data) {
            c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] d, _, fin, err in
                guard let self else { return }
                var buf = got
                if let d { buf.append(d) }
                guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else {
                    if fin || err != nil { c.cancel() } else { self.readHead(c, buf) }
                    return
                }
                let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                let t = URLComponents(string: String(head.split(separator: " ").dropFirst().first ?? ""))?
                    .queryItems?.first { $0.name == "key" }?.value ?? ""
                let ok = self.lock.withLock { () -> Bool in
                    guard t == "w" + self.token else { return false }
                    let t = self.token
                    self.held.append((c, t))
                    return true
                }
                if ok {
                    c.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nConnection: close\r\n\r\n".utf8),
                           completion: .contentProcessed { _ in })
                    self.forgetWhenClosed(c)
                } else {
                    c.send(content: Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                           isComplete: true, completion: .contentProcessed { _ in c.cancel() })
                }
            }
        }
    }

    /// Slots as plain (foreground) URLSession downloads, reporting to the
    /// waker as the background ones report to LockedSign.
    final class LoopbackSlots: WakeSlots, @unchecked Sendable {
        let count: Int
        private let lock = NSLock()
        private var tasks: [Int: URLSessionDataTask] = [:]
        private let session = URLSession(configuration: .ephemeral)
        var url: (Int) -> URL? = { _ in nil }
        weak var waker: ParkWaker?

        init(count: Int) { self.count = count }

        func isParked(_ i: Int, _ done: @escaping @Sendable (Bool) -> Void) {
            let p = lock.withLock { tasks[i] != nil }
            DispatchQueue.global().async { done(p) }
        }

        func park(_ i: Int) {
            Task { @MainActor in
                guard let u = self.url(i) else { return }
                var t: URLSessionDataTask!
                t = self.session.dataTask(with: u) { [weak self] data, resp, err in
                    guard let self else { return }
                    let mine = self.lock.withLock { () -> Bool in
                        guard self.tasks[i] === t else { return false }
                        self.tasks[i] = nil
                        return true
                    }
                    guard mine else { return } // cancelled by Meshign
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    Task { @MainActor in
                        if let err, (err as NSError).code != NSURLErrorCancelled { await self.waker?.failed() }
                        else if err == nil { await self.waker?.woke(body: data ?? Data(), status: status) }
                    }
                }
                self.lock.withLock { self.tasks[i] = t }
                t.resume()
            }
        }

        func cancelAll() {
            let all: [URLSessionDataTask] = lock.withLock { defer { tasks = [:] }; return Array(tasks.values) }
            all.forEach { $0.cancel() }
        }
    }

    private func wait(_ what: String, seconds: Double = 5, _ cond: @escaping () -> Bool) async {
        for _ in 0..<Int(seconds * 20) where !cond() { try? await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(cond(), what)
    }

    func testAfterANodeRestartTheNextRequestStillWakes() async throws {
        try await restartAndRequest(downFor: 0)
    }

    /// 12 mini, 12-18 (#29 on the device): the waits close the moment the
    /// node goes down, and it was back only 16 s later, so the one register
    /// asked at once got no answer and Meshign gave up. It must keep asking
    /// (holding background time) until the node is back.
    func testANodeThatTakesAWhileToComeBackIsStillFound() async throws {
        try await restartAndRequest(downFor: 1.0)
    }

    private func restartAndRequest(downFor: TimeInterval) async throws {
        let node = FakeParkNode()
        try await node.start()
        let slots = LoopbackSlots(count: 3)
        var wakes: [(ParkWire.Registration, [ParkWire.In])] = []
        let recovery = ParkRecovery { node.register() }
        recovery.retryAfter = 0.2
        let waker = ParkWaker(
            pool: WakePool(slots: slots),
            recovery: recovery,
            foreground: { false },
            onWake: { reg, items in wakes.append((reg, items)) })
        var held = 0, released = 0
        waker.holdTime = { held += 1; return { released += 1 } }
        // As LockedSign does: frames once per id, the ids reset per node run.
        var ledger = FrameLedger()
        var handled: [String] = []
        waker.onNewRun = { ledger.newRun() }
        waker.onWake = { reg, items in
            wakes.append((reg, items))
            for case .frame(let id, _, _, let msg) in items where ledger.firstTime(id) { handled.append(msg) }
        }
        // A request before the restart used id f1 (the node numbers from f1).
        _ = ledger.firstTime("f1")
        slots.waker = waker
        slots.url = { [weak waker] i in waker?.registration.map { ParkWire.waitURL($0, slot: i) } }

        // Registered and parked, as on a foreground.
        waker.registration = node.register()
        waker.pool.restart()
        await wait("all three waits parked") { node.parked == 3 }

        try await node.restart(downFor: downFor)

        // The empty waits make Meshign register again, once, and park every
        // slot with the new token, in the background.
        await wait("parked again on the restarted node") { node.parked == 3 }
        XCTAssertEqual(recovery.runs, 1, "three empty waits make one recovery")
        XCTAssertGreaterThanOrEqual(held, 1, "background time held while it registers again")
        XCTAssertEqual(held, released)
        XCTAssertEqual(waker.registration?.token, node.token)
        XCTAssertEqual(wakes.first?.0.port, node.port, "a live line on the new port")

        // The next request wakes Meshign with its frame.
        XCTAssertTrue(node.request("[\"REQ\",\"x\"]"))
        await wait("woken with the request") {
            wakes.contains { $0.1 == [.frame(id: "f1", conn: "m1", peer: "", msg: "[\"REQ\",\"x\"]")] }
        }
        XCTAssertEqual(handled, ["[\"REQ\",\"x\"]"], "f1 of the new node run is a new frame, not a resend")
    }

    func testEmptyWaitsRegisterOncePerTenSeconds() async {
        var t = Date(timeIntervalSince1970: 1000)
        var calls = 0
        let r = ParkRecovery(now: { t }) { calls += 1; return ParkWire.Registration(port: 1, token: "a") }
        let cur = ParkWire.Registration(port: 1, token: "a")
        let first = await r.run(current: cur)
        XCTAssertEqual(first?.changed, false, "same node: no restart")
        let second = await r.run(current: cur)
        XCTAssertNil(second, "a second empty wait right after: skipped")
        t += ParkRecovery.minGap
        let third = await r.run(current: cur)
        XCTAssertNotNil(third)
        XCTAssertEqual(calls, 2)
    }
}
