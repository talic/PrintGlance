import XCTest
@testable import PrintGlance

/// The menu bar item when space is short: the compact icon, its tooltip, the hidden-icon rule and notice, and the
/// card window that opening the app again shows.
final class MenuBarIconTests: XCTestCase {
    // MARK: - Compact icon

    func testCompactIconDropsTheTitleButKeepsTheIconAndTheSentence() {
        var row = Printer(id: "x2d", name: "X2D", state: "RUNNING", percent: 52, job: "Benchy", jobId: "t1")
        row.eta = "16:25"
        row.layer = 18
        row.layerTotal = 29
        let strip = GlanceContent.strip(row: row)
        XCTAssertEqual(strip.title, "\u{2007}52%  16:25")

        let compact = GlanceContent.menuBarStrip(strip, compact: true)
        XCTAssertEqual(compact.title, "", "StripLabel draws no text for an empty title")
        XCTAssertEqual(compact.systemImage, "printer.fill")
        XCTAssertEqual(compact.accessibilityLabel, "X2D, printing, 52 percent, finish 16:25, layer 18 / 29")
        XCTAssertEqual(GlanceContent.menuBarStrip(strip, compact: false), strip, "off by default: as before")
    }

    func testCompactIconHasNoTitleInAnyState() {
        let strips = [
            GlanceContent.strip(.needsSetup),
            GlanceContent.strip(.connecting),
            GlanceContent.strip(.feedDown, feedDownReason: "MQTT CONNACK 5"),
            GlanceContent.strip(row: Printer(id: "x2d", name: "X2D", state: "PAUSE", percent: 9)),
        ]
        XCTAssertEqual(strips.map(\.title), ["Set Up", "…", "", "\u{2007}\u{2007}9%"])
        let compact = strips.map { GlanceContent.menuBarStrip($0, compact: true) }
        XCTAssertEqual(compact.map(\.title), ["", "", "", ""])
        XCTAssertEqual(compact.map(\.systemImage), strips.map(\.systemImage))
        XCTAssertEqual(compact.map(\.accessibilityLabel), strips.map(\.accessibilityLabel))
    }

    func testToolTipSaysWhoseIconItIsAndWhatItShows() {
        var row = Printer(id: "x2d", name: "X2D", state: "RUNNING", percent: 52, job: "Benchy", jobId: "t1")
        row.eta = "16:25"
        row.layer = 18
        row.layerTotal = 29
        XCTAssertEqual(GlanceContent.menuBarToolTip(GlanceContent.strip(row: row)),
                       "PrintGlance: X2D, printing, 52%, finish 16:25, layer 18 / 29")
        let compact = GlanceContent.menuBarStrip(GlanceContent.strip(row: row), compact: true)
        XCTAssertEqual(GlanceContent.menuBarToolTip(compact), "PrintGlance: X2D, printing, 52%, finish 16:25, layer 18 / 29",
                       "the same words in either mode")

        let paused = Printer(id: "x2d", name: "X2D", state: "PAUSE", percent: 100)
        XCTAssertEqual(GlanceContent.menuBarToolTip(GlanceContent.strip(row: paused)), "PrintGlance: X2D, paused, 100%")
        XCTAssertEqual(GlanceContent.menuBarToolTip(GlanceContent.strip(.needsSetup)), "PrintGlance: Add your Bambu printer")
        XCTAssertEqual(GlanceContent.menuBarToolTip(GlanceContent.strip(.feedDown)), "PrintGlance: Can't reach printer")
        let named = Printer(id: "x2d", name: "3 percent club", state: "IDLE")
        XCTAssertEqual(GlanceContent.menuBarToolTip(GlanceContent.strip(row: named)), "PrintGlance: 3 percent club, idle",
                       "the printer's name stays as typed")
    }

    // MARK: - Hidden icon rule

    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    /// Hidden since `t0` on a quiet, unlocked Mac with one display, its menu bar kept, and the desktop showing.
    private func hidden(_ change: (inout MenuBarIconSignals) -> Void = { _ in }) -> MenuBarIconSignals {
        var s = MenuBarIconSignals(
            hiddenSince: t0, quietSince: t0 - 600, screens: 1, menuBarKept: true, desktopShown: true, sessionActive: true
        )
        change(&s)
        return s
    }

