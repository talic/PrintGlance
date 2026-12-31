import Foundation
import XCTest
@testable import PrintGlance

final class ComingOffTests: XCTestCase {
    func testScheduleAtRemainingMinus10m() {
        var c = ComingOff()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let action = c.consider(
            printer: printer("RUNNING", remainingS: 3600, jobId: "t1"),
            prefs: .default,
            now: now
        )
        XCTAssertEqual(action?.interval, 3000)
        XCTAssertEqual(action?.immediate, false)
        XCTAssertEqual(action?.title, "X2D finishing soon")
        XCTAssertEqual(action?.subtitle, "Print in Parts")
        XCTAssertEqual(action?.body, "About 10 minutes left.")
        XCTAssertEqual(c.phase["x2d|t1"], .scheduled)

        XCTAssertNil(
            c.consider(
                printer: printer("RUNNING", remainingS: 3580, jobId: "t1"),
                prefs: .default,
                now: now.addingTimeInterval(20)
            ),
            "second snapshot does not re-add"
        )
    }

    func testEachLeadTime() {
        for lead in PrintNotifyPrefs.comingOffLeads {
            var prefs = PrintNotifyPrefs.default
            prefs.comingOffLead = lead
            var c = ComingOff()
            let action = c.consider(printer: printer("RUNNING", remainingS: 3600, jobId: "t1"), prefs: prefs)
            XCTAssertEqual(action?.interval, TimeInterval(3600 - lead * 60), "\(lead)")
            XCTAssertEqual(action?.body, "About \(lead) minutes left.")
        }
        XCTAssertEqual(PrintNotifyPrefs.default.comingOffLead, 10)
    }

    func testChangingLeadTimeReschedulesOnce() {
        var c = ComingOff()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var prefs = PrintNotifyPrefs.default
        _ = c.consider(printer: printer("RUNNING", remainingS: 3600, jobId: "t1"), prefs: prefs, now: now)
        prefs.comingOffLead = 30
        let moved = c.consider(printer: printer("RUNNING", remainingS: 3590, jobId: "t1"), prefs: prefs, now: now + 10)
        XCTAssertEqual(moved?.interval, 1790)
        XCTAssertEqual(moved?.identifier, "pg.comingoff.x2d.t1", "same id replaces the pending notice")
        XCTAssertEqual(moved?.cancelIds, ["pg.comingoff.x2d.t1"])
        XCTAssertEqual(moved?.body, "About 30 minutes left.")
        XCTAssertNil(
            c.consider(printer: printer("RUNNING", remainingS: 3570, jobId: "t1"), prefs: prefs, now: now + 30),
            "rescheduled once"
        )

        prefs.comingOffLead = 5
        XCTAssertEqual(
            c.consider(printer: printer("RUNNING", remainingS: 3560, jobId: "t1"), prefs: prefs, now: now + 40)?.interval,
            3260
        )

        for a in PrintNotifyPrefs.comingOffLeads {
            for b in PrintNotifyPrefs.comingOffLeads where a != b {
                XCTAssertGreaterThan(abs(a - b) * 60, ComingOff.jumpS, "\(a) to \(b) moves the notice past a jump")
            }
        }
    }

    func testInsideLeadTimeSaysWhatIsLeft() {
        var prefs = PrintNotifyPrefs.default
        prefs.comingOffLead = 30
        var c = ComingOff()
        let late = c.consider(printer: printer("RUNNING", remainingS: 170, jobId: "t1"), prefs: prefs)
        XCTAssertEqual(late?.immediate, true)
        XCTAssertEqual(late?.body, "About 3 minutes left.")

        var d = ComingOff()
        XCTAssertEqual(
            d.consider(printer: printer("RUNNING", remainingS: 30, jobId: "t2"), prefs: prefs)?.body,
            "About 1 minute left."
        )

        var e = ComingOff()
        _ = e.consider(printer: printer("RUNNING", remainingS: 1500, jobId: "t3"), prefs: .default)
        let raised = e.consider(printer: printer("RUNNING", remainingS: 1490, jobId: "t3"), prefs: prefs)
        XCTAssertEqual(raised?.immediate, true, "a longer lead time than what's left fires now")
        XCTAssertEqual(raised?.body, "About 25 minutes left.")
        XCTAssertNil(e.consider(printer: printer("RUNNING", remainingS: 1480, jobId: "t3"), prefs: prefs))
    }

