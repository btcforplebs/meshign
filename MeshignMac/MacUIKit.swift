import AppKit
import SwiftUI

// The few UIKit names the shared screens use, in AppKit terms, so the screens
// themselves stay as they are on the iPhone.

typealias UIImage = NSImage

extension NSImage {
    convenience init(cgImage: CGImage) { self.init(cgImage: cgImage, size: .zero) }
}

extension Image {
    init(uiImage: NSImage) { self.init(nsImage: uiImage) }
}

/// A Mac has no haptics worth playing for these.
struct UIImpactFeedbackGenerator {
    enum FeedbackStyle { case light, medium, heavy, rigid, soft }
    init(style: FeedbackStyle = .medium) {}
    func impactOccurred() {}
}

struct UINotificationFeedbackGenerator {
    enum FeedbackType { case success, warning, error }
    func notificationOccurred(_ type: FeedbackType) {}
}

// MARK: - Clipboard

/// The clipboard, with the iPhone's two rules for secrets: this device only,
/// and gone after a while. AppKit has the first (`currentHostOnly`); the
/// second is a timer here, and a clear on quit. Secrets are also marked
/// concealed, which clipboard managers skip.
@MainActor
final class UIPasteboard {
    static let general = UIPasteboard(.general, defaults: .standard)
    nonisolated enum OptionsKey { case localOnly, expirationDate }
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    private let board: NSPasteboard
    private let defaults: UserDefaults?
    /// The clipboard's change count while a secret of ours is on it. Kept on
    /// disk too (the count, never the secret), so the next launch can clear
    /// what a crash or force quit left.
    private var secretChange: Int? {
        didSet { defaults?.set(secretChange, forKey: Self.leftKey) }
    }
    static let leftKey = "mac.secretOnClipboard"
    private var expiry: Task<Void, Never>?

    init(_ board: NSPasteboard, defaults: UserDefaults? = nil) {
        self.board = board
        self.defaults = defaults
    }

    /// At launch. The count starts over with the Mac, so the concealed mark
    /// has to be there as well.
    func clearLeftSecret() {
        guard secretChange == nil, let left = defaults?.object(forKey: Self.leftKey) as? Int else { return }
        if left == board.changeCount, board.types?.contains(Self.concealed) == true { board.clearContents() }
        defaults?.removeObject(forKey: Self.leftKey)
    }

    var string: String? {
        get { board.string(forType: .string) }
        set {
            forget()
            board.clearContents()
            if let newValue { board.setString(newValue, forType: .string) }
        }
    }

    func setItems(_ items: [[String: Any]], options: [OptionsKey: Any] = [:]) {
        guard let text = items.first?.values.first as? String else { return }
        forget()
        board.prepareForNewContents(with: options[.localOnly] as? Bool == true ? .currentHostOnly : [])
        board.setString(text, forType: .string)
        guard let end = options[.expirationDate] as? Date else { return }
        board.setString("", forType: Self.concealed)
        secretChange = board.changeCount
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            self?.clearSecret()
        }
    }

    /// Takes a secret Meshign put there away, unless something else was
    /// copied since.
    func clearSecret() {
        if let secretChange, secretChange == board.changeCount { board.clearContents() }
        forget()
    }

    private func forget() {
        expiry?.cancel()
        expiry = nil
        secretChange = nil
    }
}

// MARK: - Opening links

/// `UIApplication.shared.open` and the background time a Mac app doesn't
/// need: it isn't suspended.
@MainActor
final class UIApplication {
    static let shared = UIApplication()
    /// Camera privacy: the one Settings page the shared screens link to.
    static let openSettingsURLString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"

    func open(_ url: URL) { NSWorkspace.shared.open(url) }
    func beginBackgroundTask(withName: String?, expirationHandler: (() -> Void)? = nil) -> UIBackgroundTaskIdentifier { .invalid }
    func endBackgroundTask(_ id: UIBackgroundTaskIdentifier) {}
}

enum UIBackgroundTaskIdentifier { case invalid }

// MARK: - Colors

/// The iPhone's dark system colors: Meshign is dark throughout.
extension NSColor {
    private static func gray(_ v: CGFloat) -> NSColor { NSColor(srgbRed: v / 255, green: v / 255, blue: (v + (v > 0 ? 2 : 0)) / 255, alpha: 1) }
    static let systemBackground = gray(0)
    static let secondarySystemBackground = gray(28)
    static let systemGroupedBackground = NSColor(srgbRed: 0x0F / 255, green: 0x0D / 255, blue: 0x2A / 255, alpha: 1)
    static let secondarySystemGroupedBackground = gray(28)
    static let tertiarySystemGroupedBackground = gray(44)
    static let systemGray5 = gray(44)
}

// MARK: - Modifiers a Mac doesn't have

struct NavigationBarTitleMode { static let inline = Self(), large = Self(), automatic = Self() }
struct AutocapitalizationMode { static let never = Self() }
struct KeyboardKind { static let numberPad = Self() }
enum MissingBar { case navigationBar, tabBar }

extension View {
    func navigationBarTitleDisplayMode(_ mode: NavigationBarTitleMode) -> some View { self }
    func navigationBarHidden(_ hidden: Bool) -> some View { self }
    func textInputAutocapitalization(_ mode: AutocapitalizationMode?) -> some View { self }
    func keyboardType(_ kind: KeyboardKind) -> some View { self }
    func toolbar(_ visibility: Visibility, for bar: MissingBar) -> some View { self }
    func toolbarBackground(_ visibility: Visibility, for bar: MissingBar) -> some View { self }
}

extension ToolbarItemPlacement {
    static var topBarTrailing: ToolbarItemPlacement { .confirmationAction }
    static var topBarLeading: ToolbarItemPlacement { .cancellationAction }
}

extension ListStyle where Self == InsetListStyle {
    static var insetGrouped: InsetListStyle { InsetListStyle() }
}