    func testAnIconHiddenForAMinuteOnAQuietMacIsHiddenForLackOfRoom() {
        XCTAssertTrue(MenuBarIcon.isHiddenForLackOfRoom(hidden(), now: t0 + 60))
        XCTAssertFalse(MenuBarIcon.isHiddenForLackOfRoom(hidden(), now: t0 + 59), "it must hold for a minute")
        XCTAssertFalse(MenuBarIcon.isHiddenForLackOfRoom(hidden { $0.hiddenSince = nil }, now: t0 + 600), "visible")
    }

    func testLaunchAndChangesAroundTheMenuBarStartTheMinuteAgain() {
        // Launch, a Space change (entering or leaving a full-screen app), a display change, wake, unlock.
        let quiet = hidden { $0.quietSince = t0 + 30 }
        XCTAssertFalse(MenuBarIcon.isHiddenForLackOfRoom(quiet, now: t0 + 60))
        XCTAssertTrue(MenuBarIcon.isHiddenForLackOfRoom(quiet, now: t0 + 90))
    }

    func testAHiddenMenuBarIsNeverTakenForAFullOne() {
        let now = t0 + 3600
        XCTAssertFalse(MenuBarIcon.isHiddenForLackOfRoom(hidden { $0.desktopShown = false }, now: now), "a full-screen app")
        XCTAssertFalse(MenuBarIcon.isHiddenForLackOfRoom(hidden { $0.menuBarKept = false }, now: now), "a menu bar that hides itself")
        XCTAssertFalse(MenuBarIcon.isHiddenForLackOfRoom(hidden { $0.sessionActive = false }, now: now), "locked, asleep, or screen saver")
        XCTAssertFalse(MenuBarIcon.isHiddenForLackOfRoom(hidden { $0.screens = 2 }, now: now), "not measured with two displays")
        XCTAssertFalse(MenuBarIcon.isHiddenForLackOfRoom(hidden { $0.screens = 0 }, now: now))
    }

    func testNextLookComesWhenEverythingHasHeldStillForAMinute() {
        XCTAssertNil(MenuBarIcon.nextCheck(hiddenSince: nil, quietSince: t0, lastLook: nil), "nothing to look at while it shows")
        XCTAssertEqual(MenuBarIcon.nextCheck(hiddenSince: t0, quietSince: t0 - 600, lastLook: nil), t0 + 60)
        XCTAssertEqual(MenuBarIcon.nextCheck(hiddenSince: t0, quietSince: t0 + 30, lastLook: nil), t0 + 90)
        XCTAssertEqual(MenuBarIcon.nextCheck(hiddenSince: t0, quietSince: t0, lastLook: t0 + 200), t0 + 260,
                       "a look that couldn't trust a full-screen app waits another minute, not a model update")
    }

    // MARK: - Notice

    func testNoticeSaysTheMenuBarIsFullAndHowToGetTheIconBack() {
        let notice = GlanceCopy.hiddenIconNotice(compactOn: false, menuBarSettings: true)
        XCTAssertEqual(notice.title, "The menu bar is full")
        XCTAssertEqual(notice.message, """
        macOS hid the PrintGlance icon because there's no room for it.

        To change the order of menu bar icons, hold Command and drag them. Icons further right stay visible longest. \
        Also make sure PrintGlance is allowed in System Settings > Menu Bar.

        The compact icon leaves out the percent and finish time, so it takes less room.

        While the icon is hidden, open PrintGlance from Spotlight or Finder to see the print card.
        """)
        XCTAssertEqual(notice.actions, [.ok, .useCompactIcon, .openMenuBarSettings])
        XCTAssertEqual(notice.actions.map(\.rawValue), ["OK", "Use Compact Icon", "Open Menu Bar Settings"])
    }

    func testNoticeOffersOnlyWhatHelps() {
        let compactOn = GlanceCopy.hiddenIconNotice(compactOn: true, menuBarSettings: true)
        XCTAssertEqual(compactOn.actions, [.ok, .openMenuBarSettings])
        XCTAssertFalse(compactOn.message.contains("compact"))

        let sonoma = GlanceCopy.hiddenIconNotice(compactOn: false, menuBarSettings: false)
        XCTAssertEqual(sonoma.actions, [.ok, .useCompactIcon], "before macOS 26 that pane doesn't list apps")
        XCTAssertFalse(sonoma.message.contains("System Settings"))
        XCTAssertTrue(sonoma.message.contains("hold Command and drag them"))
    }

    func testMenuBarSettingsOpensTheMenuBarPane() {
        XCTAssertEqual(GlanceContent.menuBarSettingsURL.absoluteString, "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")
    }

    // MARK: - Reopen

