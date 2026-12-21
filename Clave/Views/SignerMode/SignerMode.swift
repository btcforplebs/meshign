import Observation
import UIKit

/// What Signer mode changes on the device. A fake stands in for it in tests.
@MainActor
protocol SignerModeDevice: AnyObject {
    var brightness: CGFloat { get set }
    var idleTimerDisabled: Bool { get set }
}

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

/// Signer mode: this device stays on as a signer, with the screen dark.
///
/// On: the idle timer is off, so the screen never locks while Meshign is
/// open, and a black screen saver covers the app with the brightness at the
/// minimum. Signing is not touched: the app stays in the foreground, so its
/// door and live line keep running under the saver.
/// A tap on the saver shows the app at the brightness it had; the saver comes
/// back `saverDelay` after the last touch. A request that waits for a tap
/// shows the app too, and holds the saver off while it waits.
/// Off: the brightness and the idle timer go back to what they were.
@MainActor
@Observable
final class SignerMode {
    static let shared = SignerMode(device: SystemSignerModeDevice())

    static let minimumBrightness: CGFloat = 0

    private(set) var isOn = false
    private(set) var saverShown = false

    @ObservationIgnored private let device: SignerModeDevice
    @ObservationIgnored let saverDelay: Duration
    /// The brightness to give back, kept while the saver has it at the minimum.
    @ObservationIgnored private var savedBrightness: CGFloat?
    @ObservationIgnored private var savedIdleTimer = false
    @ObservationIgnored private var saverTask: Task<Void, Never>?
    /// True while something needs the app on screen (a request waiting for
    /// a tap): the saver waits until it's false.
    @ObservationIgnored var holdsSaver: @MainActor () -> Bool = { false }

    init(device: SignerModeDevice, saverDelay: Duration = .seconds(60)) {
        self.device = device
        self.saverDelay = saverDelay
    }

    func turnOn() {
        guard !isOn else { return }
        isOn = true
        savedIdleTimer = device.idleTimerDisabled
        device.idleTimerDisabled = true
        showSaver()
    }

    func turnOff() {
        guard isOn else { return }
        saverTask?.cancel()
        saverTask = nil
        isOn = false
        saverShown = false
        restoreBrightness()
        device.idleTimerDisabled = savedIdleTimer
    }

    /// Puts the saver up now (the Home "Screen saver" button, or the timer).
    func showSaver() {
        guard isOn else { return }
        saverTask?.cancel()
        saverTask = nil
        if holdsSaver() { scheduleSaver(); return }
        if savedBrightness == nil { savedBrightness = device.brightness }
        device.brightness = Self.minimumBrightness
        saverShown = true
    }

    /// A tap on the saver, or a request that waits for a tap: show the app.
    func wake() {
        guard isOn else { return }
        if saverShown {
            saverShown = false
            restoreBrightness()
        }
        scheduleSaver()
    }

    /// A touch anywhere in the app while it shows: the saver waits again.
    func touched() {
        guard isOn, !saverShown else { return }
        scheduleSaver()
    }

    /// Meshign left the screen: give the brightness back, since the system
    /// would keep the minimum for the next app.
    func sceneLeftForeground() {
        guard isOn else { return }
        saverTask?.cancel()
        saverTask = nil
        saverShown = false
        restoreBrightness()
    }

    /// Back on screen: the app shows, and the saver comes back on its timer.
    func sceneBecameActive() {
        guard isOn else { return }
        device.idleTimerDisabled = true
        if !saverShown { scheduleSaver() }
    }

    private func scheduleSaver() {
        saverTask?.cancel()
        let delay = saverDelay
        saverTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.showSaver()
        }
    }

    private func restoreBrightness() {
        if let b = savedBrightness { device.brightness = b }
        savedBrightness = nil
    }
}
