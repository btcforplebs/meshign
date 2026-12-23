import Foundation

extension Notification.Name {
    static let signingCompleted = Notification.Name("signingCompleted")
    /// Posted by AppDelegate.didRegisterForRemoteNotificationsWithDeviceToken
    /// every time iOS hands us a device token (every launch + on rotations).
    /// AppState observes and re-registers with the proxy if a signer key
    /// exists. Object is the hex-encoded token string.
    static let apnsDeviceTokenAvailable = Notification.Name("apnsDeviceTokenAvailable")
    /// Posted by ClaveApp.onOpenURL when iOS opens the app via a registered
    /// URL scheme (nostrconnect:// or clave://). AppState observes and routes
    /// via DeeplinkRouter to the appropriate pending state.
    static let deeplinkReceived = Notification.Name("deeplinkReceived")
}