    func testLeadTimePrefLoadsAndSaves() {
        let d = scratchDefaults()

        XCTAssertEqual(PrintNotifyPrefs.load(d).comingOffLead, 10, "fresh install")
        var prefs = PrintNotifyPrefs.load(d)
        prefs.comingOffLead = 15
        prefs.save(d)
        XCTAssertEqual(d.object(forKey: "pg.notify.comingOffLead") as? Int, 15)
        XCTAssertEqual(PrintNotifyPrefs.load(d).comingOffLead, 15)
        d.set(7, forKey: "pg.notify.comingOffLead")
        XCTAssertEqual(PrintNotifyPrefs.load(d).comingOffLead, 10, "not a choice in the menu")
    }

    func testRemainingJumpReschedules() {
        var c = ComingOff()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        _ = c.consider(
            printer: printer("RUNNING", remainingS: 3600, jobId: "t1"),
            prefs: .default,
            now: now
        )
        let again = c.consider(
            printer: printer("RUNNING", remainingS: 1800, jobId: "t1"),
            prefs: .default,
            now: now
        )
        XCTAssertEqual(again?.interval, 1200)
    }

    /// The printer counts down in whole minutes as the clock runs, so the delay to the notice
    /// shrinks but its time doesn't move. Reports twice a minute from 60 minutes left to Finished.
    func testASteadyPrintIsScheduledOnce() {
        var c = ComingOff()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var actions: [ComingOffAction] = []
        for minute in 0..<60 {
            for second in [0, 30] {
                let report = printer("RUNNING", remainingS: (60 - minute) * 60, jobId: "t1")
                let now = start.addingTimeInterval(TimeInterval(minute * 60 + second))
                if let action = c.consider(printer: report, prefs: .default, now: now) {
                    actions.append(action)
                }
            }
        }
        if let done = c.consider(printer: printer("FINISH", remainingS: 0, jobId: "t1"), prefs: .default, now: start + 3600) {
            actions.append(done)
        }
        XCTAssertEqual(actions.map(\.interval), [3000], "one schedule, and nothing again when it fires")
        XCTAssertEqual(actions.first?.body, "About 10 minutes left.")
        XCTAssertEqual(c.phase["x2d|t1"], .ended)
    }

    /// Time left grows by 5 minutes halfway: the notice moves once. A 2-minute wobble doesn't move it.
    func testTimeLeftJumpingReschedulesOnce() {
        var c = ComingOff()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func report(minute: Int, minutesLeft: Int) -> ComingOffAction? {
            c.consider(
                printer: printer("RUNNING", remainingS: minutesLeft * 60, jobId: "t1"),
                prefs: .default,
                now: start.addingTimeInterval(TimeInterval(minute * 60))
            )
        }
        XCTAssertEqual(report(minute: 0, minutesLeft: 60)?.interval, 3000)
        for minute in 1...20 {
            XCTAssertNil(report(minute: minute, minutesLeft: 60 - minute), "minute \(minute)")
        }
        let moved = report(minute: 21, minutesLeft: 44)
        XCTAssertEqual(moved?.interval, 34 * 60, "39 minutes left plus 5")
        XCTAssertEqual(moved?.cancelIds, ["pg.comingoff.x2d.t1"], "replaces the pending notice")
        for minute in 22...30 {
            XCTAssertNil(report(minute: minute, minutesLeft: 65 - minute), "minute \(minute)")
        }
        XCTAssertNil(report(minute: 31, minutesLeft: 36), "2 minutes longer is not a jump")
        XCTAssertNil(report(minute: 32, minutesLeft: 33), "nor 2 minutes shorter")
    }

    /// Time left drops into the lead time well before the notice was due: it comes at once.
    func testTimeLeftDroppingIntoTheLeadTimeFiresNow() {
        var c = ComingOff()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        _ = c.consider(printer: printer("RUNNING", remainingS: 3600, jobId: "t1"), prefs: .default, now: start)
        let now = c.consider(printer: printer("RUNNING", remainingS: 420, jobId: "t1"), prefs: .default, now: start + 600)
        XCTAssertEqual(now?.immediate, true)
        XCTAssertEqual(now?.cancelIds, ["pg.comingoff.x2d.t1"])
        XCTAssertEqual(now?.body, "About 7 minutes left.")
    }

    func testAlreadyUnder10mFiresOnce() {
        var c = ComingOff()
        let first = c.consider(
            printer: printer("RUNNING", remainingS: 540, jobId: "t1"),
            prefs: .default
        )
        XCTAssertEqual(first?.immediate, true)
        XCTAssertEqual(c.phase["x2d|t1"], .done)
        XCTAssertNil(
            c.consider(
                printer: printer("RUNNING", remainingS: 500, jobId: "t1"),
                prefs: .default
            )
        )
    }

