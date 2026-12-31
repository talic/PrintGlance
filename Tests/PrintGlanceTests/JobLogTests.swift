import Foundation
import XCTest
@testable import PrintGlance

final class JobLogTests: XCTestCase {
    func testOpenOnRunningCloseLiveFinish() {
        var log = JobLog()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        log.observe(printers: [row("RUNNING", jobId: "t1")], now: t0)
        XCTAssertEqual(log.rows.count, 1)
        XCTAssertTrue(log.rows[0].isOpen)
        XCTAssertEqual(log.rows[0].startAt, t0)
        XCTAssertEqual(log.rows[0].job, "Print in Parts")

        let t1 = t0.addingTimeInterval(3600)
        log.observe(printers: [row("FINISH", jobId: "t1")], now: t1)
        XCTAssertFalse(log.rows[0].isOpen)
        XCTAssertEqual(log.rows[0].outcome, JobLog.outcomeOK)
        XCTAssertEqual(log.rows[0].endedAt, t1)
        XCTAssertEqual(
            log.occupancyEndedAt(serial: "x2d", state: "FINISH", jobId: "t1"),
            t1
        )
        XCTAssertEqual(log.occupancyStartedAt(serial: "x2d", state: "FINISH", jobId: "t1"), t0, "for \"Took 1h 00m\"")
        XCTAssertNil(log.occupancyStartedAt(serial: "x2d", state: "IDLE", jobId: "t1"))
    }

    func testPrepareThenRunningSameJob() {
        var log = JobLog()
        log.observe(printers: [row("PREPARE", jobId: nil)], now: Date())
        log.observe(printers: [row("RUNNING", jobId: "t1")], now: Date())
        XCTAssertEqual(log.rows.count, 1)
        XCTAssertEqual(log.rows[0].jobId, "t1")
        XCTAssertTrue(log.rows[0].isOpen)
    }

    func testPauseThenFinishIsLive() {
        var log = JobLog()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        log.observe(printers: [row("RUNNING", jobId: "t1")], now: t0)
        log.observe(printers: [row("PAUSE", jobId: "t1")], now: t0.addingTimeInterval(10))
        let t1 = t0.addingTimeInterval(100)
        log.observe(printers: [row("FINISH", jobId: "t1")], now: t1)
        XCTAssertEqual(log.rows[0].endedAt, t1)
    }

    func testFailedClosesFail() {
        var log = JobLog()
        log.observe(printers: [row("RUNNING", jobId: "t1")], now: Date())
        log.observe(printers: [row("FAILED", jobId: "t1")], now: Date())
        XCTAssertEqual(log.rows[0].outcome, JobLog.outcomeFail)
        XCTAssertNil(log.occupancyEndedAt(serial: "x2d", state: "FAILED", jobId: "t1"))
    }

    func testRelaunchAlreadyFinishWithOpenRowClosesNilEndedAt() {
        var log = JobLog()
        log.rows = [
            JobLogRow(
                serial: "x2d",
                name: "X2D",
                jobId: "t1",
                job: "Print in Parts",
                filament: "PLA",
                startAt: Date(timeIntervalSince1970: 1_700_000_000),
                endedAt: nil,
                outcome: nil
            ),
        ]
        log.observe(printers: [row("FINISH", jobId: "t1")], now: Date())
        XCTAssertEqual(log.rows[0].outcome, JobLog.outcomeOK)
        XCTAssertNil(log.rows[0].endedAt)
        XCTAssertNil(log.occupancyEndedAt(serial: "x2d", state: "FINISH", jobId: "t1"))
        XCTAssertNil(log.occupancyStartedAt(serial: "x2d", state: "FINISH", jobId: "t1"), "no duration without the end")
    }

