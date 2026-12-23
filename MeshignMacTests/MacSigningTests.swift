import AppKit
import SwiftUI
import XCTest
@testable import Clave

/// The whole way, with throwaway keys: a client's websocket on 127.0.0.1, the
/// Mac's door, the signer, and the answer back.
@MainActor
final class MacSigningTests: XCTestCase {
    private let bridge = FakeBridge()
    private var mac: MacMeshDoor!
    private var port: UInt16 = 0
    private let signerKey = MacSigningTests.key(), clientKey = MacSigningTests.key()
    private var signer = "", client = ""

    private static func key() -> Data { Data((0..<32).map { _ in UInt8.random(in: 1...254) }) }

    override func setUp() async throws {
        wipe()
        signer = try LightEvent.pubkeyHex(from: signerKey)
        client = try LightEvent.pubkeyHex(from: clientKey)
        try SharedKeychain.saveNsec(try Bech32.encode(hrp: "nsec", data: signerKey), for: signer)
        FipsResponseRoute.setDeliver { await FipsBunkerDoor.shared.deliver($0) }
        port = try MacDoorTests.freePort()
        mac = MacMeshDoor(bridge: bridge, door: .shared, port: port, address: { _ in "127.0.0.1" })
        await open()
        XCTAssertEqual(mac.state, .open)
    }

    override func tearDown() async throws {
        await mac.close()
        FipsBunkerDoor.shared.stop()
        FipsResponseRoute.setDeliver(nil)
        FipsDoorDispatch.onResult = nil
        SharedKeychain.deleteNsec(for: signer)
        wipe()
    }

    private func open() async { await mac.tick(node: .running, npub: "n", hasAccount: true) }

    private func wipe() {
        SharedStorage._removeLockForTesting()
        for k in [SharedConstants.connectedClientsKey, SharedConstants.clientPermissionsKey,
                  SharedConstants.activityLogKey, SharedConstants.pendingRequestsKey] {
            SharedConstants.sharedDefaults.removeObject(forKey: k)
        }
    }

    private func pair(_ trust: TrustLevel) {
        SharedStorage.saveClientPermissions(ClientPermissions(
            pubkey: client, trustLevel: trust, kindOverrides: [:],
            methodPermissions: ClientPermissions.defaultMethodPermissions, name: "Vault", url: nil, imageURL: nil,
            connectedAt: 1, lastSeen: 1, requestCount: 0, signerPubkeyHex: signer))
    }

    private let note = #"{"kind":1,"content":"hello from a Mac","tags":[],"created_at":1714078911}"#

    /// A paired app signs with no window, no iPhone and no relay.
    func testAFullTrustAppGetsItsPostSigned() async throws {
        pair(.full)
        let app = try await MacClient(port: port, key: clientKey, signer: signer)
        defer { app.close() }
        let pong = try await app.ask("ping", [])
        XCTAssertEqual(pong["result"] as? String, "pong")
        let answer = try await app.ask("sign_event", [note])
        XCTAssertNil(answer["error"] as? String)
        let signed = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(try XCTUnwrap(answer["result"] as? String).utf8)) as? [String: Any])
        XCTAssertEqual(signed["pubkey"] as? String, signer)
        XCTAssertEqual(signed["content"] as? String, "hello from a Mac")
        XCTAssertTrue(LightEvent.verify(event: signed), "the signature holds")
    }

    func testALowTrustAppWaitsForTheTapThenGetsItsAnswer() async throws {
        pair(.low)
        let app = try await MacClient(port: port, key: clientKey, signer: signer)
        defer { app.close() }
        let id = try await app.send("sign_event", [note])
        try await until("a request that waits") { SharedStorage.getPendingRequests().count == 1 }
        XCTAssertNil(try app.answer(to: id), "signed without a tap")
        let waits = try XCTUnwrap(SharedStorage.getPendingRequests().first)
        let outcome = await AppState.performApprove(waits)
        XCTAssertEqual(outcome, .signed)
        try await until("the answer") { try app.answer(to: id)?["result"] is String }
    }

    /// The node restarts: the app reconnects to the same port and signs on.
    func testAnAppSignsAgainAfterTheNodeRestarted() async throws {
        pair(.full)
        let first = try await MacClient(port: port, key: clientKey, signer: signer)
        _ = try await first.ask("ping", [])
        bridge.runID = "run-2"
        await open()
        XCTAssertEqual(mac.state, .open)
        first.close()
        let again = try await MacClient(port: port, key: clientKey, signer: signer)
        defer { again.close() }
        let answer = try await again.ask("sign_event", [note])
        XCTAssertNotNil(answer["result"] as? String)
    }

    /// Anyone on the mesh can connect. A key that isn't paired gets nothing
    /// signed.
    func testAStrangerGetsNothingSigned() async throws {
        pair(.full)
        let stranger = try await MacClient(port: port, key: Self.key(), signer: signer)
        defer { stranger.close() }
        let id = try await stranger.send("sign_event", [note])
        let app = try await MacClient(port: port, key: clientKey, signer: signer)
        defer { app.close() }
        _ = try await app.ask("sign_event", [note])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(try stranger.answer(to: id)?["result"] as? String)
        XCTAssertEqual(SharedStorage.getPendingRequests().count, 0, "and it can't put a prompt on screen")
    }

    /// Locked is about who opens Meshign. Full Trust keeps signing.
    func testTheDoorSignsWhileTheLockIsOn() async throws {
        pair(.full)
        let lock = SignerMode(device: SystemSignerModeDevice(), auth: MacLockTests.Auth(), lockStore: MacLockTests.Store(),
                              store: try XCTUnwrap(UserDefaults(suiteName: "MacSigningTests")))
        lock.turnOn()
        XCTAssertTrue(lock.isLocked)
        let app = try await MacClient(port: port, key: clientKey, signer: signer)
        defer { app.close() }
        let answer = try await app.ask("sign_event", [note])
        XCTAssertNotNil(answer["result"] as? String)
    }

    private func until(_ what: String, _ done: () throws -> Bool) async throws {
        for _ in 0..<250 {
            if try done() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out: \(what)")
    }
}