    func testRelaunchAlreadyUnder10mDoesNotFire() {
        var c = ComingOff()
        c.phase["x2d|t1"] = .done
        XCTAssertNil(
            c.consider(
                printer: printer("RUNNING", remainingS: 400, jobId: "t1"),
                prefs: .default
            )
        )
    }

    func testPauseCancelsWithoutDoneThenResumeReschedules() {
        var c = ComingOff()
        _ = c.consider(
            printer: printer("RUNNING", remainingS: 3600, jobId: "t1"),
            prefs: .default
        )
        let pause = c.consider(
            printer: printer("PAUSE", remainingS: 3500, jobId: "t1"),
            prefs: .default
        )
        XCTAssertEqual(pause?.cancelIds, ["pg.comingoff.x2d.t1"])
        XCTAssertNil(pause?.interval)
        XCTAssertEqual(pause?.immediate, false)
        XCTAssertNil(c.phase["x2d|t1"])

        let resume = c.consider(
            printer: printer("RUNNING", remainingS: 3400, jobId: "t1"),
            prefs: .default
        )
        XCTAssertEqual(resume?.interval, 2800)
        XCTAssertEqual(c.phase["x2d|t1"], .scheduled)
    }

    func testOfflineCancelsWithoutDone() {
        var c = ComingOff()
        _ = c.consider(
            printer: printer("RUNNING", remainingS: 3600, jobId: "t1"),
            prefs: .default
        )
        let off = c.consider(
            printer: printer("OFFLINE", remainingS: 3600, jobId: "t1"),
            prefs: .default
        )
        XCTAssertEqual(off?.cancelIds, ["pg.comingoff.x2d.t1"])
        XCTAssertNil(c.phase["x2d|t1"])
    }

    func testFinishCancelsAndDoneNoComingOffAfterFinish() {
        var c = ComingOff()
        _ = c.consider(
            printer: printer("RUNNING", remainingS: 3600, jobId: "t1"),
            prefs: .default
        )
        let done = c.consider(
            printer: printer("FINISH", remainingS: 0, jobId: "t1"),
            prefs: .default
        )
        XCTAssertEqual(done?.cancelIds, ["pg.comingoff.x2d.t1"])
        XCTAssertEqual(c.phase["x2d|t1"], .ended)
        XCTAssertNil(
            c.consider(
                printer: printer("FINISH", remainingS: 0, jobId: "t1"),
                prefs: .default
            )
        )
    }

    /// 2026-11-10 16:27: the next job's ID arrived while the printer still said Finished (100%, no
    /// time left), a second before Starting. Marking that job done silenced its notice for the
    /// whole print.
    func testTheNextJobsIdWhileStillFinishedDoesNotSilenceIt() {
        var c = ComingOff()
        _ = c.consider(printer: printer("RUNNING", remainingS: 3600, jobId: "t1"), prefs: .default)
        _ = c.consider(printer: printer("FINISH", remainingS: 0, jobId: "t1"), prefs: .default)
        XCTAssertNil(c.consider(printer: printer("FINISH", remainingS: 0, jobId: "t2"), prefs: .default))
        XCTAssertNil(c.phase["x2d|t2"])
        XCTAssertNil(c.consider(printer: printer("PREPARE", remainingS: 7260, jobId: "t2"), prefs: .default))
        let soon = c.consider(printer: printer("RUNNING", remainingS: 6960, jobId: "t2"), prefs: .default)
        XCTAssertEqual(soon?.interval, 6360)
        XCTAssertEqual(c.phase["x2d|t2"], .scheduled)
    }

    func testAJobNeverSeenPrintingIsLeftAlone() {
        for state in ["FINISH", "FAILED", "IDLE"] {
            var c = ComingOff()
            XCTAssertNil(c.consider(printer: printer(state, remainingS: 0, jobId: "t9"), prefs: .default), state)
            XCTAssertEqual(c.phase, [:], state)
        }
    }

    func testIdleAndFailedMarkDone() {
        var c = ComingOff()
        _ = c.consider(
            printer: printer("RUNNING", remainingS: 3600, jobId: "t1"),
            prefs: .default
        )
        _ = c.consider(
            printer: printer("FAILED", remainingS: 1000, jobId: "t1"),
            prefs: .default
        )
        XCTAssertEqual(c.phase["x2d|t1"], .ended)
        var d = ComingOff()
        _ = d.consider(
            printer: printer("RUNNING", remainingS: 3600, jobId: "t2"),
            prefs: .default
        )
        _ = d.consider(
            printer: printer("IDLE", remainingS: 0, jobId: "t2"),
            prefs: .default
        )
        XCTAssertEqual(d.phase["x2d|t2"], .ended)
    }

