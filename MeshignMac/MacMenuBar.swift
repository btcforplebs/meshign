import SwiftUI

/// What the menu bar says, kept apart from the views for tests.
struct MacStatusLine: Equatable {
    enum Tone { case good, wait, bad }
    let text: String
    let tone: Tone

    /// "Ready to sign" only when the node opened the port: a running node
    /// alone doesn't let a request in.
    init(hasAccount: Bool, node: FipsSignerNode.State, door: MacMeshDoor.State) {
        guard hasAccount else { self.init("Add a key to start signing", .wait); return }
        switch door {
        case .open: self.init("Ready to sign", .good)
        case .blocked(let why): self.init(why, .bad)
        case .opening: self.init("Opening the signer's port…", .wait)
        case .closed:
            switch node {
            case .failed(let why): self.init(why, .bad)
            default: self.init("Checking for FIPS Node…", .wait)
            }
        }
    }

    private init(_ text: String, _ tone: Tone) { self.text = text; self.tone = tone }

    var color: Color {
        switch tone { case .good: NV.mint; case .wait: NV.periwinkle; case .bad: NV.amber }
    }
}

extension MacModel {
    var status: MacStatusLine { .init(hasAccount: appState.isKeyImported, node: node.state, door: door.state) }
}

struct MacMenuIcon: View {
    let model: MacModel

    static func symbol(waiting: Bool, tone: MacStatusLine.Tone) -> String {
        if waiting { return "bell.badge.fill" }
        return tone == .good ? "key.horizontal.fill" : "key.slash"
    }

    var body: some View {
        let waiting = !model.appState.freshPendingRequests.isEmpty
        Image(systemName: Self.symbol(waiting: waiting, tone: model.status.tone))
            .accessibilityLabel(waiting ? "Meshign, a request is waiting" : "Meshign, \(model.status.text)")
    }
}

/// The menu bar panel: the status, the request that waits, and the window.
struct MacMenuPanel: View {
    let model: MacModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    /// The request whose buttons work. See `settled`.
    @State private var ready: String?

    var body: some View {
        let status = model.status
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image("ClaveLogo").resizable().frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
                Text("Meshign").font(.system(size: 14, weight: .semibold)).foregroundStyle(NV.silver)
                Spacer()
                if model.lock.isLocked {
                    Label("Locked", systemImage: "lock.fill")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(NV.muted)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(status.color).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(status.text)
                    .font(.system(size: 12.5)).foregroundStyle(NV.silver.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 10)

            waiting

            Hairline().padding(.vertical, 10)
            row("Open Meshign", "macwindow") { show() }
            if model.lock.isLocked {
                row("Unlock…", "lock.open") { Task { await model.lock.unlock() } }
            } else if model.lock.isOn {
                row("Lock now", "lock") { model.lock.lock() }
            }
            row("Quit and stop signing", "power") { MacModel.quit() }
        }
        .padding(14)
        .frame(width: 300)
        .background(NV.ink)
        .preferredColorScheme(.dark)
        .onAppear { model.openWindow = { [openWindow] in openWindow(id: MacModel.windowID) } }
    }

    /// One request at a time, oldest first, so a new one never moves the
    /// buttons under the pointer. Locked: no details and no buttons.
    @ViewBuilder
    private var waiting: some View {
        let all = model.appState.freshPendingRequests
        if let request = all.first {
            VStack(alignment: .leading, spacing: 8) {
                if model.lock.isLocked {
                    Text("A request is waiting").font(.system(size: 13, weight: .semibold)).foregroundStyle(NV.amber)
                    Text("Unlock Meshign to see it.").font(.system(size: 12)).foregroundStyle(NV.muted)
                } else {
                    Text(all.count > 1 ? "1 of \(all.count) waiting" : "Waiting for you")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(NV.amber)
                    Text(model.appState.approvalAlertMessage(for: request))
                        .font(.system(size: 12)).foregroundStyle(NV.silver.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button("Deny") { answer(request) { model.appState.denyPendingRequest(request) } }
                            .buttonStyle(MacPillStyle(fill: .clear))
                        Button("Approve") { answer(request) { Task { _ = await model.appState.approvePendingRequest(request) } } }
                            .buttonStyle(MacPillStyle(fill: NV.keyIndigo))
                    }
                    .id(request.id)
                    .disabled(ready != request.id)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(NV.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(NV.amber.opacity(0.3), lineWidth: 1))
            .padding(.top, 12)
            .settled(request.id, into: $ready)
        }
    }

    /// The panel may have been drawn before the lock came down.
    private func answer(_ request: PendingRequest, _ run: () -> Void) {
        guard !model.lock.isLocked, ready == request.id else { return }
        model.lock.touched()
        run()
    }

    private func show() { model.showWindow() }

    private func row(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button {
            dismiss()
            action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(NV.periwinkle).frame(width: 18)
                Text(title).foregroundStyle(NV.silver)
                Spacer(minLength: 0)
            }
            .font(.system(size: 13))
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension View {
    /// Sets `ready` to the request on screen once it has been there longer
    /// than a double-click takes. The next request lands under the pointer,
    /// and a second click meant for the last one must not answer it.
    func settled(_ id: String?, into ready: Binding<String?>) -> some View {
        task(id: id) {
            ready.wrappedValue = nil
            try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
            if !Task.isCancelled { ready.wrappedValue = id }
        }
    }
}

struct MacPillStyle: ButtonStyle {
    let fill: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(NV.silver)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(fill, in: Capsule())
            .overlay(Capsule().stroke(NV.plateEdge, lineWidth: 1))
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}
