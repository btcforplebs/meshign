import Foundation

/// The words for the device Meshign runs on, so the iPhone and the Mac share
/// their screens. The iPhone's words are the ones it always had.
nonisolated enum Here {
    #if os(macOS)
    static let device = "Mac"
    static let passcode = "your Mac password"
    static let keychain = "Mac's Keychain"
    #else
    static let device = "phone"
    static let passcode = "the passcode"
    static let keychain = "iOS Keychain"
    #endif
}
