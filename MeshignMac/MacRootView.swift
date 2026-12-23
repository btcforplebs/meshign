import SwiftUI

/// The window: the lock, the first run, or the pages with a sidebar.
struct MacRootView: View {
    @Bindable var model: MacModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ZStack {
            // The pages are taken down, not covered: nothing under the lock
            // can be clicked, read by VoiceOver or caught in a screenshot.
            if model.lock.isCovered {
                MacLockView(lock: model.lock)
            } else if model.appState.isKeyImported {
                MacPages(appState: model.appState)
            } else {
                OnboardingView().readable(460)
            }
        }
        .sheet(item: handoff) { h in
            ConnectHandoffSheet(handoff: h)
                .frame(width: 460, height: 420)
                .environment(model.appState)
                .preferredColorScheme(.dark)
        }
        .environment(model.appState)
        .preferredColorScheme(.dark)
        .tint(NV.periwinkle)
        .formStyle(.grouped)
        // The iPhone's look for what the shared screens leave to the system:
        // no gray boxes around icons, no second frame in a field.
        .buttonStyle(.borderless)
        .textFieldStyle(.plain)
        .background(WindowReader { model.window = $0 })
        .onAppear { model.openWindow = { [openWindow] in openWindow(id: MacModel.windowID) } }
        .onChange(of: model.appState.pendingRequests.map(\.id)) { _, _ in model.lock.refreshWaiting() }
        .onChange(of: model.appState.isKeyImported) { had, has in
            if had, !has { model.lock.endWithNothingToGuard() }
        }
    }

    /// A sign-in handoff never shows over the lock.
    private var handoff: Binding<ConnectHandoff?> {
        Binding(get: { model.lock.isCovered ? nil : model.appState.pendingConnectHandoff },
                set: { if !model.lock.isCovered { model.appState.pendingConnectHandoff = $0 } })
    }
}

/// Hands over the window its view is in.
struct WindowReader: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> Reader { Reader(found) }
    func updateNSView(_ v: Reader, context: Context) {}

    final class Reader: NSView {
        private let found: (NSWindow) -> Void
        init(_ found: @escaping (NSWindow) -> Void) { self.found = found; super.init(frame: .zero) }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() { if let window { found(window) } }
    }
}

extension View {
    /// Keeps a page's content to a phone-like column in a wide window. The
    /// backdrop still fills it, since it ignores the safe area.
    func readable(_ width: CGFloat) -> some View {
        GeometryReader { g in
            self.frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaPadding(.horizontal, max(0, (g.size.width - width) / 2))
        }
    }
}

/// The iPhone's five tabs as a sidebar.
struct MacPages: View {
    @Bindable var appState: AppState

    var body: some View {
        HStack(spacing: 0) {
            MacSidebar(selection: $appState.selectedTab, waiting: appState.pendingApprovalQueueDepth)
            Rectangle().fill(NV.hairline).frame(width: 1).ignoresSafeArea()
            Group {
                switch appState.selectedTab {
                case .home: HomeView()
                case .connect: ConnectTabView()
                case .apps: AppsTabView()
                case .mesh: MeshTabView()
                case .settings: SettingsView()
                }
            }
            .readable(720)
        }
        .background(NV.ink.ignoresSafeArea())
        // The iPhone's root alert (MainTabView): same words, same rules.
        .alert(
            appState.approvalAlertTitle,
            isPresented: Binding(get: { ready != nil && appState.activeApprovalRequest?.id == ready }, set: { _ in }),
            presenting: appState.activeApprovalRequest
        ) { request in
            Button("Not now", role: .cancel) { appState.dismissAllActiveAlerts() }
            Button("Deny", role: .destructive) { appState.denyPendingRequest(request) }
            Button("Approve") { Task { _ = await appState.approvePendingRequest(request) } }
        } message: { request in
            Text(appState.approvalAlertMessage(for: request))
        }
        .settled(appState.activeApprovalRequest?.id, into: $ready)
        .sheet(isPresented: $showV3Explainer) { V3ExplainerCardView() }
        .onAppear { showV3Explainer = SharedStorage.needsV3ExplainerCard() }
    }

    @State private var showV3Explainer = false
    /// The request the alert may ask about. See `settled`.
    @State private var ready: String?
}

struct MacSidebar: View {
    @Binding var selection: MainTab
    let waiting: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(MainTab.allCases, id: \.self) { tab in
                let on = tab == selection
                Button { selection = tab } label: {
                    HStack(spacing: 10) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 14, weight: on ? .semibold : .regular))
                            .foregroundStyle(on ? NV.periwinkle : NV.muted)
                            .frame(width: 22)
                        Text(tab.title)
                            .font(.system(size: 14, weight: on ? .semibold : .medium))
                            .foregroundStyle(on ? NV.silver : NV.silver.opacity(0.75))
                        Spacer(minLength: 0)
                        if tab == .home, waiting > 0 {
                            Text("\(waiting)")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(NV.ink)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(NV.amber, in: Capsule())
                                .accessibilityLabel("\(waiting) waiting")
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(on ? NV.keyIndigo.opacity(0.30) : .clear,
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 14)
        .frame(width: 176)
        .background(Color.black.opacity(0.18).ignoresSafeArea())
    }
}

/// Over everything while Signer lock is locked. It says that something
/// waits, and no more.
struct MacLockView: View {
    let lock: SignerMode

    static func text(waiting: Bool, needsPasscode: Bool, unsure: Bool) -> String {
        if unsure { return "Can't read the lock yet. Trying again." }
        if needsPasscode { return "Set a login password on this Mac to unlock Meshign." }
        return waiting ? "A request is waiting." : "Apps you gave Full Trust can still sign."
    }

    var body: some View {
        let speaks = lock.isWaiting || lock.needsPasscode || lock.isUnsure
        VStack(spacing: 14) {
            Image(systemName: "lock.fill")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(NV.metal)
                .accessibilityHidden(true)
            Text("Meshign is locked")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(NV.silver)
                .accessibilityAddTraits(.isHeader)
            Text(Self.text(waiting: lock.isWaiting, needsPasscode: lock.needsPasscode, unsure: lock.isUnsure))
                .font(.system(size: 14))
                .foregroundStyle(speaks ? NV.amber : NV.muted)
                .multilineTextAlignment(.center)
            Button("Unlock") { Task { await lock.unlock() } }
                .buttonStyle(NightOutlineButtonStyle())
                .background(NV.keyIndigo, in: Capsule())
                .frame(width: 200)
                .keyboardShortcut(.defaultAction)
                .padding(.top, 8)
                .accessibilityIdentifier("mac-unlock")
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NightBackdrop())
    }
}