    func testJobChangeCancelsOld() {
        var c = ComingOff()
        _ = c.consider(
            printer: printer("RUNNING", remainingS: 3600, jobId: "t1"),
            prefs: .default
        )
        let next = c.consider(
            printer: printer("RUNNING", remainingS: 2400, jobId: "t2"),
            prefs: .default
        )
        XCTAssertNil(c.phase["x2d|t1"])
        XCTAssertEqual(c.phase["x2d|t2"], .scheduled)
        XCTAssertEqual(next?.interval, 1800)
        XCTAssertTrue(next?.cancelIds.contains("pg.comingoff.x2d.t1") == true)
        XCTAssertTrue(next?.cancelIds.contains("pg.comingoff.x2d.t2") == true)
    }

    func testOldJobsArePrunedNotKept() {
        var c = ComingOff()
        for job in ["t1", "t2", "t3"] {
            _ = c.consider(printer: printer("RUNNING", remainingS: 3600, jobId: job), prefs: .default)
            _ = c.consider(printer: printer("FINISH", remainingS: 0, jobId: job), prefs: .default)
        }
        XCTAssertEqual(c.phase.count, 1)
        XCTAssertEqual(c.phase["x2d|t3"], .ended)

        var stale = ComingOff()
        stale.phase = ["x2d|old1": .done, "x2d|old2": .done, "x2d|t3": .done, "p1s|j1": .done]
        XCTAssertNil(
            stale.consider(printer: printer("FINISH", remainingS: 0, jobId: "t3"), prefs: .default),
            "stale done neighbours cancel nothing"
        )
        XCTAssertEqual(stale.phase, ["x2d|t3": .ended, "p1s|j1": .done])
    }

    func testQuietHoursSkipsComingOff() {
        let cal = utc()
        var prefs = PrintNotifyPrefs.default
        prefs.quietHours = true
        var c = ComingOff()
        let night = date(hour: 23, calendar: cal)
        let action = c.consider(
            printer: printer("RUNNING", remainingS: 3600, jobId: "t1"),
            prefs: prefs,
            now: night,
            calendar: cal
        )
        XCTAssertEqual(action?.immediate, false)
        XCTAssertNil(action?.interval)
        XCTAssertEqual(c.phase["x2d|t1"], .quiet)
    }

    func testQuietHoursContainsAndNextMorning() {
        let cal = utc()
        let quiet = QuietHours.default
        XCTAssertTrue(quiet.contains(date(hour: 23, calendar: cal), calendar: cal))
        XCTAssertTrue(quiet.contains(date(hour: 2, calendar: cal), calendar: cal))
        XCTAssertFalse(quiet.contains(date(hour: 8, calendar: cal), calendar: cal))
        let fromNight = quiet.nextMorning(from: date(hour: 23, calendar: cal), calendar: cal)
        XCTAssertEqual(cal.component(.hour, from: fromNight), 7)
        XCTAssertEqual(cal.component(.day, from: fromNight), 24)
        let fromDawn = quiet.nextMorning(from: date(hour: 2, calendar: cal), calendar: cal)
        XCTAssertEqual(cal.component(.hour, from: fromDawn), 7)
        XCTAssertEqual(cal.component(.day, from: fromDawn), 23)
    }

    func testEachQuietHoursWindowIsNineHours() {
        let cal = utc()
        for start in QuietHours.starts {
            let quiet = QuietHours(startHour: start)
            let inside = (0..<24).filter { quiet.contains(date(hour: $0, calendar: cal), calendar: cal) }
            XCTAssertEqual(inside.count, 9, "\(start)")
            XCTAssertTrue(inside.contains(start), "\(start)")
            XCTAssertFalse(inside.contains(quiet.endHour), "ends on the hour: \(start)")
            XCTAssertEqual(quiet.endHour, (start + 9) % 24)
        }
        let midnight = QuietHours(startHour: 0)
        XCTAssertFalse(midnight.contains(date(hour: 23, calendar: cal), calendar: cal))
        XCTAssertTrue(midnight.contains(date(hour: 8, calendar: cal), calendar: cal))
        let morning = midnight.nextMorning(from: date(hour: 3, calendar: cal), calendar: cal)
        XCTAssertEqual(cal.component(.hour, from: morning), 9)
        XCTAssertEqual(cal.component(.day, from: morning), 23)
        let fromNine = QuietHours(startHour: 21).nextMorning(from: date(hour: 21, calendar: cal), calendar: cal)
        XCTAssertEqual(cal.component(.hour, from: fromNine), 6)
        XCTAssertEqual(cal.component(.day, from: fromNine), 24)
    }

