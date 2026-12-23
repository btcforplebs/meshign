import Observation
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import UserNotifications

/// What Signer mode changes on the device. A fake stands in for it in tests.
@MainActor
protocol SignerModeDevice: AnyObject {
    var brightness: CGFloat { get set }
    var idleTimerDisabled: Bool { get set }
}

#if os(iOS)
/// The real screen and idle timer.
@MainActor
final class SystemSignerModeDevice: SignerModeDevice {
    private var screen: UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen
    }

    var brightness: CGFloat {
        get { screen?.brightness ?? 0.5 }
        set { screen?.brightness = newValue }
    }

    var idleTimerDisabled: Bool {
        get { UIApplication.shared.isIdleTimerDisabled }
        set { UIApplication.shared.isIdleTimerDisabled = newValue }
    }
}
#endif

/// Signer mode: this device stays on as a signer, with the screen dark and
/// the app locked.
///
/// On: the idle timer is off, so the screen never locks while Meshign is
/// open, and a black screen saver covers the app with the brightness at the
/// minimum. Signing is not touched: the app stays in the foreground, so its
/// door and live line keep running under the saver.
///
/// The lock: whenever the saver shows, only Face ID, Touch ID or the device
/// passcode opens the app. It locks when the mode starts, when the saver
/// comes back `saverDelay` after the last touch, when the app goes to the
/// background, and when it's reopened after a quit or a reinstall (the setting
/// is in the keychain). If the setting can't be read, the app stays covered.
/// Links wait for the unlock, notification actions are refused, and a request
/// that needs a tap only changes the saver's line.
/// Off (it asks for the unlock too): the brightness and the idle timer go
/// back to what they were.
@MainActor
@Observable
final class SignerMode {
    static let shared = SignerMode(device: SystemSignerModeDevice(), auth: DeviceOwnerAuthenticator(),
                                   lockStore: KeychainSignerLockStore(), isActive: false)

    static let minimumBrightness: CGFloat = 0
    /// How long a link waits for the unlock, as long as onboarding keeps one.
    static let linkLifetime: TimeInterval = 600

    enum Start { case started, noPasscode, notSaved }

    private static let brightnessKey = "signerMode.brightness"

    private(set) var isOn = false
    /// The app needs an unlock before it shows.
    private(set) var isLocked = false
    /// The saver is over the app: locked, or the app isn't active, so the
    /// app switcher never pictures what was open.
    private(set) var isCovered = false
    /// Something waits for the unlock. The saver says that and no more.
    private(set) var isWaiting = false
    /// A tap found no device passcode to ask for.
    private(set) var needsPasscode = false
    /// The keychain hasn't said yet whether the mode is on. Locked till then.
    private(set) var isUnsure = false

    /// True while a request waits for the owner's answer.
    @ObservationIgnored var requestWaits: @MainActor () -> Bool = { false }
    /// Called in the same call that changes `isCovered`.
    @ObservationIgnored var onCoverChange: @MainActor (Bool) -> Void = { _ in }
    @ObservationIgnored var onLock: @MainActor () -> Void = {}

    @ObservationIgnored private let device: SignerModeDevice
    @ObservationIgnored private let auth: SignerAuthenticator
    @ObservationIgnored private let lockStore: SignerLockStore
    @ObservationIgnored private let store: UserDefaults
    @ObservationIgnored private let saverDelay: Duration
    @ObservationIgnored private let rereadDelay: Duration
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var savedIdleTimer = false
    @ObservationIgnored private var saverTask: Task<Void, Never>?
    @ObservationIgnored private var waitingTask: Task<Void, Never>?
    @ObservationIgnored private var rereadTask: Task<Void, Never>?
    @ObservationIgnored private var isActive: Bool
    @ObservationIgnored private var isAuthenticating = false
    /// Goes up with every lock, so an unlock that was asked for before one
    /// can't open the app after it.
    @ObservationIgnored private var lockCount = 0
    @ObservationIgnored private var heldLink: (url: URL, at: Date, deliver: (URL) -> Void)?

    init(device: SignerModeDevice, auth: SignerAuthenticator, lockStore: SignerLockStore,
         store: UserDefaults = .standard, saverDelay: Duration = .seconds(60),
         rereadDelay: Duration = .seconds(1), isActive: Bool = true,
         now: @escaping () -> Date = { Date() }) {
        self.device = device
        self.auth = auth
        self.lockStore = lockStore
        self.store = store
        self.saverDelay = saverDelay
        self.rereadDelay = rereadDelay
        self.isActive = isActive
        self.now = now
        readSetting()
    }

    // MARK: On and off

    /// Doesn't start without a device passcode, since nothing could unlock it,
    /// or when the setting can't be saved, since a reinstall would open it.
    @discardableResult
    func turnOn() -> Start {
        guard !isOn else { return .started }
        guard auth.canAuthenticate else { return .noPasscode }
        guard lockStore.save() else { return .notSaved }
        begin()
        return .started
    }

    /// Asks for the unlock first. Cancel or fail goes back to the saver.
    func turnOff() async {
        guard isOn, !isAuthenticating else { return }
        guard await authenticated("Turn off Signer mode") else { lock(); return }
        end()
    }

    /// Ends the mode without asking: the caller already knows the app is
    /// open, and nothing is left to guard (the last account was deleted).
    func endWithNothingToGuard() {
        guard isOn, !isLocked else { return }
        end()
    }

