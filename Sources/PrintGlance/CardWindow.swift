import AppKit
import SwiftUI

/// The print card in an ordinary window, for opening PrintGlance again from Spotlight or Finder. Everything the
/// menu bar panel does works here too, so the app stays usable when macOS hides the menu bar icon.
@MainActor
enum CardWindow {
    /// What opening the app again shows.
    enum Reopen: Equatable {
        case setup
        case card
    }

    /// Setup until a printer is set up; then the card.
    static func reopenShows(_ settings: SavedPrinters) -> Reopen {
        settings.isComplete ? .card : .setup
    }

    private static var window: NSWindow?
    private static let delegate = Delegate()

    /// One window, reused. An open window comes to the front as it is; a closed one opens on the menu bar's
    /// printer with History shut, as the panel does.
    static func show(model: GlanceModel, resetSelection: Bool = false) {
        let window = self.window ?? makeWindow()
        let first = self.window == nil
        self.window = window
        if !window.isVisible || resetSelection {
            // Opens again where it was closed, by its top-left corner, as the card's height may have changed.
            let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
            let hosting = NSHostingController(rootView: GlanceView(model: model, inWindow: true).fixedSize())
            window.contentViewController = hosting
            window.setContentSize(hosting.view.fittingSize)
            if first { window.center() } else { window.setFrameTopLeftPoint(topLeft) }
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private static func makeWindow() -> NSWindow {
        let window = CardNSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: true
        )
        window.title = "PrintGlance"
        window.isReleasedWhenClosed = false
        window.delegate = delegate
        return window
    }

    private final class Delegate: NSObject, NSWindowDelegate {
        /// A closed window keeps no card updating; the next open starts fresh.
        func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated { CardWindow.window?.contentViewController = nil }
        }
    }
}

/// ⌘W closes, as in the setup window. Esc closes too, unless the card used it (History goes back).
private final class CardNSWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command, event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        performClose(nil)
    }
}