/// A NIP-46 client on a websocket.
final class MacClient: @unchecked Sendable {
    private let ws: URLSessionWebSocketTask
    private let key: Data
    private let signer: String
    private let lock = NSLock()
    private var got: [[Any]] = []

    init(port: UInt16, key: Data, signer: String) async throws {
        self.key = key
        self.signer = signer
        ws = URLSession.shared.webSocketTask(with: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)")))
        ws.resume()
        read()
        try await write(["REQ", "r", ["kinds": [24133], "authors": [signer], "#p": [try LightEvent.pubkeyHex(from: key)]]])
    }

    func close() { ws.cancel(with: .goingAway, reason: nil) }

    func send(_ method: String, _ params: [String]) async throws -> String {
        let id = UUID().uuidString
        let body = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params] as [String: Any])
        let ct = try LightCrypto.encrypt(privateKey: key, publicKey: try XCTUnwrap(Data(hexString: signer)),
                                         plaintext: String(decoding: body, as: UTF8.self))
        try await write(["EVENT", try LightEvent.sign(privateKey: key, kind: 24133, content: ct, tags: [["p", signer]]).toDict()])
        return id
    }

    func ask(_ method: String, _ params: [String]) async throws -> [String: Any] {
        let id = try await send(method, params)
        for _ in 0..<250 {
            if let a = try answer(to: id) { return a }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("no answer to \(method)")
        return [:]
    }

    func answer(to id: String) throws -> [String: Any]? {
        let events = lock.withLock { got.compactMap { $0.first as? String == "EVENT" ? $0.last as? [String: Any] : nil } }
        for ev in events {
            let plain = try LightCrypto.decrypt(privateKey: key, publicKey: try XCTUnwrap(Data(hexString: signer)),
                                                payload: try XCTUnwrap(ev["content"] as? String))
            if let o = try JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any], o["id"] as? String == id { return o }
        }
        return nil
    }

    private func write(_ msg: [Any]) async throws {
        try await ws.send(.string(String(decoding: try JSONSerialization.data(withJSONObject: msg), as: UTF8.self)))
    }

    private func read() {
        ws.receive { [weak self] r in
            guard let self, case .success(let m) = r else { return }
            if case .string(let s) = m, let a = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [Any] {
                self.lock.withLock { self.got.append(a) }
            }
            self.read()
        }
    }
}

/// Real clicks on the menu bar panel, with a second request waiting behind
/// the one on screen.
@MainActor
final class MacMenuClickTests: XCTestCase {
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
    }
    private final class Host<V: View>: NSHostingView<V> { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }

    private let signer = String(repeating: "a1", count: 32), client = String(repeating: "b2", count: 32)
    private var window: NSWindow!
    private let model = MacModel()

    override func setUp() async throws {
        _ = NSApplication.shared
        wipe()
        for i in 0..<2 {
            SharedStorage.queuePendingRequest(PendingRequest(
                id: "r\(i)", requestEventJSON: "{}", method: "sign_event", eventKind: i, clientPubkey: client,
                timestamp: Date().timeIntervalSince1970 - 2 + Double(i),
                responseRelayUrl: FipsResponseRoute.doorURL, signerPubkeyHex: signer))
        }
        model.appState.refreshPendingRequests()
        XCTAssertEqual(model.appState.freshPendingRequests.count, 2)
        window = KeyWindow(contentRect: .init(x: -4000, y: -4000, width: 300, height: 282), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = Host(rootView: MacMenuPanel(model: model))
        window.alphaValue = 0
        window.orderFrontRegardless()
    }

    override func tearDown() async throws { window.close(); wipe() }

    private func wipe() {
        for k in [SharedConstants.pendingRequestsKey, SharedConstants.activityLogKey] { SharedConstants.sharedDefaults.removeObject(forKey: k) }
    }

    /// Clicks where Deny is: the panel's rows are laid out from the top.
    private func click(_ n: Int) {
        for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let e = NSEvent.mouseEvent(with: t, location: .init(x: 86, y: 118), modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: n, pressure: 1) else { return }
            window.sendEvent(e)
        }
    }

    func testADoubleClickAnswersOneRequestOnly() async throws {
        click(1)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(model.appState.freshPendingRequests.count, 2, "a request that just came up can't be answered yet")

        let settle = Duration.seconds(NSEvent.doubleClickInterval + 0.4)
        try await Task.sleep(for: settle)
        click(1)
        try await Task.sleep(for: .milliseconds(150))
        click(2)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(model.appState.freshPendingRequests.count, 1, "the second click must not reach the next request")

        try await Task.sleep(for: settle)
        click(1)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(model.appState.freshPendingRequests.count, 0, "and a real click still works")
    }
}
