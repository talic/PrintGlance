import CryptoKit
import XCTest
@testable import PrintGlance

/// The whole menu bar panel (`GlanceView`) over a model the test feeds, plus the History page.
@MainActor
final class PanelScreenTests: XCTestCase {
    private func panel(_ h: ModelHarness) throws -> Screen {
        let s = try Screen(GlanceView(model: h.model))
        assertReadsWell(s)
        XCTAssertEqual(s.size.width, 272)
        return s
    }

    override func tearDown() {
        StubGitHub.reset()
        super.tearDown()
    }

    func testClickingTheVersionSaysPrintGlanceIsUpToDate() async throws {
        let h = ModelHarness(self)
        StubGitHub.reply(200, #"{"tag_name":"v\#(ModelHarness.version)"}"#)
        h.model.checkForUpdate()
        XCTAssertEqual(h.model.updateCheck, .checking)
        h.model.checkForUpdate()
        let done = await eventually { h.model.updateCheck == .upToDate }
        XCTAssertTrue(done)
        XCTAssertEqual(StubGitHub.requests.count, 1, "a second click while checking asks nothing")
        XCTAssertEqual(try panel(h).texts, ["Add your printer", "PrintGlance is up to date"])
        h.model.forgetUpdateCheck()
        XCTAssertEqual(try panel(h).texts, ["Add your printer"], "the line goes when the panel opens again")
    }

    func testClickingTheVersionOffersANewerOne() async throws {
        let h = ModelHarness(self)
        StubGitHub.reply(200, #"{"tag_name":"v9.9.9"}"#)
        h.model.checkForUpdate()
        let done = await eventually { h.model.updateCheck == .upToDate }
        XCTAssertTrue(done)
        let s = try panel(h)
        XCTAssertEqual(s.texts, ["Add your printer"])
        XCTAssertNotNil(s.find("Download PrintGlance update"), "Update available, as if the daily check found it")
        XCTAssertEqual(h.model.availableUpdate, "v9.9.9")
    }

    /// The check finds the harness's release and the panel opens again, showing **Update available**.
    private func offerUpdate(_ h: ModelHarness) async {
        h.model.checkForUpdate()
        let done = await eventually { h.model.updateCheck == .upToDate }
        XCTAssertTrue(done)
        h.model.forgetUpdateCheck()
        XCTAssertEqual(h.model.availableUpdate, "v9.9.9")
    }

    func testUpdateAvailableInstallsTheSignedReleaseAndReopens() async throws {
        let h = ModelHarness(self)
        try h.installApp()
        try h.publish("v9.9.9")
        await offerUpdate(h)
        XCTAssertTrue(h.model.canInstallUpdate)
        let s = try panel(h)
        XCTAssertEqual(s.texts, ["Add your printer"])
        XCTAssertNotNil(s.find("Install PrintGlance update"))

        h.model.installUpdate()
        XCTAssertEqual(h.model.updateInstall, .downloading)
        h.model.installUpdate()
        let reopened = await eventually { h.reopened == [h.appURL] }
        XCTAssertTrue(reopened)
        XCTAssertEqual(FakeRelease.version(at: h.appURL), "9.9.9")
        XCTAssertEqual(StubGitHub.requests.filter { $0.url == FakeRelease.zipURL("v9.9.9") }.count, 1, "a second click downloads nothing more")
        XCTAssertTrue(h.logText.contains("update v9.9.9: installed, reopening"))
        XCTAssertEqual(try panel(h).texts, ["Add your printer", "Installing update…"], "until this copy quits")
    }

    func testAReleaseSignedWithAnotherKeyIsNotInstalled() async throws {
        let h = ModelHarness(self)
        try h.installApp()
        try h.publish("v9.9.9", signedBy: Curve25519.Signing.PrivateKey())
        await offerUpdate(h)
        h.model.installUpdate()
        let failed = await eventually { h.model.updateInstall == .failed }
        XCTAssertTrue(failed)
        XCTAssertEqual(try panel(h).texts, ["Add your printer", "Can't install the update"])
        XCTAssertEqual(FakeRelease.version(at: h.appURL), ModelHarness.version)
        XCTAssertEqual(h.reopened, [])
        XCTAssertTrue(h.logText.contains("update v9.9.9: badSignature"))
        h.model.forgetUpdateCheck()
        XCTAssertNil(h.model.updateInstall)
        XCTAssertNotNil(try panel(h).find("Install PrintGlance update"), "the next open offers it again")
    }

    func testADownloadThatFailsSaysItCantInstall() async throws {
        let h = ModelHarness(self)
        try h.installApp()
        try h.publish("v9.9.9")
        StubGitHub.serve(FakeRelease.zipURL("v9.9.9"), status: 404, Data("Not Found".utf8))
        await offerUpdate(h)
        h.model.installUpdate()
        let failed = await eventually { h.model.updateInstall == .failed }
        XCTAssertTrue(failed)
        XCTAssertTrue(h.logText.contains("update v9.9.9: download failed"))
        XCTAssertEqual(FakeRelease.version(at: h.appURL), ModelHarness.version)
    }

    func testInstalledButNotReopenedAsksToQuitAndReopen() async throws {
        let h = ModelHarness(self)
        h.reopens = false
        try h.installApp()
        try h.publish("v9.9.9")
        await offerUpdate(h)
        h.model.installUpdate()
        let installed = await eventually { h.model.updateInstall == .installed }
        XCTAssertTrue(installed)
        XCTAssertEqual(try panel(h).texts, ["Add your printer", "Quit and reopen to finish updating"])
        h.model.forgetUpdateCheck()
        XCTAssertEqual(h.model.updateInstall, .installed, "opening the panel again doesn't offer it twice")
    }

    func testAReleaseWithoutASignatureOffersTheDownload() async throws {
        let h = ModelHarness(self)
        try h.installApp()
        try h.publish("v9.9.9", signature: false)
        await offerUpdate(h)
        XCTAssertFalse(h.model.canInstallUpdate)
        XCTAssertNotNil(try panel(h).find("Download PrintGlance update"))
    }

    func testClickingTheVersionOfflineSaysItCantCheck() async throws {
        let h = ModelHarness(self)
        h.model.checkForUpdate()
        let done = await eventually { h.model.updateCheck == .failed }
        XCTAssertTrue(done)
        XCTAssertEqual(try panel(h).texts, ["Add your printer", "Can't check for updates"])
    }

    /// SwiftUI exposes either the explicit menu label or the symbol's default title.
    /// Check both names without relaxing control count, order or the labels that follow.
    private func assertMenuControls(_ screen: Screen, followedBy other: [String],
                                    file: StaticString = #filePath, line: UInt = #line) {
        let labels = screen.controls.map(\.label)
        XCTAssertTrue(labels == ["More options"] + other || labels == ["More"] + other,
                      "Expected the More menu followed by \(other), got \(labels)", file: file, line: line)
    }

    func testFirstRunOffersAddPrinter() throws {
        let s = try panel(ModelHarness(self))
        XCTAssertEqual(s.texts, ["Add your printer"])
        assertMenuControls(s, followedBy: ["Add Printer"])
    }

    func testConnecting() throws {
        let h = ModelHarness(self)
        h.add(.x2d())
        let s = try panel(h)
        XCTAssertEqual(s.texts, ["Connecting", "Connecting to the printer."])
    }

    func testRejectedCodeBeforeAnyReportOffersToFixIt() throws {
        let h = ModelHarness(self)
        h.add(.x2d()).first?.drop("MQTT CONNACK 5")
        let s = try panel(h)
        XCTAssertEqual(s.texts, [
            "Can't reach printer",
            "The access code was rejected. Check the access code on the printer's LAN or Network page.",
        ])
        XCTAssertNotNil(s.find("Update Access Code…"))
    }

    func testUnreachableWithoutACodeProblemOffersNoButton() throws {
        let h = ModelHarness(self)
        h.add(.x2d()).first?.drop("ECONNREFUSED")
        let s = try panel(h)
        XCTAssertEqual(s.texts, [
            "Can't reach printer",
            "It may be switched off or still starting up. If it's on, check the IP address on the printer's LAN or Network page.",
        ])
        XCTAssertNil(s.find("Update Access Code…"))
        XCTAssertEqual(h.model.strip.systemImage, "powersleep")
    }

    func testPrintingCardWithTheListAndSwitchingPrinters() throws {
        let h = ModelHarness(self)
        let links = h.add(.x2d(), .p1s())
        links.forEach { $0.accept() }
        links[0].report(Report.running(minutesLeft: 30))
        links[1].report(Report.running(minutesLeft: 90, job: "Gears", task: "t9"))
        let s = try panel(h)
        XCTAssertEqual(Array(s.texts.prefix(2)), ["Benchy", "X2D · Printing"], "the printer finishing soonest, named")
        let rows = s.controls.filter { $0.label.hasPrefix("X2D,") || $0.label.hasPrefix("P1S,") }
        XCTAssertEqual(rows.count, 2)

        try s.press(try XCTUnwrap(rows.last).label)
        XCTAssertEqual(Array(s.texts.prefix(2)), ["Gears", "P1S · Printing"])
        XCTAssertEqual(h.model.settings.focusId, PrinterSettings.p1s().serial, "the menu bar follows the click")
    }

    func testTheCardWindowStartsOnAClickedNotificationsPrinter() throws {
        let h = ModelHarness(self)
        let links = h.add(.x2d(), .p1s())
        links.forEach { $0.accept() }
        links[0].report(Report.running(minutesLeft: 30))
        links[1].report(Report.running(minutesLeft: 90, job: "Gears", task: "t9"))
        h.model.notificationClicked(serial: PrinterSettings.p1s().serial)

        // The panel waits for the menu bar click (`PanelOpened`); a window that's never key doesn't take it.
        let panel = try panel(h)
        XCTAssertEqual(Array(panel.texts.prefix(2)), ["Benchy", "X2D · Printing"])

        // The card window opens on it, like a panel open would.
        let window = try Screen(GlanceView(model: h.model, inWindow: true))
        assertReadsWell(window)
        XCTAssertEqual(window.size.width, 272)
        XCTAssertEqual(Array(window.texts.prefix(2)), ["Gears", "P1S · Printing"])
        XCTAssertNil(h.model.takePendingSelection(), "taken once")
    }

    func testOnePrinterHasNoList() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(.x2d()).first)
        link.accept()
        link.report(Report.state("IDLE"))
        let s = try panel(h)
        XCTAssertEqual(s.texts, ["X2D", "Idle"])
        assertMenuControls(s, followedBy: [])
    }

