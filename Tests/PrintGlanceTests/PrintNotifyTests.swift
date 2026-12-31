import Foundation
import XCTest
@testable import PrintGlance

final class PrintNotifyTests: XCTestCase {
    func testNotifyIdentityAndOfflineInvariants() {
        var n = PrintNotify(prefs: .default)

        _ = n.observe(GlanceContent(result: .connecting))
        let idle = n.observe(row("IDLE", jobId: nil, job: nil))
        XCTAssertFalse(idle.requestPermission, "permission not requested at idle launch")
        XCTAssertNil(idle.alert)

        // A relaunch starts with no last state, so a printer already Finished is not a finish edge.
        var relaunch = PrintNotify(prefs: .default)
        _ = relaunch.observe(GlanceContent(result: .connecting))
        XCTAssertNil(relaunch.observe(row("FINISH", jobId: "task-1")).alert, "no notify on relaunch already FINISH")
        XCTAssertFalse(relaunch.observe(row("FINISH", jobId: "task-1")).requestPermission)

        let run = n.observe(row("RUNNING", jobId: "task-1"))
        XCTAssertTrue(run.requestPermission)
        XCTAssertNil(run.alert)
        XCTAssertFalse(n.observe(row("RUNNING", jobId: "task-1")).requestPermission)

        let done = n.observe(row("FINISH", jobId: "task-1"))
        XCTAssertEqual(done.alert?.kind, .finish)
        XCTAssertEqual(done.alert?.title, "X2D finished")
        XCTAssertEqual(done.alert?.subtitle, "Print in Parts")
        XCTAssertEqual(done.alert?.body, "Ready to take off the plate.")
        XCTAssertFalse(done.requestPermission)
        XCTAssertNil(n.observe(row("FINISH", jobId: "task-1")).alert, "a second Finished report is not a second finish")

        _ = n.observe(row("RUNNING", jobId: "task-2"))
        let second = n.observe(row("FINISH", jobId: "task-2", job: "Print in Parts"))
        XCTAssertEqual(second.alert?.kind, .finish, "second job with same display name still notifies if task_id changed")

        _ = n.observe(row("RUNNING", jobId: "task-3"))
        let down = n.observe(GlanceContent(result: .feedDown))
        XCTAssertNil(down.alert, "do not notify on feedDown")
        let offline = n.observe(row("OFFLINE", jobId: "task-3"))
        XCTAssertEqual(offline.alert?.kind, .offline)
        XCTAssertEqual(offline.alert?.title, "Lost connection to X2D")
        XCTAssertEqual(offline.alert?.body, "Print in Parts was at 16%. PrintGlance keeps trying.")
        XCTAssertNil(n.observe(row("OFFLINE", jobId: "task-3")).alert, "a second Offline report is not a second alert")

        var pauseOff = n
        pauseOff.prefs.pause = false
        _ = pauseOff.observe(row("RUNNING", jobId: "task-4"))
        XCTAssertNil(pauseOff.observe(row("PAUSE", jobId: "task-4")).alert, "pause off")
        _ = n.observe(row("RUNNING", jobId: "task-4"))
        XCTAssertEqual(n.observe(row("PAUSE", jobId: "task-4")).alert?.kind, .pause, "pause default on")

        _ = n.observe(row("RUNNING", jobId: "task-5"))
        let failed = n.observe(row("FAILED", jobId: "task-5"))
        XCTAssertEqual(failed.alert?.kind, .fail)
        XCTAssertEqual(failed.alert?.title, "X2D failed")
        XCTAssertEqual(failed.alert?.subtitle, "Print in Parts · 16%")
        XCTAssertEqual(failed.alert?.body, "The printer didn't say why.")

        let fromPrint = [
            "gcode_state": "RUNNING",
            "task_id": "t-mqtt",
            "subtask_id": "s-mqtt",
            "subtask_name": "Print in Parts",
        ] as [String: Any]
        XCTAssertEqual(
            BambuPrint.row(id: "x2d", name: "X2D", printObj: fromPrint, online: true).jobId,
            "t-mqtt"
        )
        XCTAssertEqual(
            BambuPrint.row(
                id: "x2d",
                name: "X2D",
                printObj: ["gcode_state": "RUNNING", "subtask_id": 99, "subtask_name": "Print in Parts"],
                online: true
            ).jobId,
            "99"
        )
        XCTAssertNil(
            BambuPrint.row(
                id: "x2d",
                name: "X2D",
                printObj: ["gcode_state": "FINISH", "subtask_name": "Print in Parts"],
                online: true
            ).jobId
        )
    }