    /// The Finished notice's trigger: held to the chosen window's end, or shown now outside it.
    func testFinishedWaitsForTheChosenWindowsEnd() {
        let cal = utc()
        let late = QuietHours(startHour: 23)
        let held = late.finishShowsAt(date(hour: 23, calendar: cal), calendar: cal)
        XCTAssertEqual([held?.day, held?.hour, held?.minute], [24, 8, 0], "an 11 PM–8 AM window waits for 8 the next morning")
        let dawn = late.finishShowsAt(date(hour: 7, calendar: cal), calendar: cal)
        XCTAssertEqual([dawn?.day, dawn?.hour], [23, 8], "inside the window after midnight: that morning")
        XCTAssertNil(late.finishShowsAt(date(hour: 22, calendar: cal), calendar: cal), "before the window: now")
        XCTAssertNil(QuietHours.default.finishShowsAt(date(hour: 7, calendar: cal), calendar: cal), "the default window has ended at 7")
        let midnight = QuietHours(startHour: 0).finishShowsAt(date(hour: 0, calendar: cal), calendar: cal)
        XCTAssertEqual([midnight?.day, midnight?.hour], [23, 9])
    }

    func testQuietHoursSkipsComingOffInTheChosenWindow() {
        let cal = utc()
        var prefs = PrintNotifyPrefs.default
        prefs.quietWindow = QuietHours(startHour: 0)
        var c = ComingOff()
        let late = c.consider(printer: printer("RUNNING", remainingS: 3600, jobId: "t1"), prefs: prefs, now: date(hour: 22, calendar: cal), calendar: cal)
        XCTAssertEqual(late?.interval, 3000, "22:50 is before midnight")
        var d = ComingOff()
        let night = d.consider(printer: printer("RUNNING", remainingS: 3600, jobId: "t1"), prefs: prefs, now: date(hour: 7, calendar: cal), calendar: cal)
        XCTAssertNil(night?.interval, "07:50 is inside midnight–9")
        XCTAssertEqual(d.phase["x2d|t1"], .quiet)
    }

    func testQuietHoursTitleFollowsHourCycle() {
        let us = Locale(identifier: "en_US")
        XCTAssertEqual(GlanceContent.quietHoursTitle(.default, locale: us), "Quiet Hours (10 PM–7 AM)")
        XCTAssertEqual(GlanceContent.quietHoursTitle(.default, locale: Locale(identifier: "en_GB")), "Quiet Hours (22:00–07:00)")
        XCTAssertEqual(GlanceContent.quietHoursTitle(.default, locale: Locale(identifier: "de_DE")), "Quiet Hours (22:00–07:00)", "quoted Uhr is not an hour letter")
        XCTAssertEqual(GlanceContent.quietHoursTitle(nil, locale: us), "Quiet Hours (Off)")
        XCTAssertEqual(
            PrintNotifyPrefs.quietHoursChoices.map { GlanceContent.quietHoursChoice($0, locale: us) },
            ["Off", "9 PM–6 AM", "10 PM–7 AM", "11 PM–8 AM", "Midnight–9 AM"]
        )
        XCTAssertEqual(
            PrintNotifyPrefs.quietHoursChoices.map { GlanceContent.quietHoursChoice($0, locale: Locale(identifier: "en_GB")) },
            ["Off", "21:00–06:00", "22:00–07:00", "23:00–08:00", "00:00–09:00"]
        )
    }

    func testFinishingSoonMenuShowsItsValue() {
        XCTAssertEqual(GlanceContent.finishingSoonTitle(lead: 10), "Print Finishing Soon (10 Min Before)")
        XCTAssertEqual(GlanceContent.finishingSoonTitle(lead: nil), "Print Finishing Soon (Off)")
        XCTAssertEqual(
            PrintNotifyPrefs.finishingSoonChoices.map(GlanceContent.finishingSoonChoice(lead:)),
            ["Off", "5 Minutes Before", "10 Minutes Before", "15 Minutes Before", "30 Minutes Before"]
        )
    }

