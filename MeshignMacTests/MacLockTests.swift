import AppKit
import SwiftUI
import XCTest
@testable import Clave

/// What a Mac adds to the iPhone's lock rules (`SignerModeTests`, which run
/// here too), and the words on the status line and the lock.
@MainActor
final class MacLockTests: XCTestCase {
    final class Auth: SignerAuthenticator {
        var canAuthenticate = true
        var result = true
        func authenticate(reason: String) async -> Bool { result }
        func cancel() {}
    }

    final class Store: SignerLockStore {
        var state = SignerLockState.off
        func read() -> SignerLockState { state }
        func save() -> Bool { state = .on; return true }
        func clear() { state = .off }
    }

    private let auth = Auth()
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: "MacLockTests"))
        defaults.removePersistentDomain(forName: "MacLockTests")
    }

    private func make(_ store: Store? = nil, delay: Duration = .seconds(60)) -> SignerMode {
        SignerMode(device: SystemSignerModeDevice(), auth: auth, lockStore: store ?? Store(), store: defaults, saverDelay: delay)
    }

    /// What `MacModel.left` does on a closed window, a locked screen, sleep
    /// and another user's login.
    private func leave(_ lock: SignerMode) { lock.didEnterBackground(); lock.didBecomeActive() }

    func testLeavingTheMacLocks() async {
        let lock = make()
        lock.turnOn()
        await lock.unlock()
        XCTAssertFalse(lock.isCovered)
        leave(lock)
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(lock.isCovered)
        auth.result = false
        await lock.unlock()
        XCTAssertTrue(lock.isLocked, "a wrong password stays locked")
        auth.result = true
        await lock.unlock()
        XCTAssertFalse(lock.isCovered)
    }

    func testLeavingWithTheLockOffHidesNothing() {
        let lock = make()
        leave(lock)
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(lock.isCovered)
    }

    func testAMinuteWithoutUseLocks() async throws {
        let lock = make(delay: .milliseconds(80))
        lock.turnOn()
        await lock.unlock()
        XCTAssertFalse(lock.isLocked)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(lock.isLocked)
    }

    func testALockedMeshignOpensLocked() {
        let store = Store()
        make(store).turnOn()
        XCTAssertTrue(make(store).isCovered)
    }

    /// Links open the window; locked, nothing is shown of them yet.
    func testALinkWaitsForTheUnlock() async throws {
        let lock = make()
        lock.turnOn()
        var opened: [URL] = []
        let url = try XCTUnwrap(URL(string: "meshign://connect?x=1"))
        lock.open(url) { opened.append($0) }
        XCTAssertEqual(opened, [])
        XCTAssertTrue(lock.isWaiting)
        await lock.unlock()
        XCTAssertEqual(opened, [url])
    }

    /// The sheets of a covered window go with it: on a Mac they are windows.
    func testSheetsComeDownWithTheLock() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 200), styleMask: .titled, backing: .buffered, defer: false)
        let sheet = NSWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 100), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        sheet.isReleasedWhenClosed = false
        window.alphaValue = 0
        sheet.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        window.beginSheet(sheet)
        XCTAssertEqual(window.sheets, [sheet])
        MacModel.dropSheets()
        XCTAssertEqual(window.sheets, [])
    }

    // MARK: Quit

    private final class Delegate: NSObject, NSApplicationDelegate {
        var asked = 0
        /// Stays alive for the next test; being asked means macOS let it quit.
        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { asked += 1; return .terminateCancel }
    }

    /// Without `letQuit`, macOS drops the quit and never asks the delegate.
    func testQuitWorksWithASheetOpen() async throws {
        let app = NSApplication.shared
        let saved = app.delegate, delegate = Delegate()
        app.delegate = delegate
        defer { app.delegate = saved }
        let (window, sheet) = windowWithSheet()
        defer { window.endSheet(sheet); window.close() }
        app.terminate(nil)
        XCTAssertEqual(delegate.asked, 0, "macOS changed: the sheet no longer blocks a plain quit")
        MacModel.quit()
        XCTAssertEqual(delegate.asked, 1)
    }

    /// The Dock's Quit and a log out don't come through `MacModel.quit`.
    func testAQuitFromOutsideWorksToo() async throws {
        let model = MacModel()
        model.wireQuit()
        let (window, sheet) = windowWithSheet()
        defer { window.endSheet(sheet); window.close() }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(window.preventsApplicationTerminationWhenModal)
        XCTAssertFalse(sheet.preventsApplicationTerminationWhenModal)
    }

    private func windowWithSheet() -> (NSWindow, NSWindow) {
        _ = NSApplication.shared
        func make() -> NSWindow {
            let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: .titled, backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.alphaValue = 0
            return w
        }
        let window = make(), sheet = make()
        window.orderBack(nil)
        window.beginSheet(sheet)
        return (window, sheet)
    }

    /// The window that locks when it closes is known by itself, not by a name.
    func testTheMainWindowIsKnownWhateverItsName() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Color.clear.background(WindowReader { MacModel.shared.window = $0 }))
        window.layoutIfNeeded()
        XCTAssertTrue(MacModel.isMain(window))
        XCTAssertFalse(MacModel.isMain(NSWindow()))
        MacModel.shared.window = nil
    }

    // MARK: Words

    func testReadyOnlyWhenRequestsCanGetIn() {
        func line(_ a: Bool, _ n: FipsSignerNode.State, _ d: MacMeshDoor.State) -> MacStatusLine {
            MacStatusLine(hasAccount: a, node: n, door: d)
        }
        XCTAssertEqual(line(true, .running, .open).text, "Ready to sign")
        for d in [MacMeshDoor.State.closed, .opening, .blocked("Why.")] {
            XCTAssertNotEqual(line(true, .running, d).tone, .good, "\(d)")
        }
        XCTAssertNotEqual(line(false, .running, .open).tone, .good)
        XCTAssertEqual(line(true, .running, .blocked("Why.")).text, "Why.")
        XCTAssertEqual(line(true, .failed("FIPS Node is off."), .closed).text, "FIPS Node is off.")
        XCTAssertEqual(MacMenuIcon.symbol(waiting: true, tone: .bad), "bell.badge.fill")
        XCTAssertNotEqual(MacMenuIcon.symbol(waiting: false, tone: .bad), MacMenuIcon.symbol(waiting: false, tone: .good))
    }

    func testTheLockSaysNoMoreThanThatSomethingWaits() {
        XCTAssertEqual(MacLockView.text(waiting: true, needsPasscode: false, unsure: false), "A request is waiting.")
        XCTAssertNotNil(SignerModeRow.reason(.noPasscode))
        XCTAssertNotNil(SignerModeRow.reason(.notSaved))
        XCTAssertNil(SignerModeRow.reason(.started))
    }

    func testTheSharedScreensSayMac() {
        XCTAssertEqual(Here.device, "Mac")
        XCTAssertEqual(Here.keychain, "Mac's Keychain")
    }

    // MARK: Clipboard

    func testASecretLeavesTheClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clip = UIPasteboard(board)
        func copySecret(_ seconds: TimeInterval) {
            clip.setItems([["public.utf8-plain-text": "nsec-test"]],
                          options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(seconds)])
        }
        copySecret(0.1)
        XCTAssertEqual(clip.string, "nsec-test")
        XCTAssertTrue(board.types?.contains(UIPasteboard.concealed) == true, "clipboard managers skip it")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(clip.string)

        copySecret(60)
        clip.clearSecret() // quit
        XCTAssertNil(clip.string)

        copySecret(0.1)
        board.clearContents()
        board.setString("copied since", forType: .string)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(clip.string, "copied since", "only our own secret is taken away")
    }

    /// A crash or force quit takes the timer with it.
    func testTheNextLaunchClearsASecretACrashLeft() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func crashWithASecret() {
            UIPasteboard(board, defaults: defaults).setItems([["public.utf8-plain-text": "nsec-test"]],
                                                             options: [.expirationDate: Date().addingTimeInterval(60)])
        }
        crashWithASecret()
        XCTAssertFalse(defaults.dictionaryRepresentation().values.contains { "\($0)".contains("nsec-test") })
        UIPasteboard(board, defaults: defaults).clearLeftSecret()
        XCTAssertNil(board.string(forType: .string))

        crashWithASecret()
        board.clearContents()
        board.setString("copied since", forType: .string)
        UIPasteboard(board, defaults: defaults).clearLeftSecret()
        XCTAssertEqual(board.string(forType: .string), "copied since")
    }
}