    func testRelaunchAlreadyIdleWithOpenRowClosesNilEndedAt() {
        var log = JobLog()
        log.rows = [
            JobLogRow(
                serial: "x2d",
                name: "X2D",
                jobId: "t1",
                job: "Print in Parts",
                filament: nil,
                startAt: Date(),
                endedAt: nil,
                outcome: nil
            ),
        ]
        log.observe(printers: [row("IDLE", jobId: "t1", job: nil)], now: Date())
        XCTAssertEqual(log.rows[0].outcome, JobLog.outcomeOK)
        XCTAssertNil(log.rows[0].endedAt)
        XCTAssertNil(log.occupancyEndedAt(serial: "x2d", state: "IDLE", jobId: "t1"))
    }

    func testRelaunchFinishUsesPersistedEndedAt() {
        let ended = Date(timeIntervalSince1970: 1_700_000_100)
        var log = JobLog()
        log.rows = [
            JobLogRow(
                serial: "x2d",
                name: "X2D",
                jobId: "t1",
                job: "Print in Parts",
                filament: "PLA",
                startAt: Date(timeIntervalSince1970: 1_700_000_000),
                endedAt: ended,
                outcome: JobLog.outcomeOK
            ),
        ]
        log.observe(printers: [row("FINISH", jobId: "t1")], now: Date())
        XCTAssertEqual(log.rows.count, 1)
        XCTAssertEqual(
            log.occupancyEndedAt(serial: "x2d", state: "FINISH", jobId: "t1"),
            ended
        )
    }

    func testCap50DropsOldestClosed() {
        var log = JobLog()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<50 {
            let id = "t\(i)"
            log.observe(printers: [row("RUNNING", jobId: id)], now: t0.addingTimeInterval(Double(i)))
            log.observe(
                printers: [row("FINISH", jobId: id)],
                now: t0.addingTimeInterval(Double(i) + 0.5)
            )
        }
        XCTAssertEqual(log.rows.count, 50)
        log.observe(printers: [row("RUNNING", jobId: "t-new")], now: t0.addingTimeInterval(100))
        log.observe(printers: [row("FINISH", jobId: "t-new")], now: t0.addingTimeInterval(101))
        XCTAssertEqual(log.rows.count, 50)
        XCTAssertEqual(log.rows.first?.jobId, "t-new")
        XCTAssertFalse(log.rows.contains { $0.jobId == "t0" })
    }

    func testAPrintFirstSeenPartWayHasNoDuration() {
        var log = JobLog()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        log.observe(printers: [row("RUNNING", jobId: "t1", percent: 60)], now: t0)
        XCTAssertEqual(log.rows[0].sawStart, false, "the Mac woke or PrintGlance opened mid-print")
        let t1 = t0.addingTimeInterval(3600)
        log.observe(printers: [row("FINISH", jobId: "t1", percent: 100)], now: t1)
        XCTAssertEqual(log.rows[0].endedAt, t1, "the end was seen, so 40m ago still works")
        XCTAssertNil(log.rows[0].duration, "1h would be short of a print that ran before PrintGlance saw it")
        XCTAssertNil(log.rows[0].seenStartAt, "t0 is only when PrintGlance noticed it")
        XCTAssertNil(log.occupancyStartedAt(serial: "x2d", state: "FINISH", jobId: "t1"), "no Took line on the card")
        XCTAssertFalse(GlanceContent.historyCaption(log.rows[0], showPrinter: false, now: t1).contains("1h"))
        XCTAssertTrue(log.csv().contains(",,X2D,"), "an empty duration_min")

        var starting = JobLog()
        starting.observe(printers: [row("PREPARE", jobId: "t2", percent: 0)], now: t0)
        XCTAssertEqual(starting.rows[0].sawStart, true)
        XCTAssertEqual(starting.rows[0].seenStartAt, t0)
    }

    func testOlderRowsKeepTheirDuration() throws {
        let json = #"{"serial":"x2d","name":"X2D","jobId":"t1","startAt":0,"endedAt":3600,"outcome":"ok"}"#
        let old = try JSONDecoder().decode(JobLogRow.self, from: Data(json.utf8))
        XCTAssertNil(old.sawStart)
        XCTAssertEqual(old.duration, 3600)
        XCTAssertEqual(old.seenStartAt, old.startAt)
    }

