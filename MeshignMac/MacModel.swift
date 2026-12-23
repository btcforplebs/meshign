import AppKit
import Observation
import ServiceManagement
import SwiftUI
import UserNotifications
import os.log

private let logger = Logger(subsystem: "dev.nostr.clave", category: "mac-app")

/// What runs for as long as Meshign does, window or no window: the accounts,
/// the look at FIPS Node, the door, and the lock.
@MainActor
@Observable
final class MacModel {
    static let shared = MacModel()
    static let windowID = "main"

    let appState = AppState()
    let door = MacMeshDoor.shared
    let node = FipsSignerNode.shared
    let lock = SignerMode.shared

    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var touchMonitor: Any?
    @ObservationIgnored private var awakeHold: NSObjectProtocol?
    /// SwiftUI's own way to open the window, kept from the first view that
    /// had it, so a link or a notification can open a closed window.
    @ObservationIgnored var openWindow: (() -> Void)?

    // MARK: Launch

    func launch() {
        SharedStorage.migrateIfNeeded()
        appState.loadState()
        appState.refreshPendingRequests()
        UIPasteboard.general.clearLeftSecret()
        wireDoor()
        wireLock()
        wireQuit()
        applyKeepAwake()
        loop = Task { [weak self] in
            await self?.node.start()
            while !Task.isCancelled {
                await self?.look()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// Every few seconds, and at once after a wake.
    func look() async {
        await door.tick(node: node.state, npub: node.nodeNpub, hasAccount: appState.isKeyImported)
        // The iPhone drops stale requests when it's opened. This app may stay
        // open for weeks.
        if !appState.pendingRequests.isEmpty {
            appState.purgeStalePendingRequests()
            appState.refreshPendingRequests()
        }
    }

    /// The door's answers and its "someone has to look at this".
    private func wireDoor() {
        FipsResponseRoute.setDeliver { await FipsBunkerDoor.shared.deliver($0) }
        FipsDoorDispatch.onResult = { result in
            await MainActor.run {
                NotificationCenter.default.post(name: .signingCompleted, object: nil)
                guard let result, result.status == "pending" else { return }
                NotificationCenter.default.post(name: .pendingRequestsUpdated, object: nil)
                MacModel.notify(result)
            }
        }
    }

    /// A notification from this Mac to itself (no push), with no buttons:
    /// clicking it opens Meshign, where the request waits. Locked, it says
    /// only that something waits.
    private static func notify(_ r: LightSigner.RequestResult) {
        guard let id = r.pendingRequestId else { return }
        let queued = SharedStorage.getPendingRequests().first { $0.id == id }
        PendingApprovalBanner.schedule(requestId: id, clientPubkey: r.clientPubkey, method: r.method,
                                       eventKind: r.eventKind, v3Kind: queued?.v3Kind, v3Scope: queued?.v3Scope)
    }

    // MARK: Lock

    /// The iPhone's Signer mode lock, with a Mac's idea of leaving: the
    /// window closed, the screen locked, the Mac asleep, another user logged
    /// in. Clicking into another app isn't leaving; the minute without use
    /// covers that.
    private func wireLock() {
        PendingApprovalBanner.isLocked = { SignerMode.shared.isLocked }
        lock.onLock = { Self.clearDeliveredApprovals() }
        lock.requestWaits = { [appState] in !appState.freshPendingRequests.isEmpty }
        lock.onCoverChange = { covered in if covered { Self.dropSheets() } }
        lock.didBecomeActive()

        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            on(ws, name) { $0.left() }
        }
        on(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked")) { $0.left() }
        on(ws, NSWorkspace.didWakeNotification) { me in
            me.door.renewSoon()
            Task { await me.node.refresh(); await me.look() }
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            guard let w = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                guard Self.isMain(w) else { return }
                self?.left()
                NSApp.setActivationPolicy(.accessory)
            }
        })
        touchMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) { [lock] event in
            lock.touched()
            return event
        }
    }