    /// One menu choice sets the on/off flag and the value together; off keeps the last value.
    func testOneChoiceSetsTheFlagAndTheValue() throws {
        var prefs = PrintNotifyPrefs.default
        XCTAssertEqual(prefs.finishingSoonLead, 10)
        XCTAssertNil(prefs.quietWindow)
        prefs.finishingSoonLead = nil
        XCTAssertFalse(prefs.comingOff)
        XCTAssertEqual(prefs.comingOffLead, 10)
        prefs.finishingSoonLead = 30
        XCTAssertTrue(prefs.comingOff)
        XCTAssertEqual(prefs.comingOffLead, 30)
        prefs.quietWindow = QuietHours(startHour: 23)
        XCTAssertTrue(prefs.quietHours)
        XCTAssertEqual(prefs.quietHoursStart, 23)
        prefs.quietWindow = nil
        XCTAssertFalse(prefs.quietHours)
        XCTAssertEqual(prefs.quietHoursStart, 23)

        let d = scratchDefaults()
        XCTAssertEqual(PrintNotifyPrefs.load(d).quietHoursStart, 22, "fresh install")
        prefs.quietWindow = QuietHours(startHour: 0)
        prefs.save(d)
        XCTAssertEqual(d.object(forKey: "pg.notify.quietHoursStart") as? Int, 0)
        XCTAssertEqual(d.object(forKey: "pg.notify.quietHours") as? Bool, true)
        XCTAssertEqual(PrintNotifyPrefs.load(d).quietWindow, QuietHours(startHour: 0), "midnight is a choice, not a missing key")
        d.set(5, forKey: "pg.notify.quietHoursStart")
        XCTAssertEqual(PrintNotifyPrefs.load(d).quietHoursStart, 22, "not a choice in the menu")
    }

    func testPrefOffDoesNotSchedule() {
        var prefs = PrintNotifyPrefs.default
        prefs.comingOff = false
        var c = ComingOff()
        XCTAssertNil(
            c.consider(
                printer: printer("RUNNING", remainingS: 3600, jobId: "t1"),
                prefs: prefs
            )
        )
    }

    func testPersistRoundTrip() {
        let d = scratchDefaults()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var c = ComingOff()
        _ = c.consider(
            printer: printer("RUNNING", remainingS: 3600, jobId: "t1"),
            prefs: .default,
            now: start
        )
        c.save(d)
        var loaded = ComingOff.load(d)
        XCTAssertEqual(loaded, c)
        XCTAssertEqual(loaded.phase["x2d|t1"], .scheduled)
        XCTAssertEqual(d.dictionary(forKey: "pg.comingoff.fireAt") as? [String: Int], ["x2d|t1": 1_700_003_000])
        XCTAssertNil(
            loaded.consider(printer: printer("RUNNING", remainingS: 3000, jobId: "t1"), prefs: .default, now: start + 600),
            "relaunched 10 minutes on, the notice already pending stays"
        )
    }

    /// Before this, `pg.comingoff.remain` held the delay from when the notice was scheduled. That
    /// says nothing about when it fires, so it reschedules once and the old key goes.
    func testAnOldSavedDelayReschedulesOnce() throws {
        let d = scratchDefaults()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        d.set(["x2d|t1": "scheduled"], forKey: "pg.comingoff.phase")
        d.set(["x2d|t1": 3000], forKey: "pg.comingoff.remain")
        var c = ComingOff.load(d)
        XCTAssertEqual(c.phase["x2d|t1"], .scheduled)
        XCTAssertEqual(c.scheduledFireAt, [:])
        let again = c.consider(printer: printer("RUNNING", remainingS: 3000, jobId: "t1"), prefs: .default, now: start)
        XCTAssertEqual(again?.interval, 2400)
        XCTAssertEqual(again?.cancelIds, ["pg.comingoff.x2d.t1"])
        XCTAssertNil(c.consider(printer: printer("RUNNING", remainingS: 2940, jobId: "t1"), prefs: .default, now: start + 60))
        c.save(d)
        XCTAssertNil(d.object(forKey: "pg.comingoff.remain"))
        XCTAssertEqual(ComingOff.load(d), c)
    }

    func testASavedFireTimeThatDoesntReadCostsOnlyThatJob() {
        let d = scratchDefaults()
        d.set(["x2d|t1": "scheduled", "p1s|j1": "scheduled", "a1|t": "done", "bad": 7] as [String: Any], forKey: ComingOff.listKey)
        d.set(["x2d|t1": 1_700_003_000, "p1s|j1": "soon", "bad": 5] as [String: Any], forKey: ComingOff.fireAtKey)
        let c = ComingOff.load(d)
        XCTAssertEqual(c.scheduledFireAt, ["x2d|t1": 1_700_003_000])
        XCTAssertEqual(c.phase, ["x2d|t1": .scheduled, "p1s|j1": .scheduled, "a1|t": .done])
    }