    func testCsvHasDurationMinutes() {
        var log = JobLog()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        log.observe(printers: [row("RUNNING", jobId: "t1")], now: t0)
        log.observe(printers: [row("FINISH", jobId: "t1")], now: t0.addingTimeInterval(1800))
        let csv = log.csv()
        XCTAssertTrue(csv.contains("started,ended,duration_min,printer,job,filament,outcome"))
        XCTAssertTrue(csv.contains("30"))
        XCTAssertTrue(csv.contains("ok"))
    }

    func testCsvSaysCanceledForACanceledPrint() {
        var log = JobLog()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var failed = row("FAILED", jobId: "t1")
        failed.printError = "0300-806E"
        var canceled = row("FAILED", jobId: "t2")
        canceled.printError = "0300-400C"
        log.observe(printers: [row("RUNNING", jobId: "t1")], now: t0)
        log.observe(printers: [failed], now: t0 + 60)
        log.observe(printers: [row("RUNNING", jobId: "t2")], now: t0 + 120)
        log.observe(printers: [canceled], now: t0 + 180)
        XCTAssertEqual(log.rows.map(\.outcome), [JobLog.outcomeFail, JobLog.outcomeFail], "jobs.json keeps fail")
        let outcomes = log.csv().split(separator: "\n").dropFirst().map { $0.split(separator: ",").last.map(String.init) }
        XCTAssertEqual(outcomes, ["canceled", "fail"])
    }

    func testOccupancyClockAdvancesWithoutStateChange() {
        let ended = Date(timeIntervalSince1970: 1_700_000_000)
        var printer = Printer(id: "x2d", name: "X2D", state: "FINISH")
        printer.jobId = "t1"
        let later = ended.addingTimeInterval(40 * 60)
        let strip0 = GlanceContent.strip(row: printer, occupancyEndedAt: ended, now: ended)
        let strip1 = GlanceContent.strip(row: printer, occupancyEndedAt: ended, now: later)
        XCTAssertEqual(strip0.title, "0m ago")
        XCTAssertEqual(strip1.title, "40m ago")
        XCTAssertEqual(strip0.systemImage, "checkmark")
        XCTAssertEqual(
            GlanceContent.hero(printer, occupancyEndedAt: ended, now: later),
            "40m ago"
        )
        XCTAssertNil(GlanceContent.hero(printer))
        XCTAssertEqual(GlanceContent.strip(row: printer).title, "")
    }

    func testHistoryCaption() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let gb = Locale(identifier: "en_GB")
        // Saturday 2026-08-22 10:00 GMT; the print started 14:02 the day before.
        let now = Date(timeIntervalSince1970: 1_787_392_800)
        let start = Date(timeIntervalSince1970: 1_787_320_920)
        var row = JobLogRow(
            serial: "x2d", name: "X2D", jobId: "t1", job: "Benchy", filament: nil,
            startAt: start, endedAt: start + 283 * 60, outcome: JobLog.outcomeOK
        )
        func caption(_ many: Bool = false) -> String {
            GlanceContent.historyCaption(row, showPrinter: many, now: now, calendar: cal, locale: gb)
        }
        XCTAssertEqual(caption(), "14:02 yesterday · 4h 43m · Finished")
        XCTAssertEqual(caption(true), "X2D · 14:02 yesterday · 4h 43m · Finished")
        let parts = GlanceContent.historyCaptionParts(row, showPrinter: true, now: now, calendar: cal, locale: gb)
        XCTAssertEqual(parts.lead, "X2D · 14:02 yesterday · 4h 43m · ")
        XCTAssertEqual(parts.outcome, "Finished")
        XCTAssertEqual(GlanceContent.historyTitle(row), "Benchy")

        row.job = nil
        XCTAssertEqual(GlanceContent.historyTitle(row), "X2D")
        XCTAssertEqual(caption(true), "14:02 yesterday · 4h 43m · Finished", "the title already names the printer")
        row.job = ""
        XCTAssertEqual(caption(true), "14:02 yesterday · 4h 43m · Finished")
        row.job = "Benchy"

