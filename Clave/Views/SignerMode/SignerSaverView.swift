import SwiftUI
import UIKit

/// The Signer mode screen saver: full black, with a small dim mark that
/// drifts slowly across the screen so no pixel stays lit (no burn-in).
/// A tap anywhere asks for the unlock. While something waits, the mark says so,
/// with no details.
struct SignerSaverView: View {
    var mode: SignerMode
    var onTap: () -> Void

    /// One step every few seconds, eased: slow, and next to no CPU.
    static let step: TimeInterval = 4
    /// Keeps the longer lines clear of the edges.
    static let wideInset: CGFloat = 130

    static func text(waiting: Bool, needsPasscode: Bool, unsure: Bool = false) -> String {
        if unsure { return "Can't read the lock yet. Trying again" }
        if needsPasscode { return "Set a device passcode in Settings to unlock" }
        return waiting ? "A request is waiting" : "Signing"
    }

    private var text: String { Self.text(waiting: mode.isWaiting, needsPasscode: mode.needsPasscode, unsure: mode.isUnsure) }
    private var speaks: Bool { mode.isWaiting || mode.needsPasscode || mode.isUnsure }

    var body: some View {
        GeometryReader { geo in
            TimelineView(.periodic(from: .now, by: Self.step)) { context in
                let p = Self.position(at: context.date.timeIntervalSinceReferenceDate, in: geo.size,
                                      inset: speaks ? Self.wideInset : 60)
                ZStack {
                    Color.black
                    mark
                        .position(p)
                        .animation(.linear(duration: Self.step), value: p)
                        // A new line replaces the old one at once, no fade.
                        .id(text)
                        .transition(.identity)
                }
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Meshign is locked. \(text).")
        .accessibilityHint("Unlocks Meshign")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onTap() }
        .accessibilityIdentifier("signer-saver")
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }

    private var mark: some View {
        HStack(spacing: 8) {
            Image("ClaveLogo")
                .resizable()
                .frame(width: 22, height: 22)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .saturation(0)
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(speaks ? NV.amber : NV.silver)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: speaks ? Self.wideInset * 2 - 20 : nil)
        .opacity(speaks ? 0.9 : 0.22)
    }

    /// Where the mark is at time `t`: two slow sine waves with periods that
    /// never line up, kept clear of the edges. About 3 pt a second on a phone.
    static func position(at t: TimeInterval, in size: CGSize, inset: CGFloat = 60) -> CGPoint {
        let top: CGFloat = 60
        let w = max(size.width - inset * 2, 0)
        let h = max(size.height - top * 2, 0)
        let x = 0.5 + 0.5 * sin(t / 97)
        let y = 0.5 + 0.5 * sin(t / 151 + 1.3)
        return CGPoint(x: inset + w * x, y: top + h * y)
    }
}

/// The saver in its own window over everything the app shows: sheets, alerts,
/// the tab bar and the keyboard's focus. It only exists while the app is
/// covered, and the app's own windows are shut off under it.
@MainActor
enum SignerSaverWindow {
    private(set) static var window: UIWindow?
    private static var shutOff: [UIWindow] = []
    private static var touchSpy: TouchSpy?
    private static var observers: [NSObjectProtocol] = []

    /// Called at launch, before the first frame. UIKit's own notifications,
    /// not `scenePhase`: they arrive in the call, so the saver is up before
    /// iOS takes the app switcher picture.
    static func install(_ mode: SignerMode) {
        guard observers.isEmpty else { return }
        mode.onCoverChange = { [unowned mode] _ in sync(mode) }
        on(UIScene.willConnectNotification) { sync(mode) }
        on(UIScene.willDeactivateNotification) { mode.willDeactivate() }
        on(UIScene.didEnterBackgroundNotification) { mode.didEnterBackground() }
        on(UIScene.didActivateNotification) { mode.didBecomeActive(); sync(mode) }
    }

    private static func on(_ name: Notification.Name, _ run: @escaping @MainActor () -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { run() }
        })
    }

    /// Shows or hides the saver to match `mode`.
    static func sync(_ mode: SignerMode) {
        installTouchSpy(mode)
        guard mode.isCovered else {
            guard window != nil else { return }
            let app = shutOff.first
            removeCover()
            app?.makeKey()
            return
        }
        guard let scene = activeScene else { return }
        // iOS can drop a background app's scene and keep the process. The
        // cover of the old scene shows nowhere, so the new one gets its own.
        if let old = window, old.windowScene !== scene { removeCover() }
        let cover = window ?? {
            let w = UIWindow(windowScene: scene)
            w.windowLevel = .alert + 1
            w.backgroundColor = .black
            w.accessibilityViewIsModal = true
            w.rootViewController = SaverHost(rootView: SignerSaverView(mode: mode) { Task { await mode.unlock() } })
            window = w
            return w
        }()
        for w in scene.windows where w !== cover && w.windowLevel == .normal && w.isUserInteractionEnabled {
            w.endEditing(true)
            w.isUserInteractionEnabled = false
            w.accessibilityElementsHidden = true
            shutOff.append(w)
        }
        cover.isHidden = false
        // Typing on a hardware keyboard goes to the key window.
        if !cover.isKeyWindow { cover.makeKey() }
    }

    private static func removeCover() {
        window?.isHidden = true
        window = nil
        for w in shutOff {
            w.isUserInteractionEnabled = true
            w.accessibilityElementsHidden = false
        }
        shutOff = []
    }

    private static var activeScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive } ?? scenes.first
    }

    static var touchSpyWindow: UIWindow? { touchSpy?.view as? UIWindow }

    /// Every touch in the app's window restarts the saver timer. It never
    /// takes a touch from the app.
    private static func installTouchSpy(_ mode: SignerMode) {
        guard let scene = activeScene, touchSpyWindow?.windowScene !== scene,
              let main = scene.windows.first(where: { $0.windowLevel == .normal && $0 !== window })
        else { return }
        if let old = touchSpy { old.view?.removeGestureRecognizer(old) }
        let spy = TouchSpy { mode.touched() }
        main.addGestureRecognizer(spy)
        touchSpy = spy
    }

    private final class SaverHost: UIHostingController<SignerSaverView> {
        override var prefersStatusBarHidden: Bool { true }
        override var prefersHomeIndicatorAutoHidden: Bool { true }
    }

    /// Sees a touch begin, then fails at once so the app gets it untouched.
    final class TouchSpy: UIGestureRecognizer {
        let onTouch: () -> Void
        init(_ onTouch: @escaping () -> Void) {
            self.onTouch = onTouch
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
        }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            onTouch()
            state = .failed
        }
        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    }
}