    // MARK: - What the user sees when time left doesn't keep pace with the clock

    /// The steady print, replayed through Notification Center: one notice, when 10 minutes are left.
    func testASteadyPrintShowsOneNotice() {
        var r = Replay()
        for t in stride(from: 0, to: 3600, by: 30) {
            r.report(leftS: (60 - t / 60) * 60, at: t)
        }
        r.end(at: 3600)
        XCTAssertEqual(r.seen, [Replay.Seen(at: 3000, body: "About 10 minutes left.", leftS: 660)])
    }

    /// A faster speed profile at minute 20 drops time left from 40 to 32 minutes, and then each of
    /// the printer's minutes takes longer than one on the clock. One notice for the print. Reports
    /// every 5 seconds stand for the app's own tick, which weighs the last report again.
    func testSlowMinutesAfterASpeedChangeShowOneNotice() {
        for secondsPerMinute in stride(from: 62, through: 96, by: 2) {
            for every in [5, 10, 20, 30] {
                let r = speedChange(to: 32, secondsPerMinute: secondsPerMinute, every: every)
                XCTAssertEqual(r.seen.count, 1, "\(secondsPerMinute) s a minute, a report every \(every) s: \(r.seen)")
            }
        }
    }

    /// The printer's minutes run fast: time left reaches the lead time before the notice
    /// scheduled for it. The notice comes then, and says what is left.
    func testFastMinutesShowOneNoticeWhenTheLeadTimeIsReached() {
        for secondsPerMinute in stride(from: 40, through: 58, by: 2) {
            for every in [5, 10, 20, 30] {
                let r = speedChange(to: 32, secondsPerMinute: secondsPerMinute, every: every)
                let label = "\(secondsPerMinute) s a minute, a report every \(every) s"
                XCTAssertEqual(r.seen.count, 1, "\(label): \(r.seen)")
                guard let seen = r.seen.first, let lead = r.leadReachedAt else { continue }
                XCTAssertLessThanOrEqual(seen.at, lead, "no later than the report at 10 minutes: \(label)")
                let left = (seen.leftS + 59) / 60
                XCTAssertTrue(
                    [left, left - 1].map { "About \($0) minutes left." }.contains(seen.body),
                    "\(seen.body) with \(seen.leftS) s left by the last report: \(label)"
                )
            }
        }
    }

    /// A notice that went out while the printer still said a little over 10 minutes is not sent
    /// again after a pause or a lost connection.
    func testPauseOrOfflineAfterTheNoticeWentOutDoesNotSendItAgain() {
        for state in ["PAUSE", "OFFLINE"] {
            var r = Replay()
            r.report(leftS: 3600, at: 0)
            r.report(leftS: 660, at: 2990)
            r.report(state, leftS: 660, at: 3010)
            r.report(leftS: 660, at: 3600)
            r.report(leftS: 660, at: 3630)
            r.report(leftS: 600, at: 3660)
            r.end(at: 4260)
            XCTAssertEqual(r.seen.map(\.at), [3000], state)
        }
    }

    /// The notice went out, then time left jumped far up: the print really has a long way to go, so
    /// it comes again once. A jump of a few minutes doesn't send it again.
    func testTimeLeftJumpingFarAfterTheNoticeSendsItAgainOnce() {
        var far = Replay()
        far.report(leftS: 3600, at: 0)
        far.report(leftS: 660, at: 2990)
        for t in stride(from: 3030, to: 3030 + 40 * 60, by: 30) {
            far.report(leftS: (40 - (t - 3030) / 60) * 60, at: t)
        }
        far.end(at: 3030 + 40 * 60)
        XCTAssertEqual(far.seen.map(\.at), [3000, 3030 + 30 * 60])
        XCTAssertEqual(far.seen.map(\.body), ["About 10 minutes left.", "About 10 minutes left."])
        XCTAssertEqual(far.actions.filter { $0.at > 3000 && $0.action.interval != nil }.count, 1, "scheduled again once")

        var near = Replay()
        near.report(leftS: 3600, at: 0)
        near.report(leftS: 660, at: 2990)
        for t in stride(from: 3030, to: 3030 + 15 * 60, by: 30) {
            near.report(leftS: (15 - (t - 3030) / 60) * 60, at: t)
        }
        near.end(at: 3030 + 15 * 60)
        XCTAssertEqual(near.seen.map(\.at), [3000], "11 to 15 minutes left is not again")
    }

