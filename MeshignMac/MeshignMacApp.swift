import AppKit
import SwiftUI
import UserNotifications

/// Meshign for Mac. One window, and a menu bar item that stays when the
/// window is closed: closing keeps signing, quitting stops it.
@main
struct MeshignMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var delegate

    var body: some Scene {
        Window("Meshign", id: MacModel.windowID) {
            if MacModel.isTest {
                Color.clear
            } else {
                MacRootView(model: .shared)
                    .frame(minWidth: 720, minHeight: 560)
            }
        }
        .defaultSize(width: 860, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    MacModel.shared.appState.selectedTab = .settings
                    MacModel.shared.showWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .appSettings) { LockCommand(lock: .shared) }
            CommandGroup(replacing: .appTermination) {
                Button("Quit Meshign and Stop Signing") { NSApp.terminate(nil) }
                    .keyboardShortcut("q", modifiers: .command)
            }
            CommandMenu("Go") { GoCommands(appState: MacModel.shared.appState) }
        }

        MenuBarExtra(isInserted: .constant(!MacModel.isTest)) {
            MacMenuPanel(model: .shared)
        } label: {
            MacMenuIcon(model: .shared)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Lock now, from the app menu, while the lock is on.
private struct LockCommand: View {
    let lock: SignerMode
    var body: some View {
        Button("Lock Meshign") { lock.lock() }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(!lock.isOn || lock.isLocked)
    }
}

/// The sidebar's pages on ⌘1 to ⌘5.
private struct GoCommands: View {
    let appState: AppState
    var body: some View {
        ForEach(Array(MainTab.allCases.enumerated()), id: \.element) { i, tab in
            Button(tab.title) { appState.selectedTab = tab }
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
        }
    }
}

final class MacAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !MacModel.isTest else { NSApp.setActivationPolicy(.prohibited); return }
        // Opened by "Open at login": straight to the menu bar.
        if Self.openedAtLogin {
            DispatchQueue.main.async { NSApp.windows.first(where: MacModel.isMain)?.close() }
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        MacModel.shared.launch()
    }

    static var openedAtLogin: Bool {
        let e = NSAppleEventManager.shared().currentAppleEvent
        return e?.eventID == kAEOpenApplication
            && e?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// Here and not `.onOpenURL`, so a link is taken with the window closed.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { MacModel.shared.open(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        MacModel.shared.showWindow()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !MacModel.isTest else { return }
        MacModel.shared.willQuit()
    }

    /// Meshign in front already asks in its window.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done(SignerMode.shared.isLocked ? [.banner, .sound] : [])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        MacModel.shared.showWindow()
        done()
    }
}