    private func on(_ center: NotificationCenter, _ name: Notification.Name, _ run: @escaping @MainActor (MacModel) -> Void) {
        observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { run(self) } }
        })
    }

    /// Locks when the lock is on. The second call only says the Mac is there
    /// to unlock on; it never unlocks.
    func left() {
        lock.didEnterBackground()
        lock.didBecomeActive()
    }

    /// Sheets are windows of their own on a Mac, so the cover takes them down.
    static func dropSheets() {
        for w in NSApp.windows { for s in w.sheets { w.endSheet(s) } }
    }

    private static func clearDeliveredApprovals() {
        guard !isTest else { return }
        Task {
            let c = UNUserNotificationCenter.current()
            let ids = await c.deliveredNotifications().map(\.request.identifier).filter { $0.hasPrefix("pending-approval-") }
            c.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    static var isTest: Bool {
        #if DEBUG
        MacTestRun.isOn
        #else
        false
        #endif
    }

    // MARK: Quit

    /// macOS refuses to quit while a window has a sheet or an alert, and then
    /// Meshign would go on signing after "Quit and stop signing".
    static func quit() {
        letQuit()
        NSApp.terminate(nil)
    }

    static func letQuit() {
        for w in NSApp.windows { w.preventsApplicationTerminationWhenModal = false }
    }

    /// The same for a quit that isn't ours: the Dock's, a log out, a restart.
    /// A sheet or alert that opens becomes the key window or is announced.
    func wireQuit() {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.willBeginSheetNotification] {
            on(.default, name) { _ in
                Self.letQuit()
                DispatchQueue.main.async { Self.letQuit() }
            }
        }
    }

    // MARK: Window

    /// The window itself, handed over by `MacRootView`. SwiftUI's name for it
    /// is only the fallback before that.
    @ObservationIgnored weak var window: NSWindow?
    static func isMain(_ w: NSWindow) -> Bool {
        w === shared.window || (w.identifier?.rawValue ?? "").hasPrefix(windowID)
    }

    func showWindow() {
        NSApp.setActivationPolicy(.regular)
        if let openWindow { openWindow() } else { NSApp.windows.first(where: Self.isMain)?.makeKeyAndOrderFront(nil) }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// A `meshign://` link. Locked, it waits for the unlock.
    func open(_ url: URL) {
        logger.notice("[link] \(url.scheme ?? "?", privacy: .public) link \(url.absoluteString, privacy: .private)")
        showWindow()
        lock.open(url) { NotificationCenter.default.post(name: .deeplinkReceived, object: $0) }
    }

    func willQuit() {
        loop?.cancel()
        UIPasteboard.general.clearSecret()
        if door.state != .closed { LiveMacBridge.unlistenNow(FipsPairing.signerPort) }
        FipsBunkerDoor.shared.stop()
    }

    // MARK: On this Mac

    static let keepAwakeKey = "mac.keepAwake"

    /// Off unless asked: a sleeping Mac can't sign, but it's the person's
    /// battery.
    var keepAwake: Bool = UserDefaults.standard.bool(forKey: MacModel.keepAwakeKey) {
        didSet {
            UserDefaults.standard.set(keepAwake, forKey: Self.keepAwakeKey)
            applyKeepAwake()
        }
    }

    private func applyKeepAwake() {
        if keepAwake, awakeHold == nil {
            awakeHold = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Keep this Mac awake is on in Meshign")
        } else if !keepAwake, let h = awakeHold {
            ProcessInfo.processInfo.endActivity(h)
            awakeHold = nil
        }
    }

    private(set) var openAtLogin = SMAppService.mainApp.status == .enabled
    private(set) var loginProblem: String?

    func setOpenAtLogin(_ on: Bool) {
        loginProblem = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            loginProblem = "macOS didn't save this: \(error.localizedDescription)"
        }
        let status = SMAppService.mainApp.status
        openAtLogin = status == .enabled
        if on, status == .requiresApproval {
            loginProblem = "Allow Meshign in System Settings › General › Login Items."
        }
    }
}
