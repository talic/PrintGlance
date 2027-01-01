import Foundation
import XCTest
@testable import PrintGlance

final class BambuSnapshotTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func reported(at now: Date) -> BambuSnapshot {
        let s = BambuSnapshot(printerID: "x2d", name: "X2D")
        s.ingest(["print": ["gcode_state": "RUNNING"]], now: now)
        return s
    }

    func testConnectionLostKeepsOnlineForGrace() {
        let s = reported(at: t0)
        s.connectionLost(now: t0)
        XCTAssertTrue(s.isOnline(now: t0 + 29))
        XCTAssertFalse(s.isOnline(now: t0 + 31))
    }

    func testSilentLinkGoesOfflineAfterStale() {
        let s = reported(at: t0)
        XCTAssertTrue(s.isOnline(now: t0 + 119))
        XCTAssertFalse(s.isOnline(now: t0 + 121))
    }

    func testStatusTimeRequiresAnUnbrokenStreamForTheSameJob() {
        let snapshot = BambuSnapshot(printerID: "a", name: "A")
        func receive(_ report: [String: Any], at offset: TimeInterval) {
            snapshot.ingest(["print": report], now: t0 + offset)
        }
        receive(Report.ams(remain: 55), at: 0)
        XCTAssertNil(snapshot.stateReportedAt)
        receive(Report.state("IDLE", task: "first"), at: 1)
        receive(["command": "push_status", "sequence_id": "99", "msg": 1], at: 2)
        receive(["mc_percent": true], at: 3)
        receive(["command": "project_file", "gcode_state": "FINISH"], at: 4)
        XCTAssertEqual(snapshot.stateReportedAt, t0 + 1)
        XCTAssertEqual(snapshot.printer(now: t0 + 4).state, "IDLE")
        receive(["command": "push_status", "bed_temper": 22], at: 5)
        XCTAssertEqual(snapshot.stateReportedAt, t0 + 5)
        receive(["task_id": "next", "mc_percent": 0], at: 6)
        receive(["command": "push_status", "nozzle_temper": 190], at: 7)
        XCTAssertFalse(snapshot.hasCurrentState(now: t0 + 7))
        XCTAssertEqual(snapshot.stateReportedAt, t0 + 5)
        receive(Report.state("PREPARE", task: "next"), at: 8)
        XCTAssertEqual(snapshot.stateReportedAt, t0 + 8)
        receive(["command": "push_status", "nozzle_temper": 200], at: 128)
        XCTAssertFalse(snapshot.hasCurrentState(now: t0 + 128))
        XCTAssertEqual(snapshot.stateReportedAt, t0 + 8)
    }

    func testOnlyMeasuredStatusDeltasRenewTheState() {
        let valid: [[String: Any]] = [
            ["mc_percent": 0], ["mc_remaining_time": "83"], ["layer_num": 17], ["stg_cur": 2],
            ["nozzle_temper": 186.5], ["bed_temper": 47.96875], ["chamber_temper": 32],
            ["device": ["bed_temp": 3_604_535]],
            ["device": ["bed": ["info": ["temp": 55]]]],
            ["device": ["ctc": ["info": ["temp": 48 | 60 << 16]]]],
            ["device": ["extruder": ["info": [["id": 1, "temp": 186 | 220 << 16]]]]],
        ]
        let invalid: [[String: Any]] = [
            ["result": "success"], ["device": [:]], Report.ams(remain: 40), ["wifi_signal": "-52dBm"],
            ["mc_percent": true], ["mc_percent": 101], ["mc_percent": 1.5], ["layer_num": "unknown"],
            ["mc_remaining_time": -1], ["nozzle_temper": NSNull()], ["bed_temper": false],
            ["device": ["bed_temp": -1]], ["device": ["ctc": ["info": ["temp": true]]]],
            ["device": ["extruder": ["info": [["id": 1]]]]],
        ]
        for envelope in [[:], ["command": "push_status", "msg": 1, "sequence_id": "7"]] as [[String: Any]] {
            for reading in valid {
                XCTAssertTrue(BambuPrint.isStatusDelta(envelope.merging(reading)), "\(reading.keys)")
            }
            for reading in invalid {
                XCTAssertFalse(BambuPrint.isStatusDelta(envelope.merging(reading)), "\(reading.keys)")
            }
        }
    }

    func testFirstWorkAfterIdleNeedsAStateButALateTaskNameCanJoinARunningPrint() {
        for work in [["task_id": "first"], ["subtask_name": "First"], ["subtask_id": "123"],
                     ["mc_remaining_time": "75"], ["layer_num": "1"], ["mc_percent": "4"]] {
            let s = BambuSnapshot(printerID: "a", name: "A")
            s.ingest(["print": ["gcode_state": "IDLE"]], now: t0)
            s.ingest(["print": work], now: t0 + 1)
            s.ingest(["print": ["bed_temper": 50]], now: t0 + 2)
            XCTAssertFalse(s.hasCurrentState(now: t0 + 2), "\(work.keys)")
            XCTAssertEqual(s.stateReportedAt, t0)
        }
        let running = reported(at: t0)
        running.ingest(["print": ["subtask_name": "First", "mc_percent": 4]], now: t0 + 1)
        XCTAssertEqual(running.stateReportedAt, t0 + 1)
        XCTAssertEqual(running.printer(now: t0 + 1).job, "First")
    }

    func testReportInsideGraceRestoresStaleWindow() {
        let s = reported(at: t0)
        s.connectionLost(now: t0)
        s.ingest(["print": ["gcode_state": "RUNNING"]], now: t0 + 10)
        XCTAssertTrue(s.isOnline(now: t0 + 129))
        XCTAssertFalse(s.isOnline(now: t0 + 131))
    }

    func testSleptOnlineStaysOnlineForGraceAfterWake() {
        let s = reported(at: t0)
        s.willSleep(now: t0 + 1)
        XCTAssertTrue(s.isOnline(now: t0 + 500))
        s.didWake(now: t0 + 600)
        XCTAssertTrue(s.isOnline(now: t0 + 629))
        XCTAssertFalse(s.isOnline(now: t0 + 631))
    }

    func testOfflineRowKeepsLastReport() {
        let s = BambuSnapshot(printerID: "x2d", name: "X2D")
        s.ingest(["print": ["gcode_state": "RUNNING", "mc_percent": 52, "mc_remaining_time": 84]], now: t0)
        XCTAssertEqual(s.lastReportAt, t0)

        let online = BambuPrint.row(id: "x2d", name: "X2D", printObj: s.printObj, online: true, lastReportAt: t0)
        XCTAssertNil(online.lastSeen, "online rows stay equal between messages")
        XCTAssertNil(online.lastState)

        let offline = BambuPrint.row(id: "x2d", name: "X2D", printObj: s.printObj, online: false, lastReportAt: t0)
        XCTAssertEqual(offline.state, "OFFLINE")
        XCTAssertEqual(offline.lastSeen, t0)
        XCTAssertEqual(offline.lastState, "RUNNING")
        XCTAssertEqual(offline.percent, 52)

        let never = BambuPrint.row(id: "x2d", name: "X2D", printObj: [:], online: false)
        XCTAssertNil(never.lastSeen)
        XCTAssertNil(never.lastState)
    }

    func testSleptOfflineStaysOffline() {
        let s = reported(at: t0)
        s.connectionLost(now: t0)
        s.willSleep(now: t0 + 60)
        s.didWake(now: t0 + 600)
        XCTAssertFalse(s.isOnline(now: t0 + 600))
    }

    // MARK: - A printer that sends no state

    /// A1 and P1 printers send their state in the full report `pushall` asks for, then only what changed.
    func testDeltasWithoutAStateKeepTheLastOne() {
        let s = BambuSnapshot(printerID: "a1", name: "A1 mini")
        s.ingest(["print": ["wifi_signal": "-52dBm"]], now: t0)
        XCTAssertFalse(s.hasState, "a delta before the full report says nothing about the state")
        XCTAssertEqual(s.printer(now: t0).state, "OFFLINE")
        XCTAssertNil(s.printer(now: t0).lastSeen, "online, so no last update")

        s.ingest(["print": Report.state("IDLE").merging(["mc_percent": 0])], now: t0 + 1)
        for (at, delta) in [(2.0, ["wifi_signal": "-50dBm"]), (60, ["mc_percent": 0]), (110, ["nozzle_temper": 24])] as [(TimeInterval, [String: Any])] {
            s.ingest(["print": delta], now: t0 + at)
            XCTAssertTrue(s.hasState)
            XCTAssertEqual(s.printer(now: t0 + at).state, "IDLE", "a delta keeps the state at \(at) s")
        }
        XCTAssertFalse(BambuSnapshot(printerID: "a1", name: "").hasState)
        s.ingest(["print": ["gcode_state": ""]], now: t0 + 120)
        XCTAssertFalse(s.hasState, "an empty state is no state, as the row reads it")
    }

    func testAskingAgainBacksOffAndStopsOnceTheStateArrives() {
        XCTAssertEqual(Pushall.payload, Data(#"{"pushing":{"command":"pushall","sequence_id":"0"}}"#.utf8))
        XCTAssertEqual(Pushall.topic(serial: "0309DA000000001"), "device/0309DA000000001/request")

        func again(_ asks: Int, after seconds: TimeInterval, hasState: Bool = false) -> Bool {
            Pushall.asksAgain(hasState: hasState, asks: asks, lastAskAt: t0, now: t0 + seconds)
        }
        // About 10 s after the first ask, then 30, 60, 120 s, then every 5 minutes.
        for (asks, gap) in [(1, 10.0), (2, 30), (3, 60), (4, 120), (5, 300), (6, 300), (40, 300)] as [(Int, TimeInterval)] {
            XCTAssertFalse(again(asks, after: gap - 1), "not yet after ask \(asks)")
            XCTAssertTrue(again(asks, after: gap), "ask \(asks) waits \(gap) s")
            XCTAssertFalse(again(asks, after: 3600, hasState: true), "a printer that sent its state is never asked again")
        }
        XCTAssertFalse(again(0, after: 3600), "the first ask is CONNACK's, not the tick's")
        XCTAssertFalse(Pushall.asksAgain(hasState: false, asks: 1, lastAskAt: nil, now: t0 + 3600), "no CONNACK this session")
        XCTAssertFalse(again(1, after: -60), "a clock that went back waits")
    }

    /// The card names the problem only once the printer has been asked again: every connect and wake passes through
    /// CONNACK without a state for a moment.
    func testTheCardSaysNoStateOnlyAfterAskingAgain() {
        XCTAssertFalse(Pushall.awaitingState(handshake: true, hasState: false, asks: 1), "between CONNACK and the report")
        XCTAssertTrue(Pushall.awaitingState(handshake: true, hasState: false, asks: 2), "asked again, still nothing")
        XCTAssertTrue(Pushall.awaitingState(handshake: true, hasState: false, asks: 9))
        XCTAssertFalse(Pushall.awaitingState(handshake: true, hasState: true, asks: 9), "it sent its state")
        XCTAssertFalse(Pushall.awaitingState(handshake: false, hasState: false, asks: 9), "the link is down")
        XCTAssertFalse(Pushall.awaitingState(handshake: true, hasState: false, asks: 0))
    }

    // MARK: - HMS messages that were already showing

    /// Bambu lists it with no description. The owner's printers both showed it all through their prints (2026-12).
    private let standing: [String: Any] = ["attr": 0x0500_0200, "code": 0x0003_000A]
    private let runout: [String: Any] = ["attr": 0x0700_2000, "code": 0x0002_0001]

    /// The row after these reports, each at `t0` plus its seconds.
    private func row(_ reports: [(TimeInterval, [String: Any])], snapshot: BambuSnapshot? = nil) -> Printer {
        let s = snapshot ?? BambuSnapshot(printerID: "x2d", name: "X2D")
        for (at, print) in reports { s.ingest(["print": print], now: t0 + at) }
        return s.printer(now: t0 + (reports.last?.0 ?? 0))
    }

    /// Printing for ten minutes with the standing message listed.
    private var printing: [(TimeInterval, [String: Any])] {
        [(0, Report.running().merging(["hms": [standing]])), (600, Report.running(percent: 60))]
    }

    /// The owner's report: a pause made by hand blamed the message both printers always show. Through the same steps
    /// as `GlanceModel`: the row, then notices and History.
    func testAMessageThatStoodThroughThePrintDoesNotExplainAManualPause() {
        let s = BambuSnapshot(printerID: "x2d", name: "X2D")
        var notify = PrintNotify(prefs: .default)
        var log = JobLog()
        func pass(_ at: TimeInterval, _ print: [String: Any]) -> PrintNotifyOutcome {
            let printer = row([(at, print)], snapshot: s)
            log.observe(printers: [printer], now: t0 + at)
            return notify.observe(GlanceContent(result: .doc(PrintDoc(v: 1, focusId: "x2d", printers: [printer]))))
        }
        for (at, print) in printing { _ = pass(at, print) }
        let pause = pass(660, ["gcode_state": "PAUSE"])
        XCTAssertEqual(pause.alert?.title, "X2D paused")
        XCTAssertEqual(pause.alert?.body, "The printer reported no problem. It was probably paused on the printer or in an app.")
        XCTAssertNil(pause.alert?.code, "no code, so no Look Up")
        let paused = s.printer(now: t0 + 660)
        XCTAssertNil(paused.hmsCode)
        XCTAssertEqual(GlanceContent.codeLines(paused), [], "the card says No error reported.")
        XCTAssertEqual(log.rows.first?.pauses, [""], "History saves no code")
    }

    func testAMessageThatCameWithThePauseStillLeads() {
        let paused = row(printing + [(660, ["gcode_state": "PAUSE", "hms": [runout]])])
        XCTAssertEqual(paused.hmsCode, "0700-2000-0002-0001")
        XCTAssertEqual(GlanceContent.stopNoticeBody(paused), "Filament ran out in AMS A, slot 1.")
    }

    /// The printer can list the message a report or two before it says PAUSE.
    func testAMessageListedInTheMinuteBeforeThePauseStillLeads() {
        let paused = row(printing + [(620, Report.running(percent: 61).merging(["hms": [runout]])), (660, ["gcode_state": "PAUSE"])])
        XCTAssertEqual(paused.hmsCode, "0700-2000-0002-0001")
    }

    func testANewMessageBehindAStandingOneIsTheOnePicked() {
        let paused = row(printing + [(660, ["gcode_state": "PAUSE", "hms": [standing, runout]])])
        XCTAssertEqual(paused.hmsCode, "0700-2000-0002-0001")
    }

    func testAPrintErrorBesideAStandingMessageGivesTheReason() {
        let paused = row(printing + [(660, ["gcode_state": "PAUSE", "print_error": 0x0300_8003])])
        XCTAssertNil(paused.hmsCode)
        XCTAssertEqual(GlanceContent.leadErrorCode(paused), "0300-8003")
        XCTAssertEqual(GlanceContent.stopNoticeBody(paused), "The camera spotted what looks like spaghetti.")
    }

    func testAFailureWithOnlyAStandingMessageDidNotSayWhy() {
        let failed = row(printing + [(660, ["gcode_state": "FAILED"])])
        XCTAssertNil(failed.hmsCode)
        XCTAssertEqual(GlanceContent.stopNoticeBody(failed), "The printer didn't say why.")
    }

    /// PrintGlance started, or connected again with a new address or code, while the printer was stopped: it can't
    /// tell a standing message from a new one, so it shows the first, as before.
    func testAPrinterFirstSeenStoppedShowsItsFirstMessage() {
        XCTAssertEqual(row([(0, ["gcode_state": "PAUSE", "hms": [standing, runout]])]).hmsCode, "0500-0200-0003-000A")
        XCTAssertEqual(row([(0, ["gcode_state": "FAILED", "hms": [standing]])]).hmsCode, "0500-0200-0003-000A")
    }

    /// The link drops every few minutes; the snapshot, and what it knows, stays.
    func testWhatStoodSurvivesAReconnect() {
        let s = BambuSnapshot(printerID: "x2d", name: "X2D")
        _ = row(printing, snapshot: s)
        s.connectionLost(now: t0 + 620)
        XCTAssertNil(row([(640, Report.running(percent: 61).merging(["hms": [standing]])), (700, ["gcode_state": "PAUSE"])], snapshot: s).hmsCode)
    }

    /// A message that came with a pause and stayed through the resume stands from the resume on.
    func testAMessageLeftFromAPauseStandsAfterTheResume() {
        let s = BambuSnapshot(printerID: "x2d", name: "X2D")
        XCTAssertEqual(row(printing + [(660, ["gcode_state": "PAUSE", "hms": [runout]])], snapshot: s).hmsCode, "0700-2000-0002-0001")
        XCTAssertNil(row([(700, Report.running(percent: 62)), (800, ["gcode_state": "PAUSE"])], snapshot: s).hmsCode)
    }

    /// A message that stood on an idle or finished printer stands from the new print's first report, so a pause seconds
    /// into the print (by hand, or NCC-1701's own one about a minute in) doesn't blame it.
    func testAMessageStandingBeforeAPrintStandsFromItsStart() {
        for before in ["IDLE", "FINISH"] {
            let early = row([
                (0, ["gcode_state": before, "hms": [standing]]),
                (600, Report.running(percent: 0, task: "t2")),
                (610, Report.state("PAUSE", task: "t2")),
            ])
            XCTAssertNil(early.hmsCode, before)
            XCTAssertEqual(GlanceContent.stopNoticeBody(early), "The printer reported no problem. It was probably paused on the printer or in an app.", before)
        }
    }

    /// The failure's own code was never noted while failed, so if it's still listed it is new when the next print
    /// starts. A message that stood before the failure keeps its time.
    func testAfterAFailureItsOwnCodeIsNewAgainAndAStandingOneIsNot() {
        /// Fails with both listed, then pauses 30 s into the next print with `next` listed.
        func pauseAfterAFailure(_ next: [[String: Any]]) -> Printer {
            let s = BambuSnapshot(printerID: "x2d", name: "X2D")
            XCTAssertEqual(row(printing + [(660, ["gcode_state": "FAILED", "hms": [standing, runout]])], snapshot: s).hmsCode, "0700-2000-0002-0001")
            return row([(2000, Report.running(percent: 0, task: "t2").merging(["hms": next])), (2030, Report.state("PAUSE", task: "t2"))], snapshot: s)
        }
        XCTAssertEqual(pauseAfterAFailure([standing, runout]).hmsCode, "0700-2000-0002-0001", "the failure's code, still listed, is new again")
        XCTAssertNil(pauseAfterAFailure([standing]).hmsCode, "the standing one kept its time from before the failure")
    }

    func testRepeatedMessagesDoNotTrap() {
        let paused = row([(0, Report.running().merging(["hms": [standing, standing, runout]])), (100, ["gcode_state": "PAUSE"])])
        XCTAssertNil(paused.hmsCode)
    }
}