    /// The notice is a minute away when time left reaches the lead time: it is replaced by one now.
    func testReachingTheLeadTimeBeforeTheNoticeReplacesIt() {
        var c = ComingOff()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(c.consider(printer: printer("RUNNING", remainingS: 660, jobId: "t1"), prefs: .default, now: start)?.interval, 60)
        let now = c.consider(printer: printer("RUNNING", remainingS: 600, jobId: "t1"), prefs: .default, now: start + 30)
        XCTAssertEqual(now?.immediate, true)
        XCTAssertEqual(now?.identifier, "pg.comingoff.x2d.t1")
        XCTAssertEqual(now?.cancelIds, ["pg.comingoff.x2d.t1"])
        XCTAssertEqual(now?.body, "About 10 minutes left.")
        XCTAssertEqual(c.phase["x2d|t1"], .done)
        XCTAssertNil(c.consider(printer: printer("RUNNING", remainingS: 540, jobId: "t1"), prefs: .default, now: start + 90))
    }

    /// 60 minutes left; at minute 20 a speed change leaves `minutes`, and from then each of the
    /// printer's minutes takes `secondsPerMinute` on the clock. A report every `every` seconds until Finished.
    private func speedChange(to minutes: Int, secondsPerMinute: Int, every: Int) -> Replay {
        var r = Replay()
        var t = 0
        while true {
            let left = t < 1200 ? 60 - t / 60 : minutes - (t - 1200) / secondsPerMinute
            if left <= 0 {
                r.end(at: t)
                return r
            }
            r.report(leftS: left * 60, at: t)
            t += every
        }
    }

    /// Reports played through `ComingOff` and a stand-in for Notification Center: a scheduled notice
    /// shows when the clock reaches it, unless an action canceled or replaced it first.
    private struct Replay {
        struct Seen: Equatable, CustomStringConvertible {
            var at: Int
            var body: String
            /// Time left in the printer's last report when the notice showed.
            var leftS: Int

            var description: String { "\(at) s \"\(body)\" (\(leftS) s left)" }
        }

        var c = ComingOff()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        private(set) var seen: [Seen] = []
        private(set) var actions: [(at: Int, action: ComingOffAction)] = []
        /// When a report first said the lead time was reached.
        private(set) var leadReachedAt: Int?
        private var pending: [String: (at: Int, body: String)] = [:]
        private var leftS = 0

        mutating func report(_ state: String = "RUNNING", leftS: Int, at t: Int) {
            show(until: t)
            self.leftS = leftS
            if state == "RUNNING", leftS <= PrintNotifyPrefs.default.comingOffLead * 60, leadReachedAt == nil {
                leadReachedAt = t
            }
            let p = Printer(id: "x2d", name: "X2D", state: state, percent: 80, remainingS: leftS, job: "Print in Parts", jobId: "t1")
            guard let action = c.consider(printer: p, prefs: .default, now: start.addingTimeInterval(TimeInterval(t))) else { return }
            actions.append((t, action))
            for id in action.cancelIds {
                pending[id] = nil
            }
            if action.immediate {
                seen.append(Seen(at: t, body: action.body, leftS: leftS))
            } else if let interval = action.interval {
                // Like `GlanceModel.deliverComingOff`: the same identifier replaces the one on its way.
                pending[action.identifier] = (t + max(1, Int(interval)), action.body)
            }
        }

        mutating func end(at t: Int) {
            report("FINISH", leftS: 0, at: t)
            show(until: .max)
        }

        private mutating func show(until t: Int) {
            for (id, n) in pending.sorted(by: { $0.value.at < $1.value.at }) where n.at <= t {
                seen.append(Seen(at: n.at, body: n.body, leftS: leftS))
                pending[id] = nil
            }
        }
    }

    private func printer(_ state: String, remainingS: Int, jobId: String) -> Printer {
        Printer(
            id: "x2d",
            name: "X2D",
            state: state,
            percent: 80,
            remainingS: remainingS,
            job: "Print in Parts",
            jobId: jobId
        )
    }

    private func utc() -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }

    private func date(hour: Int, calendar: Calendar) -> Date {
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 8
        comps.day = 23
        comps.hour = hour
        comps.minute = 0
        comps.second = 0
        return calendar.date(from: comps)!
    }
}