    private func begin() {
        isOn = true
        savedIdleTimer = device.idleTimerDisabled
        device.idleTimerDisabled = true
        lock()
    }

    private func end() {
        lockStore.clear()
        saverTask?.cancel()
        isOn = false
        isLocked = false
        needsPasscode = false
        device.idleTimerDisabled = savedIdleTimer
        update()
        deliverHeldLink()
    }

    /// At launch, and again while the keychain doesn't answer: a process
    /// started before the first unlock after a restart can't read it yet.
    private func readSetting() {
        rereadTask?.cancel()
        switch lockStore.read() {
        case .on:
            isUnsure = false
            begin()
        case .off:
            guard isUnsure else { return }
            isUnsure = false
            isLocked = false
            refreshWaiting()
            deliverHeldLink()
        case .unreadable:
            isUnsure = true
            isLocked = true
            update()
            let delay = rereadDelay
            rereadTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self?.readAgainIfUnsure()
            }
        }
    }

    private func readAgainIfUnsure() {
        if isUnsure { readSetting() }
    }

    // MARK: Lock and unlock

    /// Puts the saver up and locks (Home's "Lock now", the timer, or
    /// leaving the app).
    func lock() {
        guard isOn else { return }
        saverTask?.cancel()
        lockCount += 1
        isLocked = true
        refreshWaiting()
        onLock()
    }

    /// A tap on the saver.
    func unlock() async {
        readAgainIfUnsure()
        guard isOn, isLocked, !isAuthenticating else { return }
        let ok = await authenticated("Unlock Meshign")
        if ok {
            isLocked = false
            scheduleSaver()
        }
        refreshWaiting()
        if ok { deliverHeldLink() }
    }

    private func authenticated(_ reason: String) async -> Bool {
        needsPasscode = !auth.canAuthenticate
        guard !needsPasscode else { return false }
        saverTask?.cancel()
        isAuthenticating = true
        update()
        let started = lockCount
        let ok = await auth.authenticate(reason: reason)
        isAuthenticating = false
        return ok && isOn && started == lockCount
    }

    /// A touch anywhere in the open app: the saver waits again.
    func touched() {
        guard isOn, !isLocked, !isAuthenticating else { return }
        scheduleSaver()
    }

    private func scheduleSaver() {
        saverTask?.cancel()
        let delay = saverDelay
        saverTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.lock()
        }
    }

    // MARK: The scene

    func willDeactivate() {
        isActive = false
        update()
    }

    func didEnterBackground() {
        isActive = false
        guard isOn else { return }
        if isAuthenticating { auth.cancel() }
        lock()
    }

    func didBecomeActive() {
        isActive = true
        readAgainIfUnsure()
        guard isOn else { return }
        device.idleTimerDisabled = true
        if !isLocked, !isAuthenticating { scheduleSaver() }
        refreshWaiting()
    }

    // MARK: What waits for the unlock

    /// Passes a link on, or keeps the newest one until the unlock.
    func open(_ url: URL, deliver: @escaping (URL) -> Void) {
        readAgainIfUnsure()
        guard isLocked else { deliver(url); return }
        heldLink = (url, now(), deliver)
        refreshWaiting()
    }

    private func deliverHeldLink() {
        guard let link = heldLink else { return }
        heldLink = nil
        if now().timeIntervalSince(link.at) <= Self.linkLifetime { link.deliver(link.url) }
    }

    /// Approve and Deny on a notification. iOS only asks for Face ID there
    /// when the device itself is locked, and in Signer mode it isn't.
    var allowsNotificationActions: Bool {
        readAgainIfUnsure()
        return !isLocked
    }

    /// Banners name the app and what it wants, so while locked only the
    /// sound is left.
    func presentation(_ options: UNNotificationPresentationOptions) -> UNNotificationPresentationOptions {
        isLocked ? options.intersection(.sound) : options
    }

    /// Reads again whether something waits, and keeps reading while it does:
    /// a request goes stale on its own.
    func refreshWaiting() {
        if let link = heldLink, now().timeIntervalSince(link.at) > Self.linkLifetime { heldLink = nil }
        let waiting = isLocked && (heldLink != nil || requestWaits())
        if waiting != isWaiting { isWaiting = waiting }
        waitingTask?.cancel()
        if waiting {
            waitingTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.refreshWaiting()
            }
        }
        update()
    }

    // MARK: Screen

    /// Sets the cover and the brightness from the state.
    private func update() {
        let covered = isLocked || (isOn && !isActive && !isAuthenticating)
        if covered != isCovered {
            isCovered = covered
            onCoverChange(covered)
        }
        // Dark only while the saver has nothing to say and no prompt is up.
        if isOn, isLocked, isActive, !isAuthenticating, !isWaiting, !needsPasscode { dim() } else { restoreBrightness() }
    }

    /// The brightness to give back is on disk too, so a quit under the saver
    /// doesn't leave the device dark.
    private func dim() {
        if store.object(forKey: Self.brightnessKey) == nil {
            store.set(Double(device.brightness), forKey: Self.brightnessKey)
        }
        device.brightness = Self.minimumBrightness
    }

    private func restoreBrightness() {
        guard store.object(forKey: Self.brightnessKey) != nil else { return }
        device.brightness = CGFloat(store.double(forKey: Self.brightnessKey))
        store.removeObject(forKey: Self.brightnessKey)
    }
}