    @MainActor
    func testOpeningTheAppAgainShowsSetupThenTheCard() {
        XCTAssertEqual(CardWindow.reopenShows(.empty), .setup)
        let halfEntered = SavedPrinters(printers: [PrinterSettings(ip: "", serial: "20P9AJ5B0700123", accessCode: "", name: "")], focusId: nil)
        XCTAssertEqual(CardWindow.reopenShows(halfEntered), .setup)
        XCTAssertEqual(CardWindow.reopenShows(SavedPrinters.empty.adding(.x2d())), .card)
    }
}

/// The model's side: the compact icon preference and the once-ever notice.
@MainActor
final class MenuBarIconModelTests: XCTestCase {
    func testProgressModeAndAttentionSurviveSelection() throws {
        let h = ModelHarness(self)
        let links = h.add(.x2d(), .p1s())
        links.forEach { $0.accept() }
        links[0].report(Report.running())
        links[1].report(Report.state("FAILED"))
        h.model.menuMode = .progress
        XCTAssertEqual(h.model.strip.title, "\u{2007}52%")
        XCTAssertTrue(h.model.strip.attention)
        XCTAssertTrue(h.model.strip.accessibilityLabel.contains("P1S, Failed"))
        links[1].report(Report.state("IDLE"))
        XCTAssertFalse(h.model.strip.attention)
        h.relaunch()
        XCTAssertEqual(h.model.menuMode, .progress)
    }

    func testExistingCompactSettingMigratesUntilAnExplicitChoice() {
        let h = ModelHarness(self)
        h.defaults.set(true, forKey: GlanceModel.compactMenuBarKey)
        h.relaunch()
        XCTAssertEqual(h.model.menuMode, .compact)
        h.model.menuMode = .detailed
        h.relaunch()
        XCTAssertEqual(h.model.menuMode, .detailed)
        XCTAssertFalse(h.model.compactMenuBar)
    }

    func testCompactIconIsOffUntilTurnedOnAndStaysOn() throws {
        let h = ModelHarness(self)
        XCTAssertFalse(h.model.compactMenuBar)
        let link = try XCTUnwrap(h.add(.x2d()).first)
        link.accept()
        link.report(Report.running())
        let eta = try XCTUnwrap(h.row("20P9AJ5B0700123")?.eta)
        XCTAssertEqual(h.model.strip.title, "\u{2007}52%  \(eta)")

        h.model.compactMenuBar = true
        XCTAssertEqual(h.model.strip.title, "")
        XCTAssertEqual(h.model.strip.systemImage, "printer.fill")
        XCTAssertTrue(h.model.strip.accessibilityLabel.hasPrefix("X2D, printing, 52 percent, finish "))
        XCTAssertEqual(h.defaults.object(forKey: GlanceModel.compactMenuBarKey) as? Bool, true)

        h.relaunch()
        XCTAssertTrue(h.model.compactMenuBar, "saved")
        h.model.compactMenuBar = false
        h.relaunch()
        XCTAssertFalse(h.model.compactMenuBar)
    }

    func testHiddenIconNoticeIsShownOnceEver() {
        let h = ModelHarness(self)
        XCTAssertFalse(h.model.hiddenIconNoticeShown)
        h.model.markHiddenIconNoticeShown()
        XCTAssertTrue(h.model.hiddenIconNoticeShown)
        XCTAssertTrue(h.logText.contains("menu bar icon notice shown"))
        h.relaunch()
        XCTAssertTrue(h.model.hiddenIconNoticeShown, "a relaunch doesn't show it again")
        XCTAssertEqual(GlanceModel.hiddenIconNoticeKey, "pg.menuBar.hiddenNoticeShown")
        XCTAssertEqual(GlanceModel.compactMenuBarKey, "pg.menuBar.compact")
    }

    /// Printer reports arrive as main queue blocks. The watch decides in one too, so an alert opened right there
    /// would keep them waiting until someone closes it.
    func testReportsKeepArrivingWhileTheNoticeIsOpen() {
        @MainActor final class Seen { var report = false }
        _ = NSApplication.shared
        let seen = Seen()
        let closed = expectation(description: "the alert closed")
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                MenuBarIcon.openAlert {
                    DispatchQueue.main.async { MainActor.assumeIsolated { seen.report = true } }
                    // Stands in for the alert: a nested run loop in the mode `runModal` uses.
                    let deadline = Date().addingTimeInterval(1)
                    while !seen.report, Date() < deadline {
                        RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.05))
                    }
                    XCTAssertTrue(seen.report, "a report waited for the alert to close")
                    closed.fulfill()
                }
            }
        }
        wait(for: [closed], timeout: 5)
    }
}
