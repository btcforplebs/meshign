import LocalAuthentication
import os.log

private let logger = Logger(subsystem: "dev.nostr.clave", category: "signer-mode")

/// Proves the device's owner is here. A fake stands in for it in tests.
@MainActor
protocol SignerAuthenticator: AnyObject {
    /// False when the device has no passcode set.
    var canAuthenticate: Bool { get }
    func authenticate(reason: String) async -> Bool
    /// Takes a prompt that's up away; it answers false.
    func cancel()
}

/// Face ID or Touch ID, with the device passcode as the fallback.
@MainActor
final class DeviceOwnerAuthenticator: SignerAuthenticator {
    private var context: LAContext?

    var canAuthenticate: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    func authenticate(reason: String) async -> Bool {
        // A new context each time: a used one stays unlocked.
        let context = LAContext()
        self.context = context
        defer { self.context = nil }
        logger.notice("[SignerMode] asking for the unlock")
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            logger.notice("[SignerMode] unlock answered \(ok, privacy: .public)")
            return ok
        } catch {
            logger.notice("[SignerMode] unlock refused: \((error as NSError).code, privacy: .public)")
            return false
        }
    }

    func cancel() { context?.invalidate() }

    /// What this device asks for, in words.
    static var unlockName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID: return "Face ID or \(Here.passcode)"
        case .touchID: return "Touch ID or \(Here.passcode)"
        default: return Here.passcode
        }
    }

    /// The same, on the Export row.
    #if os(macOS)
    static let exportName = "Touch ID or your Mac password"
    #else
    static let exportName = "Face ID or your passcode"
    #endif
}
