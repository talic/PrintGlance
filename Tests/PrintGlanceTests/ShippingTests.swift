import Foundation
import XCTest
@testable import PrintGlance

/// What ships with the app and what the README promises, checked against the code that keeps the promise.
/// When one of these fails, change the README and the code together.
final class ShippingTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func file(_ name: String) throws -> String {
        try String(contentsOf: Self.root.appendingPathComponent(name), encoding: .utf8)
    }

    private func readme(contains phrase: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(try self.file("README.md").contains(phrase), "README no longer says: \(phrase)", file: file, line: line)
    }

    // MARK: - Info.plist

    func testInfoPlistKeepsTheAppAMenuBarApp() throws {
        let data = try Data(contentsOf: Self.root.appendingPathComponent("Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "local.PrintGlance",
                       "saved printers, history, and the Keychain service hang off this ID; changing it loses them")
        XCTAssertEqual(plist["LSUIElement"] as? Bool, true, "no Dock icon")
        XCTAssertEqual(plist["LSMultipleInstancesProhibited"] as? Bool, true, "two copies would both hold MQTT sessions")
        XCTAssertEqual(plist["CFBundleExecutable"] as? String, "PrintGlance")
        XCTAssertEqual(plist["LSMinimumSystemVersion"] as? String, "14.0")
        XCTAssertTrue(try file("Package.swift").contains(".macOS(.v14)"), "Package.swift and Info.plist agree on macOS 14")
        let why = try XCTUnwrap(plist["NSLocalNetworkUsageDescription"] as? String)
        XCTAssertTrue(why.contains("Bambu printers"), "macOS shows this when discovery first runs")
        let version = try XCTUnwrap(plist["CFBundleShortVersionString"] as? String)
        XCTAssertNotNil(version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression), "release.yml matches tags v\(version)")
        XCTAssertNotNil(Int(try XCTUnwrap(plist["CFBundleVersion"] as? String)))
    }

    /// After an update, the log shows whether the new copy started, and which version and copy it was.
    func testLaunchLineNamesVersionBuildAndCopy() throws {
        XCTAssertEqual(
            GlanceModel.launchLine(info: ["CFBundleShortVersionString": "1.8.0", "CFBundleVersion": "27"],
                                   bundlePath: "/Applications/PrintGlance.app"),
            "launched 1.8.0 (27) /Applications/PrintGlance.app"
        )
        XCTAssertEqual(GlanceModel.launchLine(info: nil, bundlePath: "/tmp/PrintGlance"), "launched ? (?) /tmp/PrintGlance")
        let data = try Data(contentsOf: Self.root.appendingPathComponent("Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertFalse(GlanceModel.launchLine(info: plist, bundlePath: "/Applications/PrintGlance.app").contains("?"),
                       "Info.plist has both keys the line reads")
    }

    func testAccessCodeKeychainServiceMatchesTheBundle() {
        XCTAssertEqual(AccessCodeStore.service, "local.PrintGlance.accessCode", "1.1.7 saved codes under this service")
    }

    // MARK: - README promises

    func testCommandDragKeepsTheIconInView() throws {
        try readme(contains: "To keep the PrintGlance icon in view, hold Command and drag it to the right. Icons further right stay visible longest.")
        XCTAssertEqual(GlanceCopy.keepIconInView, "To keep the icon in view, hold Command and drag it to the right.")
        XCTAssertTrue(GlanceCopy.hiddenIconNotice(compactOn: false, menuBarSettings: true).message
            .contains("Icons further right stay visible longest."))
    }

    func testCompactMenuBarIconShowsOnlyTheIcon() throws {
        try readme(contains: "open **Settings…**, choose **General** and select **Compact**. The menu bar then shows only the icon, without the percent and finish time.")
        XCTAssertEqual(MenuBarMode.allCases.map(\.rawValue), ["Detailed", "Progress", "Compact"])
        let printing = GlanceContent.strip(row: Printer(id: "x2d", name: "X2D", state: "RUNNING", percent: 52, job: "Benchy", jobId: "t1"))
        XCTAssertFalse(printing.title.isEmpty)
        XCTAssertEqual(GlanceContent.menuBarStrip(printing, compact: true).title, "")
        XCTAssertEqual(GlanceContent.menuBarStrip(printing, compact: true).systemImage, printing.systemImage)
    }

    @MainActor
    func testAHiddenIconIsMentionedOnceAndTheAppOpensTheCard() throws {
        try readme(contains: "If PrintGlance sees that macOS hid its icon, it tells you once.")
        try readme(contains: "While the icon is hidden, open PrintGlance from Spotlight or Finder, and the print card opens in a window.")
        XCTAssertEqual(GlanceModel.hiddenIconNoticeKey, "pg.menuBar.hiddenNoticeShown", "once ever, not once per launch")
        XCTAssertTrue(GlanceCopy.hiddenIconNotice(compactOn: true, menuBarSettings: false).message
            .contains("open PrintGlance from Spotlight or Finder to see the print card"))
        XCTAssertEqual(CardWindow.reopenShows(SavedPrinters.empty.adding(.x2d())), .card)
        XCTAssertEqual(CardWindow.reopenShows(.empty), .setup, "the Add Printer window opens while no printer is set up")
    }

    func testPrinterLimit() throws {
        try readme(contains: "PrintGlance watches up to four printers.")
        XCTAssertEqual(SavedPrinters.maxCount, 4)
        try readme(contains: "It watches up to four printers, like the Mac app")
        XCTAssertTrue(GlanceCopy.phoneTooMany().message.hasPrefix("PrintGlance watches up to four printers."))
    }

    func testAutomaticDiscoveryUsesTheReportedLocalAddress() throws {
        try readme(contains: "Automatic discovery only lists printers that reply from the same local IPv4 address they report.")
        try readme(contains: "click **Printer not listed?** under the list")
        let reply = "Location: 192.168.1.8\r\nDevName.bambu.com: Printer\r\n"
        XCTAssertNotNil(PrinterDiscovery.parse(reply, from: "192.168.1.8"))
        XCTAssertNil(PrinterDiscovery.parse(reply, from: "192.168.1.9"))
        XCTAssertFalse(PrinterDiscovery.isLANAddress("192.0.2.8"))
    }

    func testSupportedModelsAreOnesTheSearchNames() throws {
        try readme(contains: "such as the A1, P1, P2S, X1, H2, and X2D.")
        // One model code from each family named in the README.
        XCTAssertEqual(["N2S", "C12", "N7", "BL-P002", "O1D", "N6"].map(PrinterDiscovery.modelName),
                       ["A1", "P1S", "P2S", "X1", "H2D", "X2D"])
    }

    @MainActor
    func testWidgetRequestsRefreshDuringAPrintAndWhenIdle() throws {
        try readme(contains: "every 15 minutes during a print, including pauses, and once an hour otherwise")
        let now = Rows.now
        func request(_ row: Printer) -> Date {
            GlanceContent.phoneNextFetch([PhoneStatus(printer: row, at: now)], now: now)
        }
        XCTAssertEqual(request(Rows.printing()), now + 15 * 60)
        XCTAssertEqual(request(Rows.paused()), now + 15 * 60)
        XCTAssertEqual(request(Rows.idle()), now + 3600)
        var ending = Rows.printing()
        ending.remainingS = 60
        XCTAssertEqual(request(ending), now + 120)
    }

    func testAnotherSerialAtTheAddressSaysSo() throws {
        try readme(contains: "If PrintGlance says the printer at this IP address has another serial")
        let detail = GlanceCopy.feedDownDetail(reason: "\(MQTT311Client.wrongSerialReason) OTHERPRINTER")
        XCTAssertTrue(detail.hasPrefix("The printer at this IP address has serial OTHERPRINTER."))
    }

    @MainActor
    func testOpenAtLoginStartsOn() throws {
        try readme(contains: "offers **Open at login**, which starts turned on")
        XCTAssertTrue(SetupFlow(mode: .add, saved: .empty).openAtLogin)
    }

    func testHistoryLength() throws {
        try readme(contains: "PrintGlance keeps the last 50 jobs on this Mac")
        XCTAssertEqual(JobLog.cap, 50)
    }

    func testClearHistoryKeepsAPrintInProgress() throws {
        try readme(contains: "To clear it, click **Clear History…** below the list, then click **Clear**. A print in progress stays.")
        var log = JobLog(rows: [
            JobLogRow(serial: "x2d", name: "X2D", jobId: "t1", startAt: Date(), outcome: nil),
            JobLogRow(serial: "x2d", name: "X2D", jobId: "t0", startAt: Date(), outcome: JobLog.outcomeOK),
        ])
        log.clearEnded()
        XCTAssertEqual(log.rows.map(\.jobId), ["t1"])
    }

    func testLowFilamentThreshold() throws {
        try readme(contains: "drops below 20%")
        XCTAssertEqual(FilamentAlert.thresholdPercent, 20)
        try readme(contains: "It ignores readings below 5%")
        XCTAssertEqual(RunoutTracker.floor, 5)
    }

    func testFinishTimeLearnsFromTheLastFivePrints() throws {
        try readme(contains: "the middle of that printer's last five prints")
        XCTAssertEqual(Overrun.keep, 5)
    }

    func testQuietHours() throws {
        try readme(contains: "choose **9 PM–6 AM**, **10 PM–7 AM**, **11 PM–8 AM**, or **Midnight–9 AM**")
        try readme(contains: "**Print Finished** waits until the hours end")
        let us = Locale(identifier: "en_US")
        XCTAssertEqual(
            PrintNotifyPrefs.quietHoursChoices.map { GlanceContent.quietHoursChoice($0, locale: us) },
            ["Off", "9 PM–6 AM", "10 PM–7 AM", "11 PM–8 AM", "Midnight–9 AM"]
        )
        XCTAssertEqual(QuietHours.starts.map { QuietHours(startHour: $0).endHour }, [6, 7, 8, 9])
        try readme(contains: "On a 24-hour clock they read **22:00–07:00**.")
        XCTAssertEqual(GlanceContent.quietHoursChoice(.default, locale: Locale(identifier: "en_GB")), "22:00–07:00")
        try readme(contains: "such as **10 PM–7 AM** or **Off**")
        XCTAssertEqual(GlanceContent.quietHoursTitle(.default, locale: us), "Quiet Hours (10 PM–7 AM)")
        XCTAssertEqual(GlanceContent.quietHoursTitle(nil, locale: us), "Quiet Hours (Off)")
    }

    func testNotificationDefaults() throws {
        try readme(contains: "**Quiet Hours** starts turned off. The others start turned on.")
        let d = scratchDefaults()
        let prefs = PrintNotifyPrefs.load(d)
        XCTAssertEqual([prefs.pause, prefs.fail, prefs.finish, prefs.comingOff, prefs.offline, prefs.lowFilament], Array(repeating: true, count: 6))
        XCTAssertFalse(prefs.quietHours)
        XCTAssertNil(prefs.quietWindow)
        XCTAssertEqual(prefs.quietHoursStart, 22, "Quiet Hours turned on before the choice keeps 10 PM–7 AM")
    }

    func testFinishingSoonLeadTimes() throws {
        try readme(contains: "choose **5 Minutes Before**, **10 Minutes Before**, **15 Minutes Before**, or **30 Minutes Before**. To stop it, choose **Off**. It starts at 10 minutes.")
        XCTAssertEqual(
            PrintNotifyPrefs.finishingSoonChoices.map(GlanceContent.finishingSoonChoice(lead:)),
            ["Off", "5 Minutes Before", "10 Minutes Before", "15 Minutes Before", "30 Minutes Before"]
        )
        XCTAssertEqual(PrintNotifyPrefs.load(scratchDefaults()).finishingSoonLead, 10)
        try readme(contains: "such as **10 Minutes Before**")
        XCTAssertEqual(GlanceContent.finishingSoonTitle(lead: 10), "Print Finishing Soon (10 Min Before)")
    }

    func testFinishingSoonComesAgainOnlyForALongWayToGo() throws {
        try readme(contains: "It comes again only if the time left climbs to more than 10 minutes above your choice.")
        XCTAssertEqual(ComingOff.againS, 10 * 60)
    }

    @MainActor
    func testLookUpOnNotices() throws {
        try readme(contains: "A paused or failed notice with an error code also has **Look Up**.")
        XCTAssertEqual(GlanceModel.lookUpCategory().actions.map(\.title), ["Look Up"])
    }

    func testLostConnectionSettle() throws {
        try readme(contains: "or for 2 minutes after this Mac's network changes")
        XCTAssertEqual(PrintNotify.networkSettle, 120)
    }

    func testFinishedTitleCollapses() throws {
        try readme(contains: "After 2 hours, only the checkmark")
        XCTAssertEqual(GlanceContent.finishTitleFor, 2 * 3600)
    }

    func testCardExamplesReadAsTheREADMEShowsThem() throws {
        var row = Printer(id: "x2d", name: "X2D", state: "RUNNING", percent: 52, job: "Benchy", jobId: "t1")
        row.layer = 18
        row.layerTotal = 29
        try readme(contains: "the line under it names the printer, such as **X2D · Printing**")
        XCTAssertEqual(GlanceContent.subtitle(row, namingPrinter: true), "X2D · Printing")

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        // Saturday 2026-08-22 10:00 GMT; the print ran 4h 43m and finished 14:02 the day before.
        let now = Date(timeIntervalSince1970: 1_787_392_800)
        let ended = Date(timeIntervalSince1970: 1_787_320_920)
        row.state = "FINISH"
        try readme(contains: "After 2 hours, the time it finished instead, such as **14:02 yesterday**")
        XCTAssertEqual(GlanceContent.cardHero(row, occupancyEndedAt: ended, now: now, calendar: cal, locale: Locale(identifier: "en_GB")),
                       "14:02 yesterday")
        try readme(contains: "**Took 4h 43m**, when PrintGlance saw it start and finish")
        XCTAssertEqual(GlanceContent.tookLine(row, startedAt: ended - 283 * 60, endedAt: ended), "Took 4h 43m")
        XCTAssertNil(GlanceContent.tookLine(row, startedAt: ended - 283 * 60, endedAt: nil))

        row.state = "FAILED"
        try readme(contains: "**Stopped at 52% · Layer 18 / 29**")
        XCTAssertEqual(GlanceContent.stoppedLine(row), "Stopped at 52% · Layer 18 / 29")

        try readme(contains: "or **Empty**")
        XCTAssertEqual(GlanceContent.trayLine(AMSTray(id: "A3", name: nil, remain: nil, color: nil, label: "A3", unit: "A")), "A3 · Empty")
        try readme(contains: "An external spool shows no percent, because the printer can't measure it. An empty external holder isn't listed.")
        XCTAssertEqual(BambuPrint.trays(["vt_tray": ["tray_type": "PLA", "remain": 0]]).map(GlanceContent.trayLine), ["External · PLA"])
        XCTAssertTrue(BambuPrint.trays(["vt_tray": ["tray_type": "", "remain": 0]]).isEmpty)
        try readme(contains: "orange symbol appears when the AMS is humid: **Humid**, or 60% and up")
        XCTAssertTrue(GlanceContent.isHumid(AMSUnit(id: "A", humidityLevel: 2)))
        XCTAssertEqual(GlanceContent.humidityText(AMSUnit(id: "A", humidityLevel: 2)), "Humid")
        XCTAssertTrue(GlanceContent.isHumid(AMSUnit(id: "A", humidityPercent: 60)))
        XCTAssertFalse(GlanceContent.isHumid(AMSUnit(id: "A", humidityPercent: 59)))
    }

    func testUpdateAvailableInstallsASignedUpdate() throws {
        try readme(contains: "Click **Update available**. PrintGlance downloads the new version and checks that its developer signed it. Then it replaces itself and opens again.")
        try readme(contains: "If the card says **Can't install the update**, try again later.")
        XCTAssertEqual(GlanceContent.updateInstallLine(.failed), "Can't install the update")
        XCTAssertNotNil(Data(base64Encoded: AppUpdate.signingKey), "the key the README's signature check uses")
    }

    func testAttentionAndFreshnessPromises() throws {
        try readme(contains: "The print card opens in a window on that printer.")
        try readme(contains: "**Finish unconfirmed**")
        try readme(contains: "**Runout** instead of its remaining estimate")
    }

    func testDailyUpdateCheck() throws {
        try readme(contains: "Once a day PrintGlance checks GitHub.")
        XCTAssertEqual(AppUpdate.day, 24 * 60 * 60)
        try readme(contains: "choose **Check for Updates…**. The card shows **Update available**, or **PrintGlance is up to date**.")
        XCTAssertEqual(GlanceContent.updateCheckLine(.upToDate, available: nil), "PrintGlance is up to date")
    }

    func testMenuBarStageWords() throws {
        try readme(contains: "**Heating**, **Leveling**, **Loading**, **Unloading**, **Calibrating**, **Cleaning**, **Homing**, or **Starting**")
        let words = Set((0...255).map { GlanceContent.shortStage(BambuPrint.stageLabel(state: "PREPARE", printObj: ["stg_cur": $0])) })
        XCTAssertEqual(words, ["Heating", "Leveling", "Loading", "Unloading", "Calibrating", "Cleaning", "Homing", "Starting"])
    }

    func testPausedExampleReadsAsTheREADMEShowsIt() throws {
        try readme(contains: "**Filament ran out in AMS A, slot 2.**")
        try readme(contains: "**Error 0700-2100-0002-0001**")
        XCTAssertEqual(GlanceContent.errorReason(code: "0700-2100-0002-0001"), "Filament ran out in AMS A, slot 2.")
    }

    func testPausedNoticeReadsAsTheREADMEShowsIt() throws {
        try readme(contains: "A paused print reads **X2D paused**, then **Benchy · 52%**, then a short reason")
        var notify = PrintNotify(prefs: .default)
        let row = Printer(id: "x2d", name: "X2D", state: "RUNNING", percent: 52, job: "Benchy", jobId: "t1")
        _ = notify.observe(GlanceContent(result: .doc(PrintDoc(v: 1, focusId: nil, printers: [row]))))
        var paused = row
        paused.state = "PAUSE"
        paused.hmsCode = "0700-2100-0002-0001"
        let alert = notify.observe(GlanceContent(result: .doc(PrintDoc(v: 1, focusId: nil, printers: [paused])))).alert
        XCTAssertEqual(alert?.title, "X2D paused")
        XCTAssertEqual(alert?.subtitle, "Benchy · 52%")
        XCTAssertEqual(alert?.body, "Filament ran out in AMS A, slot 2.")
    }

    func testAStopIsntBlamedOnAStandingMessageAsTheREADMESays() throws {
        try readme(contains: "A message the printer was already showing a minute or more before it paused isn't taken as the reason")
        XCTAssertEqual(BambuPrint.standingAfter, 60)
        try readme(contains: "With no code, a paused print reads **The printer reported no problem. It was probably paused on the printer or in an app.**")
        XCTAssertEqual(GlanceContent.stopNoticeBody(Printer(id: "x2d", name: "X2D", state: "PAUSE")),
                       "The printer reported no problem. It was probably paused on the printer or in an app.")
    }

    func testMenuBarRankingReadsAsTheREADMEListsIt() throws {
        try readme(contains: "3. A printer that lost its connection during a print\n4. A failed printer\n5. A finished or canceled printer")
        try readme(contains: "7. A printer that is probably switched off: it wasn't printing when PrintGlance last heard from it, or it hasn't answered since PrintGlance started")
        func p(_ id: String, _ state: String) -> Printer { Printer(id: id, name: id, state: state) }
        var lost = p("lost", "OFFLINE")
        lost.lastState = "PAUSE"
        var canceled = p("canceled", "FAILED")
        canceled.printError = GlanceContent.cancelCode
        var wasIdle = p("wasIdle", "OFFLINE")
        wasIdle.lastState = "IDLE"
        let never = p("never", "OFFLINE")
        let shuffled = [never, wasIdle, p("idle", "IDLE"), canceled, p("failed", "FAILED"), lost, p("printing", "RUNNING"), p("paused", "PAUSE")]
        XCTAssertEqual(
            PrintDoc(v: 1, focusId: nil, printers: shuffled).ranked().map(\.id),
            ["paused", "printing", "lost", "failed", "canceled", "idle", "never", "wasIdle"]
        )
    }

    func testCanceledPrintIsCalm() throws {
        try readme(contains: "| Canceled | A stop icon | **Canceled**, in gray. Then how far it got, such as **Stopped at 52% · Layer 18 / 29**, and the AMS trays. The printer reports a canceled print as failed, but PrintGlance tells them apart and sends no **Print Failed** notice |")
        var notify = PrintNotify(prefs: .default)
        var row = Printer(id: "x2d", name: "X2D", state: "RUNNING", percent: 52, job: "Benchy", jobId: "t1")
        _ = notify.observe(GlanceContent(result: .doc(PrintDoc(v: 1, focusId: nil, printers: [row]))))
        row.state = "FAILED"
        row.printError = "0300-400C"
        XCTAssertNil(notify.observe(GlanceContent(result: .doc(PrintDoc(v: 1, focusId: nil, printers: [row])))).alert)
        XCTAssertEqual(GlanceContent.stateWord(row), "Canceled")
        XCTAssertEqual(GlanceContent.strip(row: row).systemImage, "stop.circle")
        row.layer = 18
        row.layerTotal = 29
        XCTAssertEqual(GlanceContent.stoppedLine(row), "Stopped at 52% · Layer 18 / 29")
        XCTAssertFalse(GlanceContent.showsErrors(row))
    }

    func testOfflineMenuBarAndWords() throws {
        try readme(contains: "A Wi-Fi icon with a slash if the printer was printing or paused, rejected its access code, or answers but sends no status when asked again. Otherwise a moon: the printer is probably switched off")
        try readme(contains: "With the moon, the card says **It may be switched off.**")
        try readme(contains: "A printer that answers but sends no status when asked again says **Connected, but the printer hasn't sent its status.** PrintGlance keeps asking, less and less often")
        var row = Printer(id: "x2d", name: "X2D", state: "OFFLINE")
        row.lastState = "IDLE"
        XCTAssertEqual(GlanceContent.strip(row: row).systemImage, "powersleep", "the moon")
        XCTAssertTrue(GlanceCopy.offlineDetail(row, reason: "connect timed out").hasPrefix("It may be switched off."))
        row.lastState = "PAUSE"
        XCTAssertEqual(GlanceContent.strip(row: row).systemImage, "wifi.slash")
        row.lastState = "IDLE"
        row.codeRejected = true
        XCTAssertEqual(GlanceContent.strip(row: row).systemImage, "wifi.slash")
        var silent = Printer(id: "a1", name: "A1 mini", state: "OFFLINE")
        silent.awaitingState = true
        XCTAssertEqual(GlanceContent.strip(row: silent).systemImage, "wifi.slash")
        XCTAssertTrue(GlanceCopy.offlineDetail(silent, reason: nil).hasPrefix("Connected, but the printer hasn't sent its status."))
        XCTAssertFalse(Pushall.awaitingState(handshake: true, hasState: false, asks: 1), "not before it is asked again")
        XCTAssertTrue(Pushall.awaitingState(handshake: true, hasState: false, asks: 2))
        XCTAssertEqual(Pushall.retryGaps, [10, 30, 60, 120], "less and less often")
        XCTAssertEqual(Pushall.retryEvery, 300)
    }

    func testMenuBarBeforeAReport() throws {
        try readme(contains: "Until you add a printer, **Set Up** shows next to it.")
        XCTAssertEqual(GlanceContent.strip(.needsSetup).title, "Set Up")
        try readme(contains: "While PrintGlance connects, **…** shows next to the printer icon.")
        XCTAssertEqual(GlanceContent.strip(.connecting).title, "…")
    }

    func testHistoryOutcomeWords() throws {
        try readme(contains: "**Finished**, **Failed**, **Canceled**, or **Printing**. **Failed** is red, with the reason below it when the printer gave one, such as **The nozzle may be clogged.**")
        var row = JobLogRow(serial: "x2d", name: "X2D", jobId: "t1", startAt: Date(), outcome: nil)
        var words = [GlanceContent.historyOutcome(row)]
        row.outcome = JobLog.outcomeOK
        words.append(GlanceContent.historyOutcome(row))
        row.outcome = JobLog.outcomeFail
        row.failCode = "0300-4006"
        words.append(GlanceContent.historyOutcome(row))
        XCTAssertEqual(GlanceContent.historyNotes(row), ["The nozzle may be clogged."])
        row.failCode = GlanceContent.cancelCode
        words.append(GlanceContent.historyOutcome(row))
        XCTAssertEqual(words, ["Printing", "Finished", "Failed", "Canceled"])
    }

    func testSlotNames() throws {
        try readme(contains: "(**A1**…**D4**, **HT-A**, **External**)")
        XCTAssertEqual(BambuPrint.unitLabel(3), "D")
        XCTAssertEqual(BambuPrint.unitLabel(128), "HT-A")
    }

    func testLostConnectionNoticeWording() throws {
        try readme(contains: "**Lost connection to X2D** with **Benchy was at 52%. PrintGlance keeps trying.**")
        var notify = PrintNotify(prefs: .default)
        let row = Printer(id: "x2d", name: "X2D", state: "RUNNING", percent: 52, job: "Benchy", jobId: "t1")
        _ = notify.observe(GlanceContent(result: .doc(PrintDoc(v: 1, focusId: nil, printers: [row]))))
        var offline = row
        offline.state = "OFFLINE"
        let alert = notify.observe(GlanceContent(result: .doc(PrintDoc(v: 1, focusId: nil, printers: [offline])))).alert
        XCTAssertEqual(alert?.title, "Lost connection to X2D")
        XCTAssertEqual(alert?.body, "Benchy was at 52%. PrintGlance keeps trying.")
    }

    func testReadOnlyAndLocalPromise() throws {
        try readme(contains: "It never pauses, stops, or starts a print.")
        try readme(contains: "The only things it fetches from the internet are a check on GitHub for a newer version, once a day or when you ask, and the new version when you click **Update available**.")
        // The only URLs the app requests itself; Bambu's pages open in the browser only when clicked.
        let sources = try FileManager.default.contentsOfDirectory(
            at: Self.root.appendingPathComponent("Sources/PrintGlance"), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }
        var requested: [String] = []
        for url in sources {
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains("session.data(") || text.contains("dataTask(") { requested.append(url.lastPathComponent) }
        }
        XCTAssertEqual(requested, ["AppUpdate.swift"])
    }
}
