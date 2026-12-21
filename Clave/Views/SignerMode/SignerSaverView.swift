import SwiftUI
import UIKit

/// The Signer mode screen saver: full black, with a small dim mark that
/// drifts slowly across the screen so no pixel stays lit (no burn-in).
/// A tap anywhere shows the app.
struct SignerSaverView: View {
    var onTap: () -> Void

    /// One step every few seconds, eased: slow, and next to no CPU.
    static let step: TimeInterval = 4

    var body: some View {
        GeometryReader { geo in
            TimelineView(.periodic(from: .now, by: Self.step)) { context in
                let p = Self.position(at: context.date.timeIntervalSinceReferenceDate, in: geo.size)
                ZStack {
                    Color.black
                    mark
                        .position(p)
                        .animation(.linear(duration: Self.step), value: p)
                }
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Signer mode screen saver. Meshign is signing.")
        .accessibilityHint("Shows Meshign")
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
            Text("Signing")
                .font(.system(size: 13, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(NV.silver)
        }
        .opacity(0.22)
    }

    /// Where the mark is at time `t`: two slow sine waves with periods that
    /// never line up, kept clear of the edges. About 3 pt a second on a phone.
    static func position(at t: TimeInterval, in size: CGSize) -> CGPoint {
        let inset: CGFloat = 60
        let w = max(size.width - inset * 2, 0)
        let h = max(size.height - inset * 2, 0)
        let x = 0.5 + 0.5 * sin(t / 97)
        let y = 0.5 + 0.5 * sin(t / 151 + 1.3)
        return CGPoint(x: inset + w * x, y: inset + h * y)
    }
}

/// The saver in its own window over the app's, so it covers sheets and the
/// tab bar too. The window only exists while the saver shows.
@MainActor
enum SignerSaverWindow {
    private static var window: UIWindow?
    private static var touchSpy: TouchSpy?

    /// Shows or hides the saver to match `SignerMode.shared`.
    static func sync(_ mode: SignerMode) {
        installTouchSpy(mode)
        if mode.saverShown {
            guard window == nil, let scene = activeScene else { return }
            let w = UIWindow(windowScene: scene)
            w.windowLevel = .normal + 1
            w.backgroundColor = .black
            w.rootViewController = SaverHost(rootView: SignerSaverView { mode.wake() })
            w.isHidden = false
            window = w
        } else {
            window?.isHidden = true
            window = nil
        }
    }

    private static var activeScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    /// Every touch in the app's window restarts the saver timer. It never
    /// takes a touch from the app.
    private static func installTouchSpy(_ mode: SignerMode) {
        guard touchSpy == nil,
              let main = activeScene?.windows.first(where: { $0.windowLevel == .normal && $0 !== window })
        else { return }
        let spy = TouchSpy { mode.touched() }
        main.addGestureRecognizer(spy)
        touchSpy = spy
    }

    private final class SaverHost: UIHostingController<SignerSaverView> {
        override var prefersStatusBarHidden: Bool { true }
        override var prefersHomeIndicatorAutoHidden: Bool { true }
    }

    /// Sees a touch begin, then fails at once so the app gets it untouched.
    private final class TouchSpy: UIGestureRecognizer {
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