    // MARK: - History

    private func historyRow(_ i: Int, serial: String = "x2d", outcome: String? = JobLog.outcomeOK, job: String? = "Benchy") -> JobLogRow {
        let start = Rows.now - Double(i + 1) * 3 * 3600
        return JobLogRow(
            serial: serial,
            name: serial.uppercased(),
            jobId: "t\(i)",
            job: job,
            filament: "PLA",
            startAt: start,
            endedAt: outcome == nil ? nil : start + 2 * 3600 + 300,
            outcome: outcome
        )
    }

    func testHistoryFiltersKeepTheMostRecentNameAndDistinguishCancels() throws {
        let now = Rows.now
        var older = historyRow(1, outcome: JobLog.outcomeFail)
        older.startAt = now - 86400
        older.name = "Former name"
        older.failCode = GlanceContent.cancelCode
        older.sawStart = false
        older.pauses = ["", "0700-2000-0002-0001"]
        let rows = [historyRow(0), historyRow(0, serial: "p1s", outcome: JobLog.outcomeFail), older]
        XCTAssertEqual(GlanceContent.historyPrinters(rows).map(\.name), ["X2D", "P1S"])
        let result = GlanceContent.historyDays(rows, printer: "x2d", outcome: "Canceled", now: now)
        XCTAssertEqual(result.first?.title, "Yesterday")
        XCTAssertEqual(result.flatMap(\.rows), [older])
        XCTAssertTrue(GlanceContent.historyDays(rows, printer: "x2d", outcome: "Failed", now: now).isEmpty)
        let details = GlanceContent.historyDetails(older)
        XCTAssertTrue(details[0].hasPrefix("First seen"))
        XCTAssertTrue(GlanceContent.historySummary(older, showPrinter: false).hasPrefix("First seen"))
        XCTAssertTrue(details.contains("Pause 1 · No error reported."))
        XCTAssertTrue(details.contains { $0.hasPrefix("Pause 2 · Filament ran out") })
        XCTAssertFalse(details.contains { $0.hasPrefix("Error ") })
    }