    func testFleetFinishNotifiesUnfocusedPrinter() {
        var n = PrintNotify(prefs: .default)
        let aRun = Printer(id: "aaa", name: "A", state: "RUNNING", percent: 16, job: "Job A", jobId: "t-a")
        var b = Printer(id: "bbb", name: "B", state: "RUNNING", percent: 40, job: "Job B", jobId: "t-b")
        XCTAssertNil(n.observe(fleet(focus: "aaa", [aRun, b])).alert)
        b.state = "FINISH"
        let done = n.observe(fleet(focus: "aaa", [aRun, b]))
        XCTAssertEqual(done.alerts.map(\.kind), [.finish])
        XCTAssertEqual(done.alert?.serial, "bbb")
        XCTAssertEqual(done.alert?.title, "B finished")
        XCTAssertEqual(done.alert?.subtitle, "Job B")
        XCTAssertNil(
            n.observe(fleet(focus: "bbb", [aRun, b])).alert,
            "focus switch is not a second finish"
        )
    }

    func testFocusOntoAlreadyFinishedIsNotFinish() {
        var n = PrintNotify(prefs: .default)
        let aRun = Printer(id: "aaa", name: "A", state: "RUNNING", percent: 16, job: "Job A", jobId: "t-a")
        let bDone = Printer(id: "bbb", name: "B", state: "FINISH", percent: 100, job: "Job B", jobId: "t-b")
        XCTAssertNil(n.observe(fleet(focus: "aaa", [aRun])).alert)
        XCTAssertNil(n.observe(fleet(focus: "bbb", [aRun, bDone])).alert)
    }

    /// A paused printer that drops twice gets two notices, like a printing one.
    func testEachDropFromAPausedPrintIsALostConnection() {
        var n = PrintNotify(prefs: .default)
        _ = n.observe(row("RUNNING", jobId: "t1"))
        _ = n.observe(row("PAUSE", jobId: "t1"))
        XCTAssertEqual(n.observe(row("OFFLINE", jobId: "t1")).alert?.kind, .offline)
        _ = n.observe(row("PAUSE", jobId: "t1"))
        XCTAssertEqual(n.observe(row("OFFLINE", jobId: "t1")).alert?.kind, .offline)
    }

    func testForgottenPrinterStartsOver() {
        var n = PrintNotify(prefs: .default)
        _ = n.observe(row("RUNNING", jobId: "t1"))
        n.forget("x2d")
        XCTAssertNil(n.observe(row("OFFLINE", jobId: "t1")).alert, "a new connection's first row is not an edge")
    }

    func testConnectingDoesNotClearOffline() {
        var n = PrintNotify(prefs: .default)
        XCTAssertNil(n.observe(row("RUNNING", jobId: "t1")).alert)
        XCTAssertNil(n.observe(GlanceContent(result: .connecting)).alert)
        XCTAssertNil(n.observe(GlanceContent(result: .feedDown)).alert)
        XCTAssertEqual(n.observe(row("OFFLINE", jobId: "t1")).alert?.kind, .offline)
    }

