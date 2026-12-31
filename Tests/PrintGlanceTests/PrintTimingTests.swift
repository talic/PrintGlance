import XCTest
@testable import PrintGlance

@MainActor
final class PrintTimingTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let printer = PrinterSettings.x2d()

    func testSplitStartupDoesNotSpendTheReminderOnTheOldTime() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(printer).first)
        link.accept()
        link.report(["gcode_state": "FINISH", "task_id": "old", "mc_percent": 100,
                     "layer_num": 190, "mc_remaining_time": 2, "stg_cur": 66])
        link.report(["task_id": "new"])
        link.report(["gcode_state": "RUNNING"])
        XCTAssertNil(h.row(printer.serial)?.remainingS)
        XCTAssertNil(h.row(printer.serial)?.percent)
        XCTAssertNil(h.row(printer.serial)?.eta)
        link.report(["mc_percent": 0, "mc_remaining_time": 0, "layer_num": 0, "stg_cur": 0])
        link.report(["mc_remaining_time": 1])
        XCTAssertTrue(h.notifications.posted.isEmpty)
        link.report(["mc_remaining_time": 85, "mc_percent": 3, "layer_num": 2])
        XCTAssertEqual(h.notifications.posted.map(\.fireIn), [75 * 60])
        link.report(["mc_percent": 94, "mc_remaining_time": 6])
        link.report(["mc_percent": 95, "mc_remaining_time": 5])
        XCTAssertEqual(h.notifications.posted.map(\.fireIn), [4500, nil])
        XCTAssertEqual(h.notifications.posted.last?.body, "About 6 minutes left.")
    }

    /// A1 and P1 printers send only what changed, so a value both prints share comes once.
    func testAReprintKeepsWhatThePrinterDoesNotSendAgain() throws {
        for task in ["t1", "t2"] {
            let h = ModelHarness(self)
            let link = try XCTUnwrap(h.add(printer).first)
            link.answer(Report.running())
            link.report(["gcode_state": "FINISH", "mc_percent": 100, "layer_num": 29, "mc_remaining_time": 0])
            if task != "t1" { link.report(["task_id": task]) }
            link.report(["gcode_state": "PREPARE"])
            XCTAssertNil(h.row(printer.serial)?.percent, task)
            link.report(["gcode_state": "RUNNING", "mc_percent": 0, "mc_remaining_time": 60, "layer_num": 0])
            link.report(["mc_percent": 40, "mc_remaining_time": 36, "layer_num": 12])
            let row = try XCTUnwrap(h.row(printer.serial))
            XCTAssertEqual(row.job, "Benchy", task)
            XCTAssertEqual(row.layer, 12, task)
            if task == "t1" { XCTAssertEqual(row.layerTotal, 29) }
            XCTAssertEqual(h.notifications.posted.last?.subtitle, "Benchy", task)
        }
    }

    func testDetailsSentAheadOfTheNewStateAreKept() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(printer).first)
        link.answer(Report.running())
        link.report(["gcode_state": "FINISH", "mc_percent": 100, "layer_num": 29, "mc_remaining_time": 0])
        link.report(["task_id": "t2", "subtask_name": "Vase", "total_layer_num": 120,
                     "mc_percent": 0, "mc_remaining_time": 60, "layer_num": 0])
        link.report(["gcode_state": "RUNNING"])
        let row = try XCTUnwrap(h.row(printer.serial))
        XCTAssertEqual(row.job, "Vase")
        XCTAssertEqual(row.percent, 0)
        XCTAssertEqual(row.remainingS, 3600)
        XCTAssertEqual(row.layerTotal, 120)
        XCTAssertEqual(h.model.historyRows.first?.sawStart, true)
    }

    func testNoEstimateCannotBecomeOneMinute() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(printer).first)
        link.accept()
        for value: Any in [0, -1, "0", NSNull(), false, true] {
            link.report(Report.running().merging(["mc_remaining_time": value]))
            XCTAssertTrue(h.notifications.posted.isEmpty)
            let doc = try XCTUnwrap(h.doc)
            XCTAssertNil(PrinterFile.make(doc: doc, reports: [:], history: []).printers.first?.finishAt)
        }
        link.report(["mc_remaining_time": 9])
        XCTAssertEqual(h.notifications.posted.map(\.body), ["About 9 minutes left."])
    }

    func testShortPrintWaitsForProgressAndReusedIdentifiersWork() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(printer).first)
        link.accept()
        for count in 1...2 {
            link.report(["gcode_state": "PREPARE"])
            XCTAssertNil(h.row(printer.serial)?.remainingS)
            link.report(["gcode_state": "RUNNING", "mc_percent": 0, "layer_num": 0, "mc_remaining_time": 8])
            link.report(["mc_percent": 1, "layer_num": 1])
            let title = "X2D finishing soon"
            XCTAssertEqual(h.notifications.titles().filter { $0 == title }.count, count - 1)
            link.report(["mc_percent": 55, "layer_num": 4, "mc_remaining_time": 4])
            XCTAssertEqual(h.notifications.posted.filter { $0.title == title }.map(\.body),
                           Array(repeating: "About 4 minutes left.", count: count))
            link.report(["gcode_state": "FINISH"])
        }
    }

    func testStartingOrLosingTheEstimateWithdrawsTheTimer() {
        for state in ["PREPARE", "RUNNING", "SLICING"] {
            var notices = ComingOff()
            var p = Printer(id: "one", name: "Test", state: "RUNNING", percent: 45, remainingS: 1800)
            XCTAssertEqual(notices.consider(printer: p, prefs: .default, now: start)?.interval, 1200)
            p.state = state
            if state == "RUNNING" { p.remainingS = nil }
            let cancel = notices.consider(printer: p, prefs: .default, now: start + 5)
            XCTAssertEqual(cancel?.cancelIds, ["pg.comingoff.one."])
            XCTAssertNil(cancel?.interval)
        }
    }

    func testImmediateNoticeCanRecoverFromALargeCorrection() {
        var c = ComingOff()
        var p = Printer(id: "one", name: "Test", state: "RUNNING", percent: 60, remainingS: 300)
        XCTAssertTrue(c.consider(printer: p, prefs: .default, now: start)?.immediate == true)
        p.remainingS = 1200
        XCTAssertNil(c.consider(printer: p, prefs: .default, now: start + 1))
        p.remainingS = 1800
        XCTAssertEqual(c.consider(printer: p, prefs: .default, now: start + 2)?.interval, 1200)
    }

    func testQuietForecastCanMoveIntoDaylight() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let night = cal.date(bySettingHour: 6, minute: 0, second: 0, of: start)!
        var prefs = PrintNotifyPrefs.default
        prefs.quietHours = true
        var c = ComingOff()
        var p = Printer(id: "one", name: "Test", state: "RUNNING", percent: 60, remainingS: 1800)
        XCTAssertNil(c.consider(printer: p, prefs: prefs, now: night, calendar: cal)?.interval)
        p.remainingS = 4800
        XCTAssertEqual(c.consider(printer: p, prefs: prefs, now: night + 1, calendar: cal)?.interval, 4200)
    }

    func testAnOfflineFinishDoesNotTeachExtraUnloadingTime() {
        var o = Overrun()
        var p = Printer(id: "one", name: "Test", state: "RUNNING", percent: 99, remainingS: 60)
        o.observe(&p, now: start)
        p.state = "OFFLINE"
        o.observe(&p, now: start + 40)
        p.state = "FINISH"
        o.observe(&p, now: start + 600)
        XCTAssertTrue(o.late.isEmpty)
    }

    func testUnknownProgressIsNotAWitnessedStart() {
        var log = JobLog()
        var p = Printer(id: "one", name: "Test", state: "RUNNING", remainingS: 600)
        log.observe(printers: [p], now: start)
        p.state = "FINISH"
        log.observe(printers: [p], now: start + 600)
        XCTAssertNil(log.rows.first?.duration)
    }

    func testShortPrintSurvivesRelaunchAndASecondPrinterReportingFirst() throws {
        let h = ModelHarness(self)
        let other = PrinterSettings.p1s()
        let links = h.add(printer, other)
        links[0].answer(Report.running(percent: 0, minutesLeft: 7, layer: 0))
        links[0].report(["mc_percent": 25, "layer_num": 2])
        XCTAssertTrue(h.notifications.posted.isEmpty)
        h.relaunch()
        let next = h.add(printer, other)
        next[1].answer()
        next[0].answer(Report.running(percent: 40, minutesLeft: 4))
        XCTAssertTrue(h.notifications.posted.isEmpty)
        next[0].report(["mc_percent": 50])
        h.relaunch()
        let last = h.add(printer, other)
        last[1].answer()
        last[0].answer(Report.running(percent: 60, minutesLeft: 3))
        XCTAssertEqual(h.notifications.posted.map(\.body), ["About 4 minutes left."])
    }

    func testLateIdentityAndRepeatPrintDoNotDuplicateOrSilenceNotices() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(printer).first)
        link.answer(["gcode_state": "RUNNING", "mc_percent": 75, "mc_remaining_time": 5])
        link.report(["task_id": "local"])
        XCTAssertEqual(h.notifications.titles(), ["X2D finishing soon"])
        link.report(Report.ams(remain: 12))
        link.report(["gcode_state": "FINISH"])
        link.report(Report.running(minutesLeft: 7, task: "local"))
        XCTAssertEqual(h.notifications.titles().filter { $0 == "X2D finishing soon" }.count, 2)
        XCTAssertEqual(h.notifications.titles().filter { $0 == "X2D low on filament" }.count, 2)
    }

    func testChangingLeadReplacesAPendingTimerWithoutWaitingForAReport() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(printer).first)
        link.answer(Report.running(minutesLeft: 26))
        h.model.notifyPrefs.finishingSoonLead = 30
        XCTAssertEqual(h.notifications.posted.map(\.fireIn), [960, nil])
        XCTAssertEqual(h.notifications.posted.last?.body, "About 26 minutes left.")
    }

    func testPausedOrReconnectedPrintCanEndOnceWithoutAnotherRunningReport() {
        for middle in ["OFFLINE", "PAUSE"] {
            for end in ["FINISH", "FAILED"] {
                var n = PrintNotify(prefs: .default)
                func notice(_ state: String, job: String = "task") -> PrintNotifyOutcome {
                    let p = Printer(id: "one", name: "Test", state: state, jobId: job)
                    return n.observe(GlanceContent(result: .doc(PrintDoc(v: 1, printers: [p]))))
                }
                _ = notice("RUNNING")
                _ = notice(middle)
                let outcome = notice(end)
                XCTAssertEqual(outcome.alert?.kind, end == "FINISH" ? .finish : .fail)
                if middle == "PAUSE" { XCTAssertTrue(outcome.clears.contains("pg.pause.one")) }
                XCTAssertNil(notice(end).alert)
                _ = notice("RUNNING")
                _ = notice(middle)
                XCTAssertNil(notice(end, job: "other").alert)
            }
        }
    }

    func testAnUnobservedEndHasNoMeasuredDuration() {
        var log = JobLog()
        var p = Printer(id: "one", name: "Test", state: "PREPARE", percent: 0)
        log.observe(printers: [p], now: start)
        p.state = "OFFLINE"
        log.observe(printers: [p], now: start + 600)
        p.state = "FINISH"
        log.observe(printers: [p], now: start + 3600)
        XCTAssertFalse(log.rows[0].isOpen)
        XCTAssertNil(log.rows[0].duration)
    }

    func testWidgetIncludesTheActualFinishBetweenRefreshTicks() {
        let p = Printer(id: "one", name: "Test", state: "RUNNING", remainingS: 480)
        let dates = GlanceContent.phoneEntryDates([PhoneStatus(printer: p, at: start)], now: start + 17)
        XCTAssertTrue(dates.contains(start + 480))
    }

    func testLayerOnlyShortPrintWaitsUntilHalfway() {
        var c = ComingOff()
        var p = Printer(id: "one", name: "Test", state: "PREPARE", remainingS: 360, layer: 0, layerTotal: 10)
        XCTAssertNil(c.consider(printer: p, prefs: .default, now: start))
        p.state = "RUNNING"
        p.layer = 2
        XCTAssertNil(c.consider(printer: p, prefs: .default, now: start + 50))
        p.layer = 5
        p.remainingS = 180
        XCTAssertEqual(c.consider(printer: p, prefs: .default, now: start + 180)?.body, "About 3 minutes left.")
    }

    func testNozzlePaceSurvivesResumeBeforeTheNextPercent() {
        var pace = Pace(percent: 10, now: start)
        pace.printing(11, now: start)
        pace.printing(14, now: start + 300)
        pace.paused(now: start + 320)
        pace.printing(14, now: start + 920)
        XCTAssertEqual(pace.secondsPerPercent, 100)
        pace.printing(15, now: start + 1000)
        XCTAssertEqual(pace.secondsPerPercent, 100)
    }
}