        row.outcome = JobLog.outcomeFail
        XCTAssertEqual(caption(), "14:02 yesterday · 4h 43m · Failed")
        XCTAssertTrue(GlanceContent.historyFailed(row))
        row.failCode = "0300-400C"
        XCTAssertEqual(caption(), "14:02 yesterday · 4h 43m · Canceled")
        XCTAssertFalse(GlanceContent.historyFailed(row), "only a real failure is red")
        XCTAssertTrue(GlanceContent.isCanceled(row))
        row.failCode = "0300-806E"
        XCTAssertEqual(GlanceContent.historyOutcome(row), "Failed")
        row.failCode = nil
        row.endedAt = nil
        XCTAssertEqual(caption(), "14:02 yesterday · Failed", "no duration when the end wasn't seen")
        row.outcome = nil
        XCTAssertEqual(caption(), "14:02 yesterday · Printing")
        row.startAt = now - 10 * 86_400
        XCTAssertEqual(caption(), "12 Aug · Printing")
    }

    func testRoundTripFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jobs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var log = JobLog()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        log.observe(printers: [row("RUNNING", jobId: "t1")], now: t0)
        log.observe(printers: [row("FINISH", jobId: "t1")], now: t0.addingTimeInterval(60))
        try log.save(to: url)
        let loaded = JobLog.load(from: url)
        XCTAssertEqual(loaded.rows.count, 1)
        XCTAssertEqual(loaded.rows[0].jobId, "t1")
        XCTAssertEqual(loaded.rows[0].outcome, JobLog.outcomeOK)
        XCTAssertEqual(loaded.rows[0].endedAt, t0.addingTimeInterval(60))
    }

    func testClearForgetsEndedPrintsAndKeepsTheOneRunning() {
        var log = JobLog()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        log.observe(printers: [row("RUNNING", jobId: "t1")], now: t0)
        log.observe(printers: [row("FAILED", jobId: "t1")], now: t0 + 60)
        log.observe(printers: [row("RUNNING", jobId: "t2")], now: t0 + 120)
        log.observe(printers: [row("FINISH", jobId: "t2")], now: t0 + 180)
        var other = row("RUNNING", jobId: "p9")
        other.id = "p1s"
        log.observe(printers: [other], now: t0 + 200)
        XCTAssertEqual(log.rows.count, 3)

        log.clearEnded()
        XCTAssertEqual(log.rows.map(\.jobId), ["p9"])
        XCTAssertNil(log.occupancyEndedAt(serial: "x2d", state: "FINISH", jobId: "t2"), "no \"40m ago\" left to show")

        other.state = "FINISH"
        log.observe(printers: [other], now: t0 + 900)
        XCTAssertEqual(log.rows.first?.startAt, t0 + 200, "the running print keeps its real start")
        XCTAssertEqual(log.rows.first?.endedAt, t0 + 900)
    }

    func testHistoryKeepsEachPauseAndWhyThePrintFailed() {
        var log = JobLog()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        log.observe(printers: [row("PREPARE", jobId: "t1")], now: t0)
        var plate = row("PAUSE", jobId: "t1")
        plate.hmsCode = "0503-0000-0003-0027"
        plate.printError = "0500-8062"
        log.observe(printers: [plate], now: t0 + 60)
        log.observe(printers: [plate], now: t0 + 70)
        XCTAssertEqual(log.rows[0].pauses, ["0500-8062"], "one pause, by the code we can explain")

        log.observe(printers: [row("RUNNING", jobId: "t1")], now: t0 + 120)
        log.observe(printers: [row("PAUSE", jobId: "t1")], now: t0 + 180)
        XCTAssertEqual(log.rows[0].pauses, ["0500-8062", ""])

        var relaunched = JobLog(rows: log.rows)
        relaunched.observe(printers: [row("PAUSE", jobId: "t1")], now: t0 + 240)
        XCTAssertEqual(relaunched.rows[0].pauses?.count, 2, "a relaunch mid-pause doesn't count it again")

        log.observe(printers: [row("RUNNING", jobId: "t1")], now: t0 + 300)
        var canceled = row("FAILED", jobId: "t1")
        canceled.printError = "0300-400C"
        log.observe(printers: [canceled], now: t0 + 360)
        XCTAssertEqual(log.rows[0].failCode, "0300-400C")
        XCTAssertEqual(log.rows.count, 1)

        log.observe(printers: [row("RUNNING", jobId: "t2")], now: t0 + 400)
        var door = row("FAILED", jobId: "t2")
        door.hmsCode = "0300-9600-0001-0001"
        door.printError = "0300-400C"
        log.observe(printers: [door], now: t0 + 460)
        XCTAssertEqual(log.rows[0].failCode, "0300-400C", "a cancel stays a cancel beside an HMS code we can explain")
    }

    func testOlderHistoryFilesStillLoad() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jobs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let old = #"{"rows":[{"serial":"x2d","name":"X2D","jobId":"t1","startAt":"2026-11-01T10:00:00Z","outcome":"ok"}]}"#
        try Data(old.utf8).write(to: url)
        let loaded = JobLog.load(from: url)
        XCTAssertEqual(loaded.rows.count, 1)
        XCTAssertNil(loaded.rows[0].pauses)
        XCTAssertNil(loaded.rows[0].failCode)
    }

    func testOneBadRowKeepsTheOtherPrintsAndTheOriginalBytes() throws {
        let url = scratchDirectory().appendingPathComponent("jobs.json")
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "jobs-one-bad-row", withExtension: "json", subdirectory: "Fixtures"))
        let original = try Data(contentsOf: fixture)
        try original.write(to: url)

        var log = JobLog.load(from: url)
        XCTAssertEqual(log.rows.map(\.jobId), ["t3", "t1"])
        XCTAssertEqual(log.rows.first?.pauses, ["0500-8062"])
        XCTAssertEqual(log.rows.first?.isOpen, true)
        XCTAssertEqual(log.rows.last?.duration, 90 * 60)
        XCTAssertEqual(log.loadProblem?.logLine, "jobs.json: skipped 1 unreadable print")
        XCTAssertEqual(try Data(contentsOf: url), original, "launch leaves the original in place")

        let backup = try XCTUnwrap(log.save(to: url))
        XCTAssertEqual(backup.lastPathComponent, "jobs.json.bad")
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertNil(try log.save(to: url), "back up only on the first replacement")
        let again = JobLog.load(from: url)
        XCTAssertEqual(again.rows, log.rows)
        XCTAssertNil(again.loadProblem)
    }

    func testNoUsableHistoryStillPreservesTheFileAndAnyEarlierBackup() throws {
        for json in [#"{"rows":[{"name":"cut"#, #"{"rows":[null,42,{"jobId":"bad"}]}"#, #"{"other":[]}"#] {
            let url = scratchDirectory().appendingPathComponent("jobs.json")
            let earlier = url.appendingPathExtension("bad")
            let original = Data(json.utf8)
            try Data("earlier".utf8).write(to: earlier)
            try original.write(to: url)

            var log = JobLog.load(from: url)
            XCTAssertTrue(log.rows.isEmpty)
            XCTAssertNotNil(log.loadProblem)
            XCTAssertEqual(try Data(contentsOf: url), original)
            log.observe(printers: [row("RUNNING", jobId: "new")], now: Date(timeIntervalSince1970: 1_700_000_000))
            let backup = try XCTUnwrap(log.save(to: url))
            XCTAssertEqual(backup.lastPathComponent, "jobs.json.bad2")
            XCTAssertEqual(try Data(contentsOf: backup), original)
            XCTAssertEqual(try String(contentsOf: earlier, encoding: .utf8), "earlier")
            XCTAssertEqual(JobLog.load(from: url).rows, log.rows)
        }
    }

    func testARepairNeverOverwritesARestoredHistory() throws {
        let url = scratchDirectory().appendingPathComponent("jobs.json")
        try Data("truncated".utf8).write(to: url)
        var log = JobLog.load(from: url)
        let restored = Data(#"{"rows":[{"serial":"s","jobId":"t","name":"P","startAt":"2026-12-01T10:00:00Z"}]}"#.utf8)
        try restored.write(to: url)
        XCTAssertThrowsError(try log.save(to: url))
        XCTAssertEqual(try Data(contentsOf: url), restored)
        XCTAssertEqual(JobLog.load(from: url).rows.map(\.jobId), ["t"])
    }

    func testMissingAndClearedHistoryNeedNoRecovery() throws {
        let url = scratchDirectory().appendingPathComponent("jobs.json")
        var log = JobLog.load(from: url)
        XCTAssertNil(log.loadProblem)
        XCTAssertNil(try log.save(to: url))
        XCTAssertNil(JobLog.load(from: url).loadProblem)
    }

    func testHistoryNotesSayWhyItFailedAndHowOftenItPaused() {
        var row = JobLogRow(
            serial: "x2d", name: "X2D", jobId: "t1", job: "Benchy", filament: nil,
            startAt: Date(timeIntervalSince1970: 0), endedAt: nil, outcome: JobLog.outcomeOK
        )
        XCTAssertEqual(GlanceContent.historyNotes(row), [])
        row.pauses = [""]
        XCTAssertEqual(GlanceContent.historyNotes(row), ["Paused once."])
        row.pauses = ["0500-8062"]
        XCTAssertEqual(GlanceContent.historyNotes(row), ["Paused: The build plate is missing or out of place."])
        row.pauses = ["0500-8062", "0503-0000-0003-0027"]
        XCTAssertEqual(GlanceContent.historyNotes(row), ["Paused twice. Last: Error 0503-0000-0003-0027"])
        row.pauses = ["0500-8062", "", ""]
        XCTAssertEqual(GlanceContent.historyNotes(row), ["Paused 3 times."], "the last pause gave no code")

        row.outcome = JobLog.outcomeFail
        row.failCode = "0300-806E"
        XCTAssertEqual(GlanceContent.historyNotes(row), ["The nozzle overheated. Turn the printer off and have it checked.", "Paused 3 times."])
        row.failCode = "0300-400C"
        XCTAssertEqual(GlanceContent.historyNotes(row), ["Paused 3 times."], "the caption already says Canceled")
        row.pauses = nil
        row.failCode = nil
        XCTAssertEqual(GlanceContent.historyNotes(row), [], "the caption already says Failed")
    }

    func testClearHistoryMessage() {
        XCTAssertEqual(GlanceContent.clearHistoryMessage(cleared: 12, running: 0),
                       "PrintGlance forgets the 12 prints saved on this Mac. You can't undo this.")
        XCTAssertEqual(GlanceContent.clearHistoryMessage(cleared: 1, running: 1),
                       "PrintGlance forgets the print saved on this Mac. You can't undo this. The print in progress stays.")
        XCTAssertTrue(GlanceContent.clearHistoryMessage(cleared: 3, running: 2).hasSuffix(" The prints in progress stay."))
    }

    /// The printer paused while PrintGlance couldn't reach it: the pause still happened while printing.
    func testAPauseSeenAfterAReconnectCountsOnce() {
        var log = JobLog()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        for (i, state) in ["RUNNING", "OFFLINE", "PAUSE", "OFFLINE", "PAUSE"].enumerated() {
            log.observe(printers: [row(state, jobId: "t1")], now: t0.addingTimeInterval(Double(i) * 60))
        }
        XCTAssertEqual(log.rows.first?.pauses?.count, 1)
    }

    /// At 1% by default, so a row opened from it saw the print begin.
    private func row(_ state: String, jobId: String?, job: String? = "Print in Parts", percent: Int = 1) -> Printer {
        Printer(id: "x2d", name: "X2D", state: state, percent: percent, job: job, jobId: jobId)
    }
}