    func testPauseDefaultsOnAndMigratesOnce() {
        XCTAssertTrue(PrintNotifyPrefs.default.pause)
        XCTAssertTrue(PrintNotifyPrefs.load(scratchDefaults()).pause, "fresh install")

        let d = scratchDefaults()
        PrintNotifyPrefs(finish: true, fail: true, pause: false, offline: true, comingOff: true, quietHours: false).save(d)
        XCTAssertTrue(PrintNotifyPrefs.load(d).pause, "existing install gets pause on once")

        var prefs = PrintNotifyPrefs.load(d)
        prefs.pause = false
        prefs.save(d)
        XCTAssertFalse(PrintNotifyPrefs.load(d).pause, "turning it off after the migration sticks")
    }

    func testLostConnectionBodyWithoutJobOrPercent() {
        var n = PrintNotify(prefs: .default)
        _ = n.observe(row("RUNNING", jobId: "t1", job: nil))
        XCTAssertEqual(n.observe(row("OFFLINE", jobId: "t1", job: nil)).alert?.body, "X2D was at 16%. PrintGlance keeps trying.")

        var bare = PrintNotify(prefs: .default)
        let running = Printer(id: "x2d", name: "X2D", state: "RUNNING", percent: nil, job: "Benchy", jobId: "t1")
        var offline = running
        offline.state = "OFFLINE"
        _ = bare.observe(GlanceContent(result: .doc(PrintDoc(v: 1, updatedAt: nil, focusId: "x2d", printers: [running]))))
        let alert = bare.observe(GlanceContent(result: .doc(PrintDoc(v: 1, updatedAt: nil, focusId: "x2d", printers: [offline])))).alert
        XCTAssertEqual(alert?.body, "PrintGlance keeps trying.")
    }

