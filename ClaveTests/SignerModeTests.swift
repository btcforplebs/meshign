import Security
import UserNotifications
import XCTest
@testable import Clave

@MainActor
final class SignerModeTests: XCTestCase {
    final class FakeDevice: SignerModeDevice {
        var brightness: CGFloat = 0.7
        var idleTimerDisabled = false
    }

    /// Answers with `result`, or waits for `answer(_:)` when `holds` is set.
    final class FakeAuth: SignerAuthenticator {
        var canAuthenticate = true
        var result = true
        var holds = false
        private(set) var asked = 0
        private(set) var cancelled = 0
        private var waiting: CheckedContinuation<Bool, Never>?

        func authenticate(reason: String) async -> Bool {
            asked += 1
            guard holds else { return result }
            return await withCheckedContinuation { waiting = $0 }
        }
        func answer(_ ok: Bool) { waiting?.resume(returning: ok); waiting = nil }
        func cancel() { cancelled += 1 }
    }

    /// The keychain entry. A second mode with the same one is the app reopened,
    /// or installed again.
    final class FakeLockStore: SignerLockStore {
        var state = SignerLockState.off
        var saves = true
        private(set) var reads = 0
        func read() -> SignerLockState { reads += 1; return state }
        func save() -> Bool { if saves { state = .on }; return saves }
        func clear() { state = .off }
    }

    private final class Request { var waits = false }

    private var store: UserDefaults!
    private let suite = "SignerModeTests"
    private var device = FakeDevice()
    private var auth = FakeAuth()
    private var lockStore = FakeLockStore()
    private var now = Date(timeIntervalSince1970: 1_000)

    override func setUp() async throws {
        store = UserDefaults(suiteName: suite)
        store.removePersistentDomain(forName: suite)
        device = FakeDevice()
        auth = FakeAuth()
        lockStore = FakeLockStore()
    }

    override func tearDown() async throws {
        store.removePersistentDomain(forName: suite)
    }

    /// A second call with the same store is the app reopened after a force quit.
    private func make(_ delay: Duration = .seconds(60)) -> SignerMode {
        SignerMode(device: device, auth: auth, lockStore: lockStore, store: store, saverDelay: delay,
                   rereadDelay: .milliseconds(30)) { [unowned self] in now }
    }

    private func settle() async { for _ in 0..<10 { await Task.yield() } }

    // MARK: Rule 1: locked behind the saver

    func testTurningOnLocksDimsAndKeepsTheScreenOn() {
        let mode = make()
        XCTAssertEqual(mode.turnOn(), .started)
        XCTAssertTrue(mode.isOn)
        XCTAssertTrue(mode.isLocked)
        XCTAssertTrue(mode.isCovered)
        XCTAssertTrue(device.idleTimerDisabled)
        XCTAssertEqual(device.brightness, SignerMode.minimumBrightness)
    }

    func testATapOpensTheAppOnlyAfterTheUnlock() async {
        let mode = make()
        mode.turnOn()
        auth.holds = true
        let tap = Task { await mode.unlock() }
        await settle()
        XCTAssertEqual(auth.asked, 1)
        XCTAssertTrue(mode.isCovered, "covered while the prompt is up")
        XCTAssertEqual(device.brightness, 0.7, "the prompt is readable")
        auth.answer(true)
        await tap.value
        XCTAssertFalse(mode.isLocked)
        XCTAssertFalse(mode.isCovered)
        XCTAssertEqual(device.brightness, 0.7)
        XCTAssertTrue(device.idleTimerDisabled)
    }

    func testCancelOrFailGoesBackToTheSaver() async {
        let mode = make()
        mode.turnOn()
        auth.result = false
        await mode.unlock()
        XCTAssertTrue(mode.isLocked)
        XCTAssertTrue(mode.isCovered)
        XCTAssertEqual(device.brightness, SignerMode.minimumBrightness)
        auth.result = true
        await mode.unlock()
        XCTAssertFalse(mode.isLocked, "the next tap asks again")
    }