    func testEmptyHistory() throws {
        var closed = 0
        let s = try Screen(HistoryView(rows: [], now: Rows.now, onExport: {}, onClose: { closed += 1 }))
        assertReadsWell(s)
        XCTAssertEqual(s.texts, ["History", "No prints on this Mac yet."])
        XCTAssertFalse(try s.control("Export CSV").enabled)
        try s.press("Back")
        XCTAssertEqual(closed, 1)
    }

    func testHistoryRowsSayHowEachPrintEnded() throws {
        var exported = 0
        let rows = [historyRow(0, outcome: nil), historyRow(1, outcome: JobLog.outcomeFail, job: nil), historyRow(2)]
        let s = try Screen(HistoryView(rows: rows, now: Rows.now, onExport: { exported += 1 }, onClose: {}))
        // Each row reads as one element: "<job or printer>, <started> · <took> · <outcome>".
        let read = s.controls.map(\.label).filter { $0.contains(" · ") }
        guard read.count == 3 else { return XCTFail("Unexpected history rows \(read)") }
        XCTAssertTrue(read[0].hasPrefix("Benchy, ") && read[0].hasSuffix(" · Printing"), read[0])
        XCTAssertTrue(read[1].hasPrefix("X2D, ") && read[1].hasSuffix(" · 2h 05m · Failed"), "no job name: the printer's; \(read[1])")
        XCTAssertTrue(read[2].hasPrefix("Benchy, ") && read[2].hasSuffix(" · 2h 05m · Finished"), read[2])
        XCTAssertFalse(read[2].contains("X2D"), "one printer, so rows don't name it")
        try s.press(read[0])
        XCTAssertTrue(s.has("Filament · PLA"))
        try s.press(read[0])
        XCTAssertFalse(s.has("Filament · PLA"))
        try s.press("Export CSV")
        XCTAssertEqual(exported, 1)
    }

