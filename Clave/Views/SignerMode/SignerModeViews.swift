import SwiftUI

/// The setup card shown before Signer mode starts: how to keep this device
/// on as a signer. Guided Access and Auto-Lock are system settings an app
/// can't change, so the card says where they are.
struct SignerModeSetupCard: View {
    var onStart: () -> SignerMode.Start
    @Environment(\.dismiss) private var dismiss
    /// Why the last Start didn't start.
    @State var refused: String?

    struct Step: Identifiable {
        var id: String { title }
        let symbol: String
        let title: String
        let detail: String
    }

    static let noPasscode = "This device has no passcode, so nothing could unlock Signer mode. Set one in the Settings app, then start again."

    static func reason(_ start: SignerMode.Start) -> String? {
        switch start {
        case .started: return nil
        case .noPasscode: return noPasscode
        case .notSaved: return "Meshign couldn't save the lock on this device, so Signer mode didn't start. Try again."
        }
    }

    static func steps(unlock: String) -> [Step] { [
        .init(symbol: "bolt.fill",
              title: "Keep it plugged in",
              detail: "The screen stays on while Signer mode runs."),
        .init(symbol: "lock.square",
              title: "Turn on Guided Access",
              detail: "It keeps people in Meshign, so they can't switch to another app. Settings › Accessibility › Guided Access, then triple-click the side button in Meshign."),
        .init(symbol: "person.badge.key.fill",
              title: "Meshign locks itself",
              detail: "The lock keeps people out of Meshign: opening it takes \(unlock). Apps on Full Trust keep signing while it's locked."),
        .init(symbol: "timer",
              title: "Set Auto-Lock as you want",
              detail: "Settings › Display & Brightness › Auto-Lock. Meshign keeps the screen on while it's open either way."),
    ] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Eyebrow("Signer mode")
                MetalTitle("Keep this device signing")
                    .padding(.top, 6)
                Text("The screen goes dark with a small mark that moves slowly. Meshign keeps signing under it. Tap the screen to unlock the app.")
                    .font(.subheadline)
                    .foregroundStyle(NV.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)

                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Array(Self.steps(unlock: DeviceOwnerAuthenticator.unlockName).enumerated()), id: \.element.id) { i, step in
                        HStack(alignment: .top, spacing: 14) {
                            ZStack {
                                Circle().fill(NV.keyIndigo.opacity(0.35))
                                Image(systemName: step.symbol)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(NV.periwinkle)
                            }
                            .frame(width: 36, height: 36)
                            .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(step.title)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(NV.silver)
                                Text(step.detail)
                                    .font(.subheadline)
                                    .foregroundStyle(NV.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Step \(i + 1). \(step.title). \(step.detail)")
                    }
                }
                .padding(16)
                .background(NV.night.opacity(0.7), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(NV.hairline, lineWidth: 1))
                .padding(.top, 22)

                if let refused {
                    Label(refused, systemImage: "exclamationmark.triangle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NV.amber)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("signer-mode-refused")
                        .padding(.top, 18)
                }

                Button {
                    if let why = Self.reason(onStart()) {
                        withAnimation { refused = why }
                        UIAccessibility.post(notification: .announcement, argument: why)
                    } else {
                        dismiss()
                    }
                } label: {
                    Label("Start Signer mode", systemImage: "moon.fill")
                }
                .buttonStyle(NightOutlineButtonStyle())
                .background(NV.keyIndigo, in: Capsule())
                .accessibilityIdentifier("signer-mode-start")
                .padding(.top, 24)

                Button("Not now") { dismiss() }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(NV.periwinkle)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.top, 8)
            }
            .padding(24)
        }
        .nightPage()
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

/// Signer mode on Home: a button that opens the setup card, or, while the
/// mode is on, the Lock now and Turn off buttons.
struct SignerModeRow: View {
    @State private var mode = SignerMode.shared
    @State private var showSetup = false

    private static var stillRefused: String? {
        #if DEBUG
        ProcessInfo.processInfo.environment["MESHIGN_STILL"] == "home-signer-card-nopasscode"
            ? SignerModeSetupCard.noPasscode : nil
        #else
        nil
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: mode.isOn ? "moon.fill" : "moon")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(mode.isOn ? NV.mint : NV.periwinkle)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mode.isOn ? "Signer mode on" : "Signer mode")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(mode.isOn ? NV.mint : NV.silver)
                    Text(mode.isOn
                         ? "Meshign locks a minute after your last tap."
                         : "Keep this device on as a signer, screen dark.")
                        .font(.footnote)
                        .foregroundStyle(NV.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)

            if mode.isOn {
                HStack(spacing: 10) {
                    Button("Turn off") { Task { await mode.turnOff() } }
                        .buttonStyle(NightOutlineButtonStyle())
                        .accessibilityIdentifier("signer-mode-off")
                    Button("Lock now") { mode.lock() }
                        .buttonStyle(NightOutlineButtonStyle())
                        .background(NV.keyIndigo, in: Capsule())
                        .accessibilityIdentifier("signer-mode-saver")
                }
            } else {
                Button("Set up Signer mode") { showSetup = true }
                    .buttonStyle(NightOutlineButtonStyle())
                    .accessibilityIdentifier("signer-mode-setup")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NV.night.opacity(0.55), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .stroke(mode.isOn ? NV.mint.opacity(0.35) : NV.hairline, lineWidth: 1))
        .sheet(isPresented: $showSetup) {
            SignerModeSetupCard(onStart: { mode.turnOn() }, refused: Self.stillRefused)
                .preferredColorScheme(.dark)
        }
        #if DEBUG
        .onAppear {
            // Design stills: MESHIGN_STILL=home-signer-card opens the card,
            // home-signer-card-nopasscode with the no-passcode line.
            if ProcessInfo.processInfo.environment["MESHIGN_STILL"]?.hasPrefix("home-signer-card") == true { showSetup = true }
        }
        #endif
    }
}