    func testMoreTapsDontStackPrompts() async {
        let mode = make()
        mode.turnOn()
        auth.holds = true
        let tap = Task { await mode.unlock() }
        await settle()
        await mode.unlock()
        XCTAssertEqual(auth.asked, 1)
        XCTAssertTrue(mode.isLocked)
        auth.answer(false)
        await tap.value
    }

    func testItLocksAgainWhenTheSaverReturns() async throws {
        let mode = make(.milliseconds(50))
        mode.turnOn()
        await mode.unlock()
        XCTAssertFalse(mode.isLocked)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(mode.isLocked)
        XCTAssertEqual(device.brightness, SignerMode.minimumBrightness)
        await mode.unlock()
        XCTAssertEqual(auth.asked, 2)
        XCTAssertEqual(device.brightness, 0.7, "the first saved brightness comes back, not the minimum")
    }

    func testAWaitingRequestDoesNotKeepTheAppOpen() async throws {
        let mode = make(.milliseconds(50))
        mode.requestWaits = { true }
        mode.turnOn()
        await mode.unlock()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(mode.isLocked, "an open approval left alone locks like the rest")
    }

    func testTheBackgroundLocks() async {
        let mode = make()
        mode.turnOn()
        await mode.unlock()
        mode.willDeactivate()
        mode.didEnterBackground()
        XCTAssertTrue(mode.isLocked)
        XCTAssertTrue(mode.isCovered)
        XCTAssertEqual(device.brightness, 0.7, "the next app gets the brightness back")
        mode.didBecomeActive()
        XCTAssertTrue(mode.isLocked)
        XCTAssertTrue(mode.isCovered)
        XCTAssertEqual(device.brightness, SignerMode.minimumBrightness)
    }

    func testAnUnlockThatLandsAfterTheAppLeftDoesNotOpenIt() async {
        let mode = make()
        mode.turnOn()
        auth.holds = true
        let tap = Task { await mode.unlock() }
        await settle()
        mode.willDeactivate()
        mode.didEnterBackground()
        XCTAssertEqual(auth.cancelled, 1)
        auth.answer(true)
        await tap.value
        mode.didBecomeActive()
        XCTAssertTrue(mode.isLocked)
        XCTAssertTrue(mode.isCovered)
    }

    func testForceQuitAndReopenComesBackLocked() async {
        let first = make()
        first.turnOn()
        await first.unlock()
        let reopened = make()
        XCTAssertTrue(reopened.isOn)
        XCTAssertTrue(reopened.isLocked)
        XCTAssertTrue(reopened.isCovered, "covered before the first frame")
        await reopened.unlock()
        XCTAssertFalse(reopened.isLocked)
    }

    func testAQuitWhileDimKeepsTheRealBrightness() async {
        make().turnOn()
        XCTAssertEqual(device.brightness, SignerMode.minimumBrightness)
        let reopened = make()
        reopened.didBecomeActive()
        await reopened.unlock()
        XCTAssertEqual(device.brightness, 0.7)
    }

    // MARK: The lock setting in the keychain

    func testAReinstallComesBackLocked() {
        make().turnOn()
        store.removePersistentDomain(forName: suite)  // goes with the app; the keychain stays
        let reinstalled = make()
        XCTAssertTrue(reinstalled.isOn)
        XCTAssertTrue(reinstalled.isLocked)
        XCTAssertTrue(reinstalled.isCovered)
    }

    func testAnUnreadableSettingIsNotOff() async {
        lockStore.state = .unreadable
        let mode = make()
        XCTAssertTrue(mode.isCovered)
        XCTAssertTrue(mode.isLocked)
        XCTAssertFalse(mode.allowsNotificationActions)
        var opened = 0
        mode.open(URL(string: "nostrconnect://a")!) { _ in opened += 1 }
        await mode.unlock()
        XCTAssertEqual(auth.asked, 0, "nothing to unlock until the setting is read")
        XCTAssertTrue(mode.isCovered)
        XCTAssertEqual(opened, 0)
    }