    func testClearHistoryIsOfferedOnlyWhenThereIsSomethingToClear() throws {
        var cleared = 0
        let s = try Screen(HistoryView(rows: [historyRow(0, outcome: nil), historyRow(1)], now: Rows.now,
                                       onExport: {}, onClose: {}, onClear: { cleared += 1 }))
        assertReadsWell(s)
        XCTAssertTrue(try s.control("Clear History…").enabled)
        try s.press("Clear History…")
        XCTAssertEqual(cleared, 1)

        let running = try Screen(HistoryView(rows: [historyRow(0, outcome: nil)], now: Rows.now, onExport: {}, onClose: {}))
        XCTAssertNil(running.find("Clear History…"), "a print in progress isn't cleared")
        let empty = try Screen(HistoryView(rows: [], now: Rows.now, onExport: {}, onClose: {}))
        XCTAssertNil(empty.find("Clear History…"))
    }

    func testHistoryNamesThePrinterWhenThereAreSeveral() throws {
        let s = try Screen(HistoryView(rows: [historyRow(0), historyRow(1, serial: "p1s")], now: Rows.now, onExport: {}, onClose: {}))
        XCTAssertTrue(s.controls.contains { $0.label.hasPrefix("Benchy, X2D · ") }, "\(s.texts)")
        XCTAssertTrue(s.controls.contains { $0.label.hasPrefix("Benchy, P1S · ") })
    }

    func testHistoryRowWithoutAJobNamesThePrinterOnceAndSaysCanceled() throws {
        var canceled = historyRow(1, serial: "p1s", outcome: JobLog.outcomeFail, job: nil)
        canceled.failCode = GlanceContent.cancelCode
        let s = try Screen(HistoryView(rows: [historyRow(0), canceled], now: Rows.now, onExport: {}, onClose: {}))
        assertReadsWell(s)
        let row = try XCTUnwrap(s.controls.map(\.label).first { $0.hasPrefix("P1S, ") }, "\(s.texts)")
        XCTAssertFalse(row.hasPrefix("P1S, P1S"), "the title already names the printer: \(row)")
        XCTAssertTrue(row.hasSuffix(" · 2h 05m · Canceled"), row)
        XCTAssertFalse(row.contains("The print was canceled."), "the outcome says it")
    }
}
