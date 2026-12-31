import AppKit
import Combine

/// What the hidden-icon rule looks at, as plain values, so every case is testable.
struct MenuBarIconSignals: Equatable, Sendable {
    /// When the status item's window last lost `NSWindow.OcclusionState.visible`; nil while it is visible.
    var hiddenSince: Date?
    /// Launch, or the last Space change, display change, wake, unlock, or screen saver end.
    var quietSince: Date
    var screens: Int
    /// The item's display keeps room for the menu bar, so the menu bar isn't set to hide itself.
    var menuBarKept: Bool
    /// Finder's desktop is on screen there. It isn't in a full-screen app's Space, where the menu bar hides.
    var desktopShown: Bool
    /// Logged in at the console, unlocked, no screen saver, displays awake.
    var sessionActive: Bool
}

/// Whether macOS hid the menu bar icon because the menu bar is full.
///
/// Measured on macOS 27.2 (2026-12-08): the status item's window loses the `.visible` occlusion bit both when the
/// menu bar is full and when the menu bar itself is hidden (a full-screen app, and presumably a menu bar set to
/// hide). Its frame, screen, and `NSScreen.visibleFrame` don't tell those apart. A locked screen leaves the bit as it
/// was and still lists Finder's desktop. So the rule only trusts a hidden icon on one display that keeps its menu
/// bar, showing Finder's desktop (not a full-screen Space), in an unlocked session, after the icon and everything
/// around it have held still for `hold`.
enum MenuBarIcon {
    /// Leaving a full-screen app took 4.5 s to show the icon again; launch under a full menu bar, under 1 s.
    static let hold: TimeInterval = 60

    static func isHiddenForLackOfRoom(_ s: MenuBarIconSignals, now: Date) -> Bool {
        guard let hiddenSince = s.hiddenSince else { return false }
        // ponytail: one display only, as two weren't measured; a Mac with two says nothing. Upgrade: measure the
        // occlusion and desktop signals per display and judge the item's own screen.
        return now.timeIntervalSince(hiddenSince) >= hold
            && now.timeIntervalSince(s.quietSince) >= hold
            && s.screens == 1
            && s.menuBarKept
            && s.desktopShown
            && s.sessionActive
    }

    /// When to look next: once the icon and its surroundings have been still for `hold`, and `hold` after the last
    /// look that couldn't trust what it saw. Nil while the icon shows.
    static func nextCheck(hiddenSince: Date?, quietSince: Date, lastLook: Date?) -> Date? {
        hiddenSince.map { max($0, quietSince, lastLook ?? .distantPast) + hold }
    }

    /// Runs `open`, which shows an alert, from the run loop instead of from a main queue block. The main queue runs
    /// one block at a time, so an alert opened inside one holds up every other block until it closes, and the
    /// printers' reports arrive on that queue.
    @MainActor
    static func openAlert(_ open: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.perform { MainActor.assumeIsolated { open() } }
    }
}

/// Watches the menu bar item from outside its SwiftUI label: sets its tooltip, and says once if macOS hid it.
///
/// The label's view tree is left alone (changes there have made the extra vanish on macOS 26 and 27). The item's
/// `NSStatusBarButton` is found in the status bar window AppKit makes for it.
@MainActor
final class MenuBarIconWatch {
    private static var shared: MenuBarIconWatch?

    private let model: GlanceModel
    private weak var button: NSStatusBarButton?
    private var hiddenSince: Date?
    private var quietSince = Date()
    private var locked = false
    private var screenSaver = false
    private var asleep = false
    /// This hidden stretch was logged.
    private var judged = false
    /// The last look at a hidden icon that couldn't trust it (a full-screen app, a locked screen).
    private var lastLook: Date?
    private var check: DispatchWorkItem?
    private var checkAt: Date?
    private var toolTipPending = false
    private var changes: AnyCancellable?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    static func start(model: GlanceModel) {
        guard shared == nil else { return }
        let watch = MenuBarIconWatch(model: model)
        shared = watch
        watch.observe()
    }

    private init(model: GlanceModel) {
        self.model = model
    }