    func testAnUnreadableSettingIsReadAgain() async throws {
        lockStore.state = .unreadable
        let locked = make()
        lockStore.state = .on
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(locked.isOn, "read on its own, with no tap")
        XCTAssertTrue(locked.isLocked)
        XCTAssertTrue(device.idleTimerDisabled)

        lockStore.state = .unreadable
        let off = make()
        var opened = 0
        off.open(URL(string: "nostrconnect://a")!) { _ in opened += 1 }
        lockStore.state = .off
        off.didBecomeActive()
        XCTAssertFalse(off.isLocked)
        XCTAssertFalse(off.isCovered)
        XCTAssertEqual(opened, 1, "a link that waited opens")
        let reads = lockStore.reads
        off.didBecomeActive()
        XCTAssertEqual(lockStore.reads, reads, "known now, so not read again")
    }

    func testAFailedSaveDoesNotStart() {
        lockStore.saves = false
        let mode = make()
        XCTAssertEqual(mode.turnOn(), .notSaved)
        XCTAssertFalse(mode.isOn)
        XCTAssertFalse(mode.isCovered)
        XCTAssertFalse(device.idleTimerDisabled)
        #if os(iOS)
        XCTAssertNotNil(SignerModeSetupCard.reason(.notSaved))
        XCTAssertNotNil(SignerModeSetupCard.reason(.noPasscode))
        XCTAssertNil(SignerModeSetupCard.reason(.started))
        #endif
    }

    func testTurningOffAndTheLastAccountClearTheSetting() async {
        let mode = make()
        mode.turnOn()
        XCTAssertEqual(lockStore.state, .on)
        mode.endWithNothingToGuard()
        XCTAssertEqual(lockStore.state, .on, "not while locked")
        await mode.unlock()
        await mode.turnOff()
        XCTAssertEqual(lockStore.state, .off)
        mode.turnOn()
        await mode.unlock()
        mode.endWithNothingToGuard()
        XCTAssertEqual(lockStore.state, .off)
        XCTAssertFalse(mode.isOn)
    }

    #if os(iOS)
    func testTheKeychainEntry() throws {
        let service = "dev.nostr.clavefips.signer-mode.tests"
        let entry = KeychainSignerLockStore(service: service)
        defer { entry.clear() }
        entry.clear()
        XCTAssertEqual(entry.read(), .off)
        XCTAssertTrue(entry.save())
        XCTAssertTrue(entry.save(), "saving twice is fine")
        XCTAssertEqual(KeychainSignerLockStore(service: service).read(), .on)
        var out: AnyObject?
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecReturnAttributes as String: true]
        XCTAssertEqual(SecItemCopyMatching(q as CFDictionary, &out), errSecSuccess)
        let attributes = try XCTUnwrap(out as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        entry.clear()
        XCTAssertEqual(entry.read(), .off)
        XCTAssertEqual(KeychainSignerLockStore.state(errSecInteractionNotAllowed), .unreadable)
        XCTAssertEqual(KeychainSignerLockStore.state(errSecMissingEntitlement), .unreadable)
    }
    #endif

    // MARK: The notification of a new request

    func testALockedNotificationSaysOnlyThatARequestWaits() async {
        let mode = make()
        let before = PendingApprovalBanner.isLocked
        defer { PendingApprovalBanner.isLocked = before }
        PendingApprovalBanner.isLocked = { mode.isLocked }
        func post() -> UNNotificationRequest {
            PendingApprovalBanner.makeRequest(requestId: "r1", clientPubkey: String(repeating: "ab", count: 32),
                                              method: "nip44v3_decrypt", eventKind: nil, v3Kind: 4, v3Scope: "secret-scope")
        }
        let open = post()
        XCTAssertEqual(open.content.title, "Approve v3 Decryption")
        XCTAssertTrue(open.content.body.contains("secret-scope"))
        XCTAssertEqual(open.content.categoryIdentifier, PendingApprovalCategory.identifier)

        mode.turnOn()
        let locked = post()
        XCTAssertEqual(locked.content.title, "A request is waiting")
        XCTAssertEqual(locked.content.body, "")
        XCTAssertEqual(locked.content.subtitle, "")
        XCTAssertEqual(locked.content.categoryIdentifier, "", "no category, so no Approve or Deny")
        XCTAssertTrue(locked.content.userInfo.isEmpty)
        XCTAssertNotNil(locked.content.sound)
        XCTAssertEqual(locked.identifier, open.identifier, "clear still removes it")
        XCTAssertEqual(locked.identifier, "pending-approval-r1")

        await mode.unlock()
        XCTAssertEqual(post().content.title, "Approve v3 Decryption")
    }

