import AVFoundation
import AppKit
import SwiftUI

// The Mac's own versions of parts the shared screens name.

// MARK: - Signer lock

/// A Mac's screen isn't Meshign's to dim, and staying awake is a switch of
/// its own (Settings › On this Mac), so the lock changes nothing on the Mac.
@MainActor
final class SystemSignerModeDevice: SignerModeDevice {
    var brightness: CGFloat = 1
    var idleTimerDisabled = false
}

/// Home's row: the iPhone's Signer mode, as a lock.
struct SignerModeRow: View {
    @State private var lock = SignerMode.shared
    @State private var refused: String?

    static let noPassword = "This Mac has no login password, so nothing could unlock Meshign. Set one in System Settings, then try again."
    static let notSaved = "Meshign couldn't save the lock in the Keychain, so it isn't on. Try again."

    static func reason(_ start: SignerMode.Start) -> String? {
        switch start {
        case .started: nil
        case .noPasscode: noPassword
        case .notSaved: notSaved
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: lock.isOn ? "lock.fill" : "lock.open")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(lock.isOn ? NV.mint : NV.periwinkle)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(lock.isOn ? "Signer lock on" : "Signer lock")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(lock.isOn ? NV.mint : NV.silver)
                    Text(lock.isOn
                         ? "Locks a minute after you last use Meshign, and when you close its window. Signing goes on."
                         : "Open Meshign with \(DeviceOwnerAuthenticator.unlockName). It keeps signing while locked.")
                        .font(.footnote)
                        .foregroundStyle(NV.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            if let refused {
                Text(refused).font(.footnote.weight(.semibold)).foregroundStyle(NV.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if lock.isOn {
                    Button("Turn off") { Task { await lock.turnOff() } }.buttonStyle(NightOutlineButtonStyle())
                    Button("Lock now") { lock.lock() }.buttonStyle(NightOutlineButtonStyle())
                        .background(NV.keyIndigo, in: Capsule())
                } else {
                    Button("Turn on Signer lock") { refused = Self.reason(lock.turnOn()) }
                        .buttonStyle(NightOutlineButtonStyle())
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NV.night.opacity(0.55), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .stroke(lock.isOn ? NV.mint.opacity(0.35) : NV.hairline, lineWidth: 1))
    }
}

/// The iPhone offers "Sign while locked" after Full Trust. A Mac signs
/// whenever it's awake, so there is nothing to offer.
@MainActor
final class LockedSignOffer {
    static let shared = LockedSignOffer()
    func trustSaved(signer: String, client: String) {}
    func pairingClosed(client: String, result: HandshakeResult?) {}
    func repaired(_ offer: SharedStorage.RepairOffer, accepted: Bool) {}
}

/// There are no pushed blank notifications on the Mac to sweep.
nonisolated func sweepBlankNotifications() {}

// MARK: - Home and Settings

/// On Home when FIPS Node runs but requests can't get in. "Connected to
/// FIPS" alone would say signing works.
struct MacDoorNotice: View {
    @State private var door = MacMeshDoor.shared

    var body: some View {
        if case .blocked(let why) = door.state {
            Label {
                Text("Apps can't reach Meshign. \(why)").fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(NV.amber)
            .padding(.top, 12)
            .accessibilityElement(children: .combine)
        }
    }
}

struct MacSettingsSection: View {
    @State private var model = MacModel.shared

    var body: some View {
        Section {
            Toggle("Open at login", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }))
            if let problem = model.loginProblem {
                Text(problem).font(.caption).foregroundStyle(NV.amber)
            }
            Toggle("Keep this Mac awake", isOn: $model.keepAwake)
        } header: {
            Eyebrow("On this Mac")
        } footer: {
            Text("Meshign signs with its window closed, but not while the Mac sleeps. Closing a laptop's lid still puts it to sleep.")
        }
        .toggleStyle(.switch)
    }
}

// MARK: - Camera

/// Reads a QR code with the Mac's camera. Same shape as the iPhone's.
struct QRScannerView: NSViewRepresentable {
    var isScanning: Bool
    var onCode: (String) -> Void
    var onPermissionDenied: () -> Void

    func makeNSView(context: Context) -> CameraView {
        let v = CameraView()
        v.onCode = onCode
        v.onMissing = onPermissionDenied
        return v
    }

    func updateNSView(_ v: CameraView, context: Context) {
        v.onCode = onCode
        isScanning ? v.start() : v.stop()
    }

    static func dismantleNSView(_ v: CameraView, coordinator: ()) { v.stop() }

    final class CameraView: NSView, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        var onMissing: (() -> Void)?
        private var session: AVCaptureSession?
        private var lastAt = Date.distantPast
        private nonisolated static let queue = DispatchQueue(label: "dev.nostr.clave.camera")

        func start() {
            if session == nil { build() }
            guard let s = session else { return }
            Self.run(s, true)
        }

        func stop() { if let s = session { Self.run(s, false) } }

        private nonisolated static func run(_ s: AVCaptureSession, _ on: Bool) {
            nonisolated(unsafe) let s = s
            queue.async {
                if on, !s.isRunning { s.startRunning() }
                if !on, s.isRunning { s.stopRunning() }
            }
        }

        private func build() {
            let s = AVCaptureSession()
            let out = AVCaptureMetadataOutput()
            guard let cam = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: cam),
                  s.canAddInput(input), s.canAddOutput(out) else {
                DispatchQueue.main.async { [weak self] in self?.onMissing?() }
                return
            }
            s.addInput(input)
            s.addOutput(out)
            guard out.availableMetadataObjectTypes.contains(.qr) else {
                DispatchQueue.main.async { [weak self] in self?.onMissing?() }
                return
            }
            out.setMetadataObjectsDelegate(self, queue: .main)
            out.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: s)
            layer.videoGravity = .resizeAspectFill
            wantsLayer = true
            self.layer = layer
            session = s
        }

        nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                                        from connection: AVCaptureConnection) {
            guard let v = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            MainActor.assumeIsolated {
                guard Date().timeIntervalSince(lastAt) >= 1 else { return }
                lastAt = Date()
                onCode?(v)
            }
        }
    }
}