    private func observe() {
        // Every published change can change the strip; the tooltip follows on the next turn, after the change.
        changes = model.objectWillChange.sink { [weak self] _ in
            guard let self, !self.toolTipPending else { return }
            self.toolTipPending = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.toolTipPending = false
                    self?.refresh()
                }
            }
        }
        add(NotificationCenter.default, NSWindow.didChangeOcclusionStateNotification) { $0.refresh() }
        add(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification) { $0.quiet() }
        let workspace = NSWorkspace.shared.notificationCenter
        add(workspace, NSWorkspace.activeSpaceDidChangeNotification) { $0.quiet() }
        add(workspace, NSWorkspace.willSleepNotification) { $0.asleep = true }
        add(workspace, NSWorkspace.screensDidSleepNotification) { $0.asleep = true }
        add(workspace, NSWorkspace.didWakeNotification) { $0.asleep = false; $0.quiet() }
        add(workspace, NSWorkspace.screensDidWakeNotification) { $0.asleep = false; $0.quiet() }
        add(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.asleep = true }
        add(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.asleep = false; $0.quiet() }
        // Not documented, but long-standing; CGSession below double-checks the lock.
        let distributed = DistributedNotificationCenter.default()
        add(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.locked = true }
        add(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.locked = false; $0.quiet() }
        add(distributed, Notification.Name("com.apple.screensaver.didstart")) { $0.screenSaver = true }
        add(distributed, Notification.Name("com.apple.screensaver.didstop")) { $0.screenSaver = false; $0.quiet() }
        // The extra appears a moment after launch.
        for delay in [0.5, 2.0, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    private func add(
        _ center: NotificationCenter,
        _ name: Notification.Name,
        _ handle: @escaping @MainActor @Sendable (MenuBarIconWatch) -> Void
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                handle(self)
            }
        }
        observers.append((center, token))
    }

    /// The menu bar item's button, in the status bar window AppKit makes for the extra.
    private func statusButton() -> NSStatusBarButton? {
        if let button, button.window != nil { return button }
        for window in NSApp.windows where window.level == .statusBar {
            if let found = Self.find(in: window.contentView?.superview ?? window.contentView) {
                button = found
                return found
            }
        }
        return nil
    }

    private static func find(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton { return button }
        for child in view.subviews {
            if let button = find(in: child) { return button }
        }
        return nil
    }

    /// Something around the menu bar moved: a hidden icon must hold still for `hold` again.
    private func quiet() {
        quietSince = Date()
        schedule()
    }

    private func refresh() {
        guard let button = statusButton() else { return }
        let tip = GlanceContent.menuBarToolTip(model.strip)
        if button.toolTip != tip { button.toolTip = tip }
        guard let window = button.window else { return }
        if window.occlusionState.contains(.visible) {
            hiddenSince = nil
            lastLook = nil
            judged = false
        } else if hiddenSince == nil {
            hiddenSince = Date()
        }
        schedule()
    }

    /// One pending look at a hidden icon, moved only when its time changes.
    private func schedule() {
        let at = judged ? nil : MenuBarIcon.nextCheck(hiddenSince: hiddenSince, quietSince: quietSince, lastLook: lastLook)
        guard at != checkAt else { return }
        check?.cancel()
        check = nil
        checkAt = at
        guard let at else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        check = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, at.timeIntervalSinceNow) + 0.1, execute: item)
    }

    private func evaluate() {
        check = nil
        checkAt = nil
        guard hiddenSince != nil, !judged else { return }
        let now = Date()
        guard MenuBarIcon.isHiddenForLackOfRoom(signals(), now: now) else {
            // Not yet, or hidden where it can't be trusted (a full-screen app, a locked screen): look again later.
            lastLook = now
            schedule()
            return
        }
        judged = true
        model.log("menu bar icon hidden: no room for it")
        MenuBarIcon.openAlert { [weak self] in self?.showNoticeOnce() }
    }

    private func signals() -> MenuBarIconSignals {
        let screen = button?.window?.screen ?? NSScreen.main
        return MenuBarIconSignals(
            hiddenSince: hiddenSince,
            quietSince: quietSince,
            screens: NSScreen.screens.count,
            menuBarKept: screen.map { $0.frame.maxY - $0.visibleFrame.maxY >= 1 } ?? false,
            desktopShown: Self.finderDesktopOnScreen(),
            sessionActive: !locked && !screenSaver && !asleep && Self.sessionUnlocked()
        )
    }

    /// Finder's desktop window is in the on-screen list on a normal Space, even under other windows, and not in a
    /// full-screen app's Space. Without it (Finder not running, desktop turned off), nothing is judged.
    nonisolated private static func finderDesktopOnScreen() -> Bool {
        let level = Int(CGWindowLevelForKey(.desktopIconWindow))
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains {
            $0[kCGWindowOwnerName as String] as? String == "Finder" && $0[kCGWindowLayer as String] as? Int == level
        }
    }

    nonisolated private static func sessionUnlocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        let onConsole = session[kCGSessionOnConsoleKey as String] as? Bool ?? false
        let locked = session["CGSSessionScreenIsLocked"] as? Bool ?? false
        return onConsole && !locked
    }

    /// The notice is an alert, like Remove's confirmation, and shows once ever.
    private func showNoticeOnce() {
        guard !model.hiddenIconNoticeShown else { return }
        let menuBarPane = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))
        let notice = GlanceCopy.hiddenIconNotice(compactOn: model.compactMenuBar, menuBarSettings: menuBarPane)
        let alert = NSAlert()
        alert.messageText = notice.title
        alert.informativeText = notice.message
        for action in notice.actions {
            alert.addButton(withTitle: action.rawValue)
        }
        model.markHiddenIconNoticeShown()
        NSApp.activate()
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard notice.actions.indices.contains(index) else { return }
        switch notice.actions[index] {
        case .ok:
            break
        case .useCompactIcon:
            model.compactMenuBar = true
        case .openMenuBarSettings:
            NSWorkspace.shared.open(GlanceContent.menuBarSettingsURL)
        }
    }
}