    // MARK: Rule 2: nothing gets around it

    func testALinkWaitsForTheUnlock() async {
        let mode = make()
        mode.turnOn()
        var opened: [String] = []
        let deliver: (URL) -> Void = { opened.append($0.absoluteString) }
        mode.open(URL(string: "nostrconnect://a")!, deliver: deliver)
        mode.open(URL(string: "meshign://connect?b")!, deliver: deliver)
        XCTAssertEqual(opened, [])
        XCTAssertTrue(mode.isLocked)
        XCTAssertTrue(mode.isWaiting)
        auth.result = false
        await mode.unlock()
        XCTAssertEqual(opened, [], "a failed unlock opens nothing")
        auth.result = true
        await mode.unlock()
        XCTAssertEqual(opened, ["meshign://connect?b"], "the newest one, once")
        XCTAssertFalse(mode.isWaiting)
    }

    func testAnOldLinkIsDropped() async {
        let mode = make()
        mode.turnOn()
        var opened = 0
        mode.open(URL(string: "nostrconnect://a")!) { _ in opened += 1 }
        now += SignerMode.linkLifetime + 1
        await mode.unlock()
        XCTAssertEqual(opened, 0)
    }

    func testLinksOpenAtOnceWhenNotLocked() async {
        let mode = make()
        var opened = 0
        mode.open(URL(string: "nostrconnect://a")!) { _ in opened += 1 }
        XCTAssertEqual(opened, 1, "Signer mode off")
        mode.turnOn()
        await mode.unlock()
        mode.open(URL(string: "nostrconnect://a")!) { _ in opened += 1 }
        XCTAssertEqual(opened, 2, "unlocked")
    }

    func testNotificationActionsAreRefusedWhileLocked() async {
        let mode = make()
        XCTAssertTrue(mode.allowsNotificationActions)
        mode.turnOn()
        XCTAssertFalse(mode.allowsNotificationActions)
        await mode.unlock()
        XCTAssertTrue(mode.allowsNotificationActions)
        mode.didEnterBackground()
        XCTAssertFalse(mode.allowsNotificationActions)
        XCTAssertFalse(make().allowsNotificationActions, "also in a process started by the action")
    }

    func testBannersShowNothingWhileLocked() async {
        let mode = make()
        let all: UNNotificationPresentationOptions = [.banner, .sound, .list]
        XCTAssertEqual(mode.presentation(all), all)
        mode.turnOn()
        XCTAssertEqual(mode.presentation(all), [.sound])
        XCTAssertEqual(mode.presentation([]), [])
        await mode.unlock()
        XCTAssertEqual(mode.presentation(all), all)
    }

    func testLockingClearsBannersAlreadyDelivered() async {
        let mode = make()
        var cleared = 0
        mode.onLock = { cleared += 1 }
        mode.turnOn()
        XCTAssertEqual(cleared, 1)
        await mode.unlock()
        mode.didEnterBackground()
        XCTAssertEqual(cleared, 2)
    }

    func testTheAppSwitcherSeesTheSaverEvenWhenUnlocked() async {
        let mode = make()
        mode.turnOn()
        await mode.unlock()
        var covers: [Bool] = []
        mode.onCoverChange = { covers.append($0) }
        mode.willDeactivate()
        XCTAssertEqual(covers, [true], "covered in the same call, before iOS takes the picture")
        XCTAssertFalse(mode.isLocked, "a look at Control Center alone doesn't lock")
        mode.didBecomeActive()
        XCTAssertEqual(covers, [true, false])
    }