    func testLostConnectionSkippedWhenThisMacCausedIt() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        XCTAssertTrue(PrintNotify.offlineAlertAllowed(macOnline: true, networkChangedAt: nil, now: now))
        XCTAssertFalse(PrintNotify.offlineAlertAllowed(macOnline: false, networkChangedAt: nil, now: now), "no network on this Mac")
        XCTAssertFalse(
            PrintNotify.offlineAlertAllowed(macOnline: true, networkChangedAt: now - 119, now: now),
            "network changed under 2 minutes ago"
        )
        XCTAssertTrue(PrintNotify.offlineAlertAllowed(macOnline: true, networkChangedAt: now - 120, now: now))
        XCTAssertFalse(PrintNotify.offlineAlertAllowed(macOnline: false, networkChangedAt: now - 3600, now: now))
    }

    func testLowFilamentPrefDefaultsOnAndSaves() {
        XCTAssertTrue(PrintNotifyPrefs.default.lowFilament)
        let d = scratchDefaults()

        XCTAssertTrue(PrintNotifyPrefs.load(d).lowFilament, "fresh install")
        var prefs = PrintNotifyPrefs.load(d)
        prefs.lowFilament = false
        prefs.save(d)
        XCTAssertEqual(d.object(forKey: "pg.notify.lowFilament") as? Bool, false)
        XCTAssertFalse(PrintNotifyPrefs.load(d).lowFilament)
        XCTAssertTrue(PrintNotifyPrefs.load(d).finish, "other prefs untouched")
    }

    func testPauseNamesThePrinterThenTheJobThenWhy() {
        var n = PrintNotify(prefs: .default)
        _ = n.observe(row("RUNNING", jobId: "t1"))
        var paused = Printer(id: "x2d", name: "X2D", state: "PAUSE", percent: 16, job: "Print in Parts", jobId: "t1")
        paused.printError = "0700-8002"
        let out = n.observe(GlanceContent(result: .doc(PrintDoc(v: 1, updatedAt: nil, focusId: "x2d", printers: [paused]))))
        XCTAssertEqual(out.alert?.kind, .pause)
        XCTAssertEqual(out.alert?.title, "X2D paused")
        XCTAssertEqual(out.alert?.subtitle, "Print in Parts · 16%")
        XCTAssertEqual(out.alert?.body, "The filament cutter is stuck.")
    }

    /// The code the body explains goes with the alert, for its Look Up button. Finished and lost connection have none.
    func testPausedAndFailedAlertsCarryTheirCode() {
        var n = PrintNotify(prefs: .default)
        _ = n.observe(row("RUNNING", jobId: "t1"))
        var paused = Printer(id: "x2d", name: "X2D", state: "PAUSE", percent: 16, job: "Print in Parts", jobId: "t1")
        paused.hmsCode = "0503-0000-0003-0027"
        paused.printError = "0500-8062"
        XCTAssertEqual(n.observe(fleet(focus: "x2d", [paused])).alert?.code, "0500-8062", "the one with a reason")
        _ = n.observe(row("RUNNING", jobId: "t1"))
        XCTAssertNil(n.observe(row("PAUSE", jobId: "t2")).alert?.code, "no code, no button")
        _ = n.observe(row("RUNNING", jobId: "t3"))
        var failed = Printer(id: "x2d", name: "X2D", state: "FAILED", percent: 16, job: "Print in Parts", jobId: "t3")
        failed.printError = "0300-806E"
        XCTAssertEqual(n.observe(fleet(focus: "x2d", [failed])).alert?.code, "0300-806E")
        _ = n.observe(row("RUNNING", jobId: "t4"))
        let finish = n.observe(row("FINISH", jobId: "t4")).alert
        XCTAssertEqual(finish?.kind, .finish)
        XCTAssertNil(finish?.code)
    }

    func testPauseBeforeTheFirstLayerLeavesOutZeroPercent() {
        var n = PrintNotify(prefs: .default)
        _ = n.observe(row("PREPARE", jobId: "t1"))
        var paused = Printer(id: "x2d", name: "X2D", state: "PAUSE", percent: 0, job: "plate_8", jobId: "t1")
        paused.printError = "0500-8062"
        let out = n.observe(GlanceContent(result: .doc(PrintDoc(v: 1, updatedAt: nil, focusId: "x2d", printers: [paused]))))
        XCTAssertEqual(out.alert?.subtitle, "plate_8")
        XCTAssertEqual(out.alert?.body, "The build plate is missing or out of place.")
    }

    func testAPrinterWithNoNameIsPrinterInEveryNotice() {
        var n = PrintNotify(prefs: .default)
        var running = Printer(id: "x2d", name: "", state: "RUNNING", percent: 16, job: "Benchy", jobId: "t1")
        _ = n.observe(fleet(focus: "x2d", [running]))
        running.state = "PAUSE"
        XCTAssertEqual(n.observe(fleet(focus: "x2d", [running])).alert?.title, "Printer paused")
        XCTAssertEqual(GlanceContent.noticeName(running), "Printer")
        running.name = "X2D"
        XCTAssertEqual(GlanceContent.noticeName(running), "X2D")
    }

    func testACanceledPrintSendsNoFailedNotice() {
        var n = PrintNotify(prefs: .default)
        func doc(_ p: Printer) -> GlanceContent { fleet(focus: "x2d", [p]) }
        _ = n.observe(row("RUNNING", jobId: "t1"))
        var canceled = Printer(id: "x2d", name: "X2D", state: "FAILED", percent: 16, job: "Print in Parts", jobId: "t1")
        canceled.printError = "0300-400C"
        let out = n.observe(doc(canceled))
        XCTAssertNil(out.alert)
        XCTAssertEqual(out.clears, ["pg.offline.x2d"], "clearing is unchanged")

        _ = n.observe(row("RUNNING", jobId: "t2"))
        var failed = canceled
        failed.jobId = "t2"
        failed.printError = "0300-806E"
        XCTAssertEqual(n.observe(doc(failed)).alert?.title, "X2D failed", "a real failure still tells you")

        _ = n.observe(row("RUNNING", jobId: "t3"))
        var paused = canceled
        paused.state = "PAUSE"
        paused.jobId = "t3"
        paused.printError = "0300-8001"
        let pause = n.observe(doc(paused)).alert
        XCTAssertEqual(pause?.title, "X2D paused", "a pause made on the printer still tells you")
        XCTAssertEqual(pause?.body, "The print was paused on the printer or in an app.")
    }

    func testAlertsThatAreNoLongerTrueAreCleared() {
        var n = PrintNotify(prefs: .default)
        XCTAssertEqual(
            n.observe(row("PAUSE", jobId: "t1")).clears,
            ["pg.offline.x2d"],
            "first report after launch: the printer is back, still paused"
        )
        XCTAssertEqual(n.observe(row("PAUSE", jobId: "t1")).clears, [], "only on a change")
        XCTAssertEqual(
            n.observe(row("RUNNING", jobId: "t1")).clears,
            ["pg.finish.x2d", "pg.pause.x2d", "pg.fail.x2d", "pg.offline.x2d"],
            "resumed"
        )
        XCTAssertEqual(n.observe(row("FAILED", jobId: "t1")).clears, ["pg.offline.x2d"], "the failure stays")
        XCTAssertEqual(n.observe(row("OFFLINE", jobId: "t1")).clears, [])
        XCTAssertEqual(n.observe(GlanceContent(result: .feedDown)).clears, [])
        XCTAssertEqual(
            n.observe(row("PREPARE", jobId: "t2")).clears,
            ["pg.finish.x2d", "pg.pause.x2d", "pg.fail.x2d", "pg.offline.x2d"],
            "a new print"
        )
    }

    func testClickedNotificationPicksThePrinterOnce() {
        var pending = PendingSelection()
        XCTAssertNil(pending.take(), "no click: the menu bar's printer")
        pending.serial = "x2d"
        XCTAssertEqual(pending.take(), "x2d")
        XCTAssertNil(pending.take(), "the next open is back to the menu bar's printer")
        pending.serial = "p1s"
        pending.serial = "x2d"
        XCTAssertEqual(pending.take(), "x2d", "the last click wins")
        XCTAssertNil(pending.take())
    }

    /// The same pause seen again after a lost connection is not a second pause.
    func testAPauseSeenAgainAfterALostConnectionIsTheSamePause() {
        var n = PrintNotify(prefs: .default)
        _ = n.observe(row("RUNNING", jobId: "t1"))
        XCTAssertEqual(n.observe(row("PAUSE", jobId: "t1")).alert?.kind, .pause)
        _ = n.observe(row("OFFLINE", jobId: "t1"))
        let back = n.observe(row("PAUSE", jobId: "t1"))
        XCTAssertEqual(back.alerts, [])
        XCTAssertEqual(back.clears, ["pg.offline.x2d"])
    }

    /// A relaunch has no last state: a printer first seen Offline, then Finished, Failed, or Paused, is no edge.
    func testTheFirstReportsAfterLaunchAreStillNoEdges() {
        for state in ["FINISH", "FAILED", "PAUSE"] {
            var n = PrintNotify(prefs: .default)
            XCTAssertNil(n.observe(row("OFFLINE", jobId: "t1")).alert, "not reached yet: \(state)")
            let first = n.observe(row(state, jobId: "t1"))
            XCTAssertEqual(first.alerts, [], state)
            XCTAssertEqual(first.clears, ["pg.offline.x2d"], "last session's lost connection goes: \(state)")
        }
    }

    private func row(_ state: String, jobId: String?, job: String? = "Print in Parts") -> GlanceContent {
        let printer = Printer(id: "x2d", name: "X2D", state: state, percent: 16, job: job, jobId: jobId)
        return GlanceContent(result: .doc(PrintDoc(v: 1, updatedAt: nil, focusId: "x2d", printers: [printer])))
    }

    private func fleet(focus: String, _ printers: [Printer]) -> GlanceContent {
        GlanceContent(result: .doc(PrintDoc(v: 1, updatedAt: nil, focusId: focus, printers: printers)))
    }
}