    func testTurningOffNeedsTheUnlock() async {
        let mode = make()
        mode.turnOn()
        await mode.unlock()
        auth.result = false
        await mode.turnOff()
        XCTAssertTrue(mode.isOn)
        XCTAssertTrue(mode.isLocked, "a failed try goes back to the saver")
        auth.result = true
        await mode.unlock()
        await mode.turnOff()
        XCTAssertFalse(mode.isOn)
        XCTAssertFalse(mode.isCovered)
        XCTAssertEqual(device.brightness, 0.7)
        XCTAssertFalse(device.idleTimerDisabled)
        XCTAssertFalse(make().isOn, "and it stays off after a reopen")
    }

    // MARK: Rule 3: a waiting request says only that

    func testAWaitingRequestShowsTheLineAndStaysLocked() {
        let mode = make()
        let request = Request()
        mode.requestWaits = { request.waits }
        mode.turnOn()
        XCTAssertFalse(mode.isWaiting)
        request.waits = true
        mode.refreshWaiting()
        XCTAssertTrue(mode.isWaiting)
        XCTAssertTrue(mode.isLocked)
        XCTAssertTrue(mode.isCovered)
        XCTAssertEqual(auth.asked, 0, "no prompt until someone taps")
        XCTAssertEqual(device.brightness, 0.7, "bright enough to notice")
        #if os(iOS)
        XCTAssertEqual(SignerSaverView.text(waiting: true, needsPasscode: false), "A request is waiting")
        #endif
        request.waits = false
        mode.refreshWaiting()
        XCTAssertFalse(mode.isWaiting)
        XCTAssertEqual(device.brightness, SignerMode.minimumBrightness)
    }

    // MARK: Rule 4: no passcode

    func testNoPasscodeDoesNotStart() {
        let mode = make()
        auth.canAuthenticate = false
        XCTAssertEqual(mode.turnOn(), .noPasscode)
        XCTAssertFalse(mode.isOn)
        XCTAssertFalse(mode.isCovered)
        XCTAssertFalse(device.idleTimerDisabled)
        XCTAssertFalse(make().isOn)
    }

    func testAPasscodeRemovedLaterStaysLockedAndSaysWhy() async {
        let mode = make()
        mode.turnOn()
        auth.canAuthenticate = false
        await mode.unlock()
        XCTAssertTrue(mode.isLocked)
        XCTAssertTrue(mode.needsPasscode)
        XCTAssertEqual(auth.asked, 0)
        auth.canAuthenticate = true
        await mode.unlock()
        XCTAssertFalse(mode.isLocked)
        XCTAssertFalse(mode.needsPasscode)
    }

    // MARK: Rule 5: the card

    #if os(iOS)
    func testTheCardTellsGuidedAccessAndTheLockApart() {
        let text = SignerModeSetupCard.steps(unlock: "Face ID or the passcode").map { $0.title + " " + $0.detail }
        XCTAssertTrue(text.contains { $0.contains("Guided Access") && $0.contains("keeps people in Meshign") })
        XCTAssertTrue(text.contains { $0.contains("Face ID or the passcode") && $0.contains("keeps people out") })
    }
    #endif

    // MARK: Around it

    func testTurningOffKeepsAnIdleTimerSomethingElseTurnedOff() async {
        let mode = make()
        device.idleTimerDisabled = true
        mode.turnOn()
        await mode.unlock()
        await mode.turnOff()
        XCTAssertTrue(device.idleTimerDisabled)
    }

    func testTurnOffCancelsAPendingSaver() async throws {
        let mode = make(.milliseconds(50))
        mode.turnOn()
        await mode.unlock()
        await mode.turnOff()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(mode.isCovered)
        XCTAssertEqual(device.brightness, 0.7)
    }

    func testOffDoesNothing() async {
        let mode = make()
        mode.touched(); mode.lock(); mode.willDeactivate(); mode.didEnterBackground(); mode.didBecomeActive()
        await mode.unlock()
        await mode.turnOff()
        XCTAssertFalse(mode.isCovered)
        XCTAssertEqual(auth.asked, 0)
        XCTAssertEqual(device.brightness, 0.7)
        XCTAssertFalse(device.idleTimerDisabled)
    }

    #if os(iOS)
    /// The window sits over the app's own, takes its touches and hides it
    /// from VoiceOver.
    func testTheCoverShutsTheAppsWindowOff() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let app = try XCTUnwrap(scene.windows.first { $0.windowLevel == .normal })
        let mode = make()
        mode.turnOn()
        SignerSaverWindow.sync(mode)
        defer { SignerSaverWindow.sync(make(off: true)) }
        let cover = try XCTUnwrap(SignerSaverWindow.window)
        XCTAssertGreaterThan(cover.windowLevel, .alert)
        XCTAssertTrue(cover.isKeyWindow, "typing doesn't reach the app")
        XCTAssertFalse(app.isUserInteractionEnabled)
        XCTAssertTrue(app.accessibilityElementsHidden)
        SignerSaverWindow.sync(make(off: true))
        XCTAssertNil(SignerSaverWindow.window)
        XCTAssertTrue(app.isUserInteractionEnabled)
        XCTAssertFalse(app.accessibilityElementsHidden)
    }

    /// iOS can drop a background app's scene and keep the process. A window of
    /// the old scene shows nowhere.
    func testANewSceneGetsItsOwnCover() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let app = try XCTUnwrap(scene.windows.first { $0.windowLevel == .normal })
        let mode = make()
        mode.turnOn()
        SignerSaverWindow.sync(mode)
        defer { SignerSaverWindow.sync(make(off: true)) }
        let old = try XCTUnwrap(SignerSaverWindow.window)
        XCTAssertTrue(SignerSaverWindow.touchSpyWindow === app)

        old.windowScene = nil
        let gone = UIWindow(frame: .zero)
        gone.windowScene = nil
        try XCTUnwrap(app.gestureRecognizers?.first { $0 is SignerSaverWindow.TouchSpy }).move(to: gone)
        app.isUserInteractionEnabled = true  // a new scene's window starts open
        app.accessibilityElementsHidden = false
        SignerSaverWindow.sync(mode)

        let cover = try XCTUnwrap(SignerSaverWindow.window)
        XCTAssertFalse(cover === old)
        XCTAssertTrue(cover.windowScene === scene)
        XCTAssertFalse(cover.isHidden)
        XCTAssertFalse(app.isUserInteractionEnabled)
        XCTAssertTrue(app.accessibilityElementsHidden)
        XCTAssertTrue(SignerSaverWindow.touchSpyWindow === app, "touches in the new window hold the lock off")
        SignerSaverWindow.sync(mode)
        XCTAssertTrue(SignerSaverWindow.window === cover, "the same scene keeps its cover")

        SignerSaverWindow.sync(make(off: true))
        XCTAssertTrue(app.isUserInteractionEnabled)
        XCTAssertFalse(app.accessibilityElementsHidden)
    }

    private func make(off: Bool) -> SignerMode {
        lockStore.state = .off
        return make()
    }

    func testTheMarkStaysOnScreenAndMoves() {
        let size = CGSize(width: 390, height: 844)
        for inset in [CGFloat(60), SignerSaverView.wideInset] {
            var seen = Set<String>()
            for t in stride(from: 0.0, to: 2000, by: 37) {
                let p = SignerSaverView.position(at: t, in: size, inset: inset)
                XCTAssert(p.x >= inset && p.x <= 390 - inset && p.y >= 60 && p.y <= 784)
                seen.insert("\(Int(p.x / 40)),\(Int(p.y / 40))")
            }
            XCTAssertGreaterThan(seen.count, 10, "the mark wanders, so no pixel stays lit")
        }
    }
    #endif
}

#if os(iOS)
private extension UIGestureRecognizer {
    /// A recognizer sits on one view: adding it to another takes it off the first.
    func move(to view: UIView) { view.addGestureRecognizer(self) }
}
#endif
