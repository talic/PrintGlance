import XCTest
@testable import PrintGlance

/// End-to-end workflows through `GlanceModel`, with the test playing the printer over a fake connection.
/// Nothing here touches the network, Notification Center, or this Mac's preferences.
@MainActor
final class GlanceModelTests: XCTestCase {
    private let x2d = PrinterSettings.x2d()
    private let p1s = PrinterSettings.p1s()
    private let pushall = #"{"pushing":{"command":"pushall","sequence_id":"0"}}"#

    // MARK: - First run and connecting

    func testFirstLaunchAsksForSetupAndDialsNothing() {
        let h = ModelHarness(self)
        XCTAssertEqual(h.model.content.result, .needsSetup)
        XCTAssertEqual(h.model.strip.accessibilityLabel, "Add your Bambu printer")
        XCTAssertTrue(h.model.linkStatus.isEmpty)
        XCTAssertTrue(h.printers.clients.isEmpty)
    }

    func testAddingAPrinterDialsItWithTheAccessCode() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        let dial = try XCTUnwrap(link.dials.first)
        XCTAssertEqual(dial.host, "192.0.2.10")
        XCTAssertEqual(dial.port, 8883)
        XCTAssertEqual(dial.username, "bblp")
        XCTAssertEqual(dial.password, "a1b2c3d4")
        XCTAssertTrue(dial.clientID.hasPrefix("pg-app-700123-"), "the Python feed uses pg-feed-; a shared ID makes the printer drop one")
        XCTAssertEqual(h.model.linkStatus[x2d.serial], .connecting)
        XCTAssertEqual(h.model.content.result, .connecting)
        XCTAssertEqual(h.model.strip.accessibilityLabel, "Connecting to printer")
    }

    func testHandshakeSubscribesAndAsksForEverything() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        XCTAssertEqual(h.model.linkStatus[x2d.serial], .connecting, "a CONNACK only says the access code is right")
        XCTAssertEqual(link.subscriptions, ["device/20P9AJ5B0700123/report"])
        XCTAssertEqual(link.publishes.map(\.topic), ["device/20P9AJ5B0700123/request"])
        XCTAssertEqual(link.publishes.map(\.payload), [pushall])
        XCTAssertEqual(link.serials, [x2d.serial], "a certificate naming another printer is refused")
        XCTAssertEqual(h.model.content.result, .connecting, "connected but no report yet")
        link.report(Report.state("IDLE"))
        XCTAssertEqual(h.model.linkStatus[x2d.serial], .connected, "the printer talks, so the serial is right")
    }

    func testIncompletePrinterIsNotDialed() {
        let h = ModelHarness(self)
        var half = x2d
        half.accessCode = "  "
        h.model.saveSettings(SavedPrinters.empty.adding(half))
        XCTAssertTrue(h.printers.clients.isEmpty)
        XCTAssertEqual(h.model.content.result, .needsSetup)
    }

    func testSavedPrintersPersistInTheInjectedDefaults() {
        let h = ModelHarness(self)
        h.add(x2d, p1s)
        let reloaded = SavedPrinters.load(from: h.defaults)
        XCTAssertEqual(reloaded.printers.map(\.serial), [x2d.serial, p1s.serial])
        XCTAssertEqual(reloaded.printers.first?.accessCode, "a1b2c3d4")
    }

    // MARK: - Reports become the card and the menu bar

    func testReportBecomesTheCardAndMenuBar() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        let row = try XCTUnwrap(h.row(x2d.serial))
        XCTAssertEqual(row.state, "RUNNING")
        XCTAssertEqual(row.percent, 52)
        XCTAssertEqual(row.job, "Benchy")
        XCTAssertEqual(row.layer, 18)
        XCTAssertEqual(row.layerTotal, 29)
        XCTAssertEqual(row.remainingS, 84 * 60)
        XCTAssertNotNil(row.eta)
        XCTAssertEqual(h.model.strip.systemImage, "printer.fill")
        XCTAssertTrue(h.model.strip.title.contains("52%"), h.model.strip.title)
    }

    func testPartialReportsMergeIntoTheLastOne() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(["mc_percent": 53])
        let row = try XCTUnwrap(h.row(x2d.serial))
        XCTAssertEqual(row.percent, 53)
        XCTAssertEqual(row.job, "Benchy", "a delta keeps the job")
        XCTAssertEqual(row.layer, 18)
    }

    func testANewJobDropsTheOldLayerCount() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(["gcode_state": "RUNNING", "task_id": "t2", "subtask_name": "Next", "mc_percent": 1])
        let row = try XCTUnwrap(h.row(x2d.serial))
        XCTAssertEqual(row.job, "Next")
        XCTAssertNil(row.layer, "layer 18 belonged to the last job")
    }

    func testGarbageMessagesChangeNothing() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        for raw in ["", "not json", "[1,2,3]", #"{"print":"RUNNING"}"#, #"{"print":{}}"#, #"{"info":{"command":"get_version"}}"#] {
            link.send(Data(raw.utf8))
        }
        link.send(Data([0xFF, 0xFE, 0x00]))
        let row = try XCTUnwrap(h.row(x2d.serial))
        XCTAssertEqual(row.state, "RUNNING")
        XCTAssertEqual(row.percent, 52)
        XCTAssertEqual(row.job, "Benchy")
    }

    func testMenuBarShowsThePausedPrinterOverThePrintingOne() throws {
        let h = ModelHarness(self)
        let links = h.add(x2d, p1s)
        links.forEach { $0.accept() }
        links[0].report(Report.running())
        links[1].report(Report.running().merging(["gcode_state": "PAUSE"]))
        XCTAssertEqual(h.doc?.displayRow()?.id, p1s.serial)
        XCTAssertEqual(h.model.strip.systemImage, "pause.fill")
        XCTAssertEqual(h.doc?.printers.map(\.id), [x2d.serial, p1s.serial], "the list keeps saved order")
    }

    func testClickingAPrinterFocusesItAndRemembersTheChoice() throws {
        let h = ModelHarness(self)
        let links = h.add(x2d, p1s)
        links.forEach { $0.accept() }
        links[0].report(Report.running(minutesLeft: 30))
        links[1].report(Report.running(minutesLeft: 90))
        XCTAssertEqual(h.doc?.displayRow()?.id, x2d.serial, "finishing soonest")
        h.model.focusPrinter(p1s.serial)
        XCTAssertEqual(h.doc?.displayRow()?.id, p1s.serial)
        XCTAssertEqual(SavedPrinters.load(from: h.defaults).focusId, p1s.serial)
        XCTAssertEqual(links[0].disconnects, 0, "focus is not a settings change")
    }

    // MARK: - Losing the printer

    func testRejectedAccessCodeRetriesWithoutSearchingTheNetwork() async throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.drop("MQTT CONNACK 5")
        XCTAssertEqual(h.model.linkStatus[x2d.serial], .failed(reason: "MQTT CONNACK 5"))
        XCTAssertEqual(h.model.disconnectReason(for: x2d.serial), "MQTT CONNACK 5")
        XCTAssertEqual(h.model.content.result, .feedDown)
        XCTAssertEqual(h.model.strip.systemImage, "wifi.slash")
        let retried = await eventually { link.dials.count == 2 }
        XCTAssertTrue(retried, "backoff redials after a second")
        XCTAssertEqual(h.network.scans, 0, "the printer answered, so its IP is right")
        XCTAssertEqual(h.model.linkStatus[x2d.serial], .failed(reason: "MQTT CONNACK 5"), "stays failed through retries")
    }

    func testAPrinterSwitchedOffAtLaunchSleepsInTheMenuBar() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        XCTAssertEqual(h.model.strip.title, "…", "connecting")
        link.drop("connect timed out")
        XCTAssertEqual(h.model.content.result, .feedDown)
        XCTAssertEqual(h.model.strip.systemImage, "powersleep")
        XCTAssertEqual(h.model.strip.accessibilityLabel, "Can't reach printer")
    }

    func testAPrinterThatNeverAnsweredRanksBelowAnIdleOneUnlessItsCodeWasRejected() throws {
        let h = ModelHarness(self)
        let links = h.add(p1s, x2d)
        links[1].accept()
        links[1].report(Report.state("IDLE"))
        links[0].drop("connect timed out")
        XCTAssertEqual(h.row(p1s.serial)?.state, "OFFLINE")
        XCTAssertNil(h.row(p1s.serial)?.codeRejected)
        XCTAssertEqual(h.doc?.displayRow()?.id, x2d.serial, "the switched-off printer was saved first but sleeps")
        XCTAssertEqual(h.model.strip.systemImage, "printer")
        XCTAssertEqual(GlanceContent.strip(row: try XCTUnwrap(h.row(p1s.serial))).systemImage, "powersleep")

        links[0].drop("MQTT CONNACK 5")
        XCTAssertEqual(h.row(p1s.serial)?.codeRejected, true)
        XCTAssertEqual(h.doc?.displayRow()?.id, p1s.serial, "a rejected code ranks with idle, so saved order wins")
        XCTAssertEqual(h.model.strip.systemImage, "wifi.slash")
        XCTAssertNil(h.row(x2d.serial)?.codeRejected, "only offline rows carry it")
    }

    func testAnotherPrintersCertificateSaysWhichSerialAnswered() async throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.drop("serial mismatch 01P00A000000001")
        XCTAssertEqual(h.model.content.result, .feedDown)
        let detail = GlanceCopy.feedDownDetail(reason: h.model.disconnectReason(for: x2d.serial))
        XCTAssertEqual(detail, "The printer at this IP address has serial 01P00A000000001. Check the serial number and the IP address on the printer's LAN or Network page.")
        XCTAssertEqual(SetupFlow.failureMessage("serial mismatch 01P00A000000001", ip: x2d.ip), detail)
        let searched = await eventually { h.network.scans == 1 }
        XCTAssertTrue(searched, "the printer may have moved, so this one's IP is searched for")
    }

    func testDroppedPrinterKeepsItsProgressThroughTheGrace() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.drop("closed")
        XCTAssertEqual(h.model.linkStatus[x2d.serial], .failed(reason: "closed"))
        XCTAssertEqual(h.row(x2d.serial)?.state, "RUNNING", "30 s grace before Offline")
        XCTAssertEqual(h.row(x2d.serial)?.percent, 52)
    }

    func testReconnectingClearsTheFailure() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.drop("closed")
        link.accept()
        link.report(Report.state("IDLE"))
        XCTAssertEqual(h.model.linkStatus[x2d.serial], .connected)
        XCTAssertNil(h.model.disconnectReason(for: x2d.serial))
    }

    func testReconnectDuringTheSearchIsNotRedialed() async throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.drop("closed")
        link.accept()
        link.report(Report.state("IDLE"))
        let searched = await eventually { h.network.scans == 1 }
        XCTAssertTrue(searched)
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(link.dials.count, 1, "the search finished after the printer came back; a redial would drop it")
        XCTAssertEqual(h.model.linkStatus[x2d.serial], .connected)
    }

    func testPrinterThatMovedIsFoundAndItsNewAddressSaved() async throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        h.network.hits = [PrinterDiscovery.Hit(ip: "192.0.2.99", serial: x2d.serial.lowercased(), name: "X2D", model: "N6")]
        link.drop("ECONNREFUSED")
        let redialed = await eventually { link.dials.last?.host == "192.0.2.99" }
        XCTAssertTrue(redialed)
        XCTAssertEqual(h.network.scans, 1)
        XCTAssertEqual(h.model.settings.printers.first?.ip, "192.0.2.10", "not saved until it answers")
        link.accept()
        XCTAssertEqual(h.model.settings.printers.first?.ip, "192.0.2.99")
        XCTAssertEqual(SavedPrinters.load(from: h.defaults).printers.first?.ip, "192.0.2.99")
        XCTAssertEqual(h.printers.clients.count, 1, "adopting an IP is not a settings change")
        XCTAssertTrue(h.logText.contains("ip \(x2d.serial) 192.0.2.10 -> 192.0.2.99"))
    }

    func testANewAddressThatFailsIsNotSaved() async throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        h.network.hits = [PrinterDiscovery.Hit(ip: "192.0.2.99", serial: x2d.serial, name: "", model: "")]
        link.drop("connect timed out")
        let tried = await eventually { link.dials.last?.host == "192.0.2.99" }
        XCTAssertTrue(tried)
        link.drop("connect timed out")
        let back = await eventually { link.dials.last?.host == "192.0.2.10" }
        XCTAssertTrue(back, "a failed candidate reverts to the saved IP")
        XCTAssertEqual(SavedPrinters.load(from: h.defaults).printers.first?.ip, "192.0.2.10")
        XCTAssertEqual(h.network.scans, 1, "one search a minute at most")
    }

    func testEditingAPrinterPausesRediscovery() async throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        h.model.setRediscoverPausedSerial(" \(x2d.serial.lowercased()) ")
        h.network.hits = [PrinterDiscovery.Hit(ip: "192.0.2.99", serial: x2d.serial, name: "", model: "")]
        link.drop("closed")
        let retried = await eventually { link.dials.count == 2 }
        XCTAssertTrue(retried)
        XCTAssertEqual(h.network.scans, 1)
        XCTAssertEqual(link.dials.last?.host, "192.0.2.10", "the setup window owns this printer's IP while open")
    }

    func testSilentPrinterTimesOutAndIsSearchedFor() async throws {
        let h = ModelHarness(self, connectTimeout: .milliseconds(50))
        let link = try XCTUnwrap(h.add(x2d).first)
        let failed = await eventually { h.model.linkStatus[self.x2d.serial] == .failed(reason: "connect timed out") }
        XCTAssertTrue(failed)
        XCTAssertGreaterThanOrEqual(link.disconnects, 1, "the half-open socket is closed")
        let searched = await eventually { h.network.scans == 1 }
        XCTAssertTrue(searched)
    }

    // MARK: - A printer that sends no state

    /// An A1 or P1 sends its state only in answer to `pushall`. One that missed the first ask is asked again on
    /// `Pushall`'s schedule, with the same message on the same topic, until its state arrives.
    func testAPrinterThatMissedTheFirstAskIsAskedAgain() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        let start = Date()
        h.model.tick(now: start + 5)
        XCTAssertEqual(link.publishes.count, 1, "too soon to ask again")
        h.model.tick(now: start + 10)
        XCTAssertEqual(link.publishes.count, 2, "about 10 s after the first ask")
        XCTAssertEqual(h.logText.components(separatedBy: "no state from \(x2d.serial), asking again").count, 2, "logged once")
        h.model.tick(now: start + 35)
        XCTAssertEqual(link.publishes.count, 2, "then 30 s after that")

        link.report(Report.state("IDLE"))
        XCTAssertEqual(h.row(x2d.serial)?.state, "IDLE")
        XCTAssertNil(h.row(x2d.serial)?.awaitingState)
        for hours in [1.0, 24] { h.model.tick(now: start + hours * 3600) }
        XCTAssertEqual(link.publishes.map(\.topic), Array(repeating: "device/20P9AJ5B0700123/request", count: 2))
        XCTAssertEqual(link.publishes.map(\.payload), [pushall, pushall], "read-only: the same pushall, nothing else")
        XCTAssertEqual(h.logText.components(separatedBy: "asking again").count, 2)
    }

    /// A healthy printer is asked once per session, as before, however long the session lasts and whatever deltas
    /// follow; a silent one beside it backs off to every 5 minutes, and starts over on a new session.
    func testAPrinterThatSentItsStateIsNeverAskedAgain() throws {
        let h = ModelHarness(self)
        let links = h.add(x2d, p1s)
        links[0].answer()
        links[1].accept()
        let start = Date()
        var at: TimeInterval = 0
        for (i, gap) in [10.0, 30, 60, 120, 300, 300].enumerated() {
            at += gap
            h.model.tick(now: start + at - 1)
            XCTAssertEqual(links[1].publishes.count, i + 1, "not before \(gap) s")
            h.model.tick(now: start + at)
            XCTAssertEqual(links[1].publishes.count, i + 2, "after \(gap) s")
            links[0].report(["wifi_signal": "-50dBm", "mc_percent": 0])
        }
        h.model.tick(now: start + 24 * 3600)
        XCTAssertEqual(links[0].publishes.map(\.payload), [pushall], "answered the first ask, so never asked again")
        XCTAssertEqual(h.row(x2d.serial)?.state, "IDLE", "deltas without a state keep the last one")
        let asked = links[1].publishes.count
        XCTAssertEqual(asked, 8)

        links[1].drop("closed")
        h.model.tick(now: start + 48 * 3600)
        XCTAssertEqual(links[1].publishes.count, asked, "nothing while the link is down")
        links[1].accept()
        XCTAssertEqual(links[1].publishes.count, asked + 1, "a new session asks at CONNACK, as always")
        let again = Date()
        h.model.tick(now: again + 9)
        XCTAssertEqual(links[1].publishes.count, asked + 1, "and starts the schedule over")
        h.model.tick(now: again + 10)
        XCTAssertEqual(links[1].publishes.count, asked + 2)
        XCTAssertTrue(links.flatMap(\.publishes).allSatisfy { $0.payload == pushall })
    }

    /// Every connect and wake passes through CONNACK without a state for a moment. A healthy printer looks exactly as it
    /// did before asking again existed: its row and the menu bar don't move until its report.
    func testAHealthyPrinterLooksAsBeforeBetweenConnackAndItsReport() throws {
        let h = ModelHarness(self)
        let links = h.add(p1s, x2d)
        links[1].answer()
        let menuBar = h.model.strip
        let before = try XCTUnwrap(h.row(p1s.serial))
        XCTAssertEqual(GlanceContent.strip(row: before).systemImage, "powersleep")

        links[0].accept()
        XCTAssertEqual(h.row(p1s.serial), before, "a CONNACK alone changes nothing on its row")
        XCTAssertEqual(h.model.strip, menuBar, "the menu bar stays on the idle printer")
        h.model.tick(now: Date() + 5)
        XCTAssertEqual(h.row(p1s.serial), before)
        XCTAssertEqual(h.model.strip, menuBar)

        links[0].report(Report.state("IDLE"))
        XCTAssertEqual(h.row(p1s.serial)?.state, "IDLE")
        for hours in [1.0, 24] { h.model.tick(now: Date() + hours * 3600) }
        XCTAssertNil(h.row(p1s.serial)?.awaitingState)
        XCTAssertEqual(links[0].publishes.map(\.payload), [pushall], "asked once, as before")
    }

    /// A colleague's A1 mini showed Offline, "switched off", for good. Connected but with no state there is nothing
    /// to show, so it still reads Offline, but once it has been asked again it says why and asks to be looked at.
    /// Until then it looks as it always did, since every connect passes through CONNACK without a state.
    func testAConnectedPrinterThatSendsNoStateIsNotCalledSwitchedOff() throws {
        let h = ModelHarness(self)
        let links = h.add(p1s, x2d)
        links[1].answer()
        let switchedOff = "It may be switched off. If it's on, check Wi-Fi and the IP address."
        XCTAssertEqual(GlanceCopy.offlineDetail(h.row(p1s.serial), reason: h.model.disconnectReason(for: p1s.serial)), switchedOff, "not reached yet")
        let menuBar = h.model.strip

        links[0].accept()
        let start = Date()
        links[0].report(["wifi_signal": "-52dBm"])
        h.model.tick(now: start + 5)
        let waiting = try XCTUnwrap(h.row(p1s.serial))
        XCTAssertNil(waiting.awaitingState, "not asked again yet: as before")
        XCTAssertEqual(GlanceContent.strip(row: waiting).systemImage, "powersleep")
        XCTAssertEqual(GlanceCopy.offlineDetail(waiting, reason: h.model.disconnectReason(for: p1s.serial)), switchedOff)
        XCTAssertEqual(h.doc?.displayRow()?.id, x2d.serial)
        XCTAssertEqual(h.model.strip, menuBar, "the menu bar keeps the idle printer")

        h.model.tick(now: start + 10)
        XCTAssertEqual(links[0].publishes.count, 2, "asked again")
        let row = try XCTUnwrap(h.row(p1s.serial))
        XCTAssertEqual(row.state, "OFFLINE", "no state to show")
        XCTAssertEqual(row.awaitingState, true)
        XCTAssertNil(row.lastSeen)
        XCTAssertEqual(
            GlanceCopy.offlineDetail(row, reason: h.model.disconnectReason(for: p1s.serial)),
            "Connected, but the printer hasn't sent its status. Try restarting the printer."
        )
        XCTAssertEqual(GlanceContent.strip(row: row).systemImage, "wifi.slash", "something to look at, so no moon")
        XCTAssertEqual(h.doc?.displayRow()?.id, p1s.serial, "ranks with idle, so saved order wins")
        XCTAssertNil(h.row(x2d.serial)?.awaitingState, "only offline rows carry it")

        links[0].drop("closed")
        XCTAssertNil(h.row(p1s.serial)?.awaitingState, "the link is down")
        XCTAssertEqual(GlanceCopy.offlineDetail(h.row(p1s.serial), reason: "closed"), switchedOff)
    }

    // MARK: - Changing printers

    func testAddingAPrinterKeepsTheOthersConnected() throws {
        let h = ModelHarness(self)
        let printing = try XCTUnwrap(h.add(x2d).first)
        printing.accept()
        printing.report(Report.running())
        let added = try XCTUnwrap(h.add(p1s).last)
        XCTAssertEqual(printing.disconnects, 0)
        XCTAssertTrue(h.printers.latest(x2d.serial) === printing)
        XCTAssertEqual(h.printers.clients.count, 2)
        XCTAssertEqual(h.model.linkStatus[x2d.serial], .connected)
        added.accept()
        added.report(Report.state("IDLE"))
        XCTAssertEqual(h.row(x2d.serial)?.state, "RUNNING", "the printing printer kept its report")
        XCTAssertFalse(h.notifications.titles().contains("Lost connection to X2D"))
    }

    /// A report rebuilds only its own printer's row; the tick rebuilds the rest.
    func testAReportLeavesTheOtherPrintersRowsAsTheyWere() throws {
        let h = ModelHarness(self)
        let links = h.add(x2d, p1s)
        links.forEach { $0.accept() }
        links[0].report(Report.running())
        links[1].report(Report.state("IDLE"))
        let before = h.row(x2d.serial)
        links[1].report(["mc_percent": 3])
        XCTAssertEqual(h.row(x2d.serial), before)
        XCTAssertEqual(h.row(p1s.serial)?.percent, 3)
    }

    func testRenamingAPrinterKeepsItsConnection() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        var renamed = x2d
        renamed.name = "Voyager"
        h.model.saveSettings(h.model.settings.replacing(renamed, serial: x2d.serial))
        XCTAssertEqual(link.disconnects, 0)
        XCTAssertEqual(h.row(x2d.serial)?.name, "Voyager")
        XCTAssertEqual(h.row(x2d.serial)?.state, "RUNNING")
    }

    func testANewAddressReplacesThatConnectionWithoutALostConnectionNotice() throws {
        let h = ModelHarness(self)
        let links = h.add(x2d, p1s)
        links.forEach { $0.accept() }
        links[0].report(Report.running())
        var moved = x2d
        moved.ip = "192.0.2.50"
        h.model.saveSettings(h.model.settings.replacing(moved, serial: x2d.serial))
        XCTAssertEqual(links[0].disconnects, 1)
        XCTAssertNil(links[0].onMessage, "a late message from the old socket goes nowhere")
        XCTAssertNil(links[0].onDisconnect)
        XCTAssertEqual(links[1].disconnects, 0)
        XCTAssertEqual(h.printers.latest(x2d.serial)?.dials.first?.host, "192.0.2.50")
        links[1].report(Report.state("IDLE"))
        XCTAssertEqual(h.row(x2d.serial)?.state, "OFFLINE", "no report on the new connection yet")
        XCTAssertFalse(h.notifications.titles().contains("Lost connection to X2D"), "the user moved it")
    }

    func testSavingAgainRedialsAFailingPrinter() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.drop("MQTT CONNACK 5")
        XCTAssertEqual(link.dials.count, 1)
        h.model.saveSettings(h.model.settings)
        XCTAssertEqual(link.dials.count, 2, "Connect in the setup window is a fresh try")
        XCTAssertEqual(h.model.linkStatus[x2d.serial], .connecting)
    }

    func testRemovingAPrintingPrinterCancelsItsNoticesAndForgetsIt() throws {
        let h = ModelHarness(self)
        let links = h.add(x2d, p1s)
        links.forEach { $0.accept() }
        links[0].report(Report.running(minutesLeft: 84))
        XCTAssertTrue(h.model.historyRows.contains { $0.serial == x2d.serial && $0.isOpen })
        h.model.removePrinter(serial: x2d.serial)
        XCTAssertTrue(h.notifications.cancelled.contains("pg.comingoff.\(x2d.serial).t1"), "finishing soon would still fire")
        XCTAssertTrue(h.notifications.cancelled.contains("pg.finish.\(x2d.serial)"), "a finish held for the morning")
        XCTAssertFalse(h.model.historyRows.contains { $0.serial == x2d.serial && $0.isOpen }, "it would never close")
        XCTAssertEqual(links[1].disconnects, 0)
    }

    func testRemovingAPrinterStopsWatchingIt() throws {
        let h = ModelHarness(self)
        let links = h.add(x2d, p1s)
        links.forEach { $0.accept() }
        links.forEach { $0.report(Report.running()) }
        h.model.removePrinter(serial: p1s.serial)
        XCTAssertEqual(links[1].disconnects, 1)
        XCTAssertEqual(h.model.settings.printers.map(\.serial), [x2d.serial])
        XCTAssertNil(h.model.linkStatus[p1s.serial])
        h.model.removePrinter(serial: x2d.serial)
        XCTAssertEqual(h.model.content.result, .needsSetup)
    }

    func testRelaunchReconnectsToSavedPrinters() throws {
        let h = ModelHarness(self, saved: SavedPrinters(printers: [x2d, p1s], focusId: p1s.serial))
        XCTAssertEqual(h.model.settings.focusId, p1s.serial)
        h.model.saveSettings(h.model.settings)
        XCTAssertNotNil(h.printers.latest(x2d.serial))
        XCTAssertNotNil(h.printers.latest(p1s.serial))
    }

    // MARK: - Notifications

    func testFirstPrintAsksForNotificationPermissionOnce() async throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(Report.running(percent: 53))
        let asked = await eventually { h.notifications.permissionRequests == 1 }
        XCTAssertTrue(asked)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(h.notifications.permissionRequests, 1)
    }

    func testFinishedPrintNotifiesWithThePrinter() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(Report.state("FINISH"))
        let finish = try XCTUnwrap(h.notifications.posted.first { $0.title == "X2D finished" })
        XCTAssertEqual(finish.id, "pg.finish.\(x2d.serial)")
        XCTAssertEqual(finish.subtitle, "Benchy")
        XCTAssertEqual(finish.body, "Ready to take off the plate.")
        XCTAssertEqual(finish.serial, x2d.serial, "clicking it opens the card on this printer")
        XCTAssertEqual(finish.thread, x2d.serial, "each printer stacks on its own")
        XCTAssertNil(finish.fireIn)
        XCTAssertNil(finish.calendar, "Quiet Hours is off")
    }

    func testPauseNotificationSaysWhyAndGivesTheCode() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(["gcode_state": "PAUSE", "hms": [["attr": 0x0700_2000, "code": 0x0002_0001]]])
        let pause = try XCTUnwrap(h.notifications.posted.first { $0.title == "X2D paused" })
        XCTAssertEqual(pause.subtitle, "Benchy · 52%")
        XCTAssertEqual(pause.body, "Filament ran out in AMS A, slot 1.", "the card has the code and Look up")
    }

    /// An X2D sent an unexplained HMS code with a print_error we explain. The alert names the
    /// explained one, not the first.
    func testPauseNotificationExplainsWhicheverCodeHasAReason() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report([
            "gcode_state": "PAUSE",
            "hms": [["attr": 0x0503_0000, "code": 0x0003_0027]],
            "print_error": 0x0500_8062,
        ])
        let pause = try XCTUnwrap(h.notifications.posted.first { $0.title == "X2D paused" })
        XCTAssertEqual(pause.body, "The build plate is missing or out of place.")
    }

    func testPauseWithAnUnknownCodeGivesTheCode() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(["gcode_state": "PAUSE", "hms": [["attr": 0x0503_0000, "code": 0x0003_0027]]])
        let pause = try XCTUnwrap(h.notifications.posted.first { $0.title == "X2D paused" })
        XCTAssertEqual(pause.body, "Error 0503-0000-0003-0027")
    }

    /// A pause made on the printer or in an app comes with no code on the owner's printers.
    func testAPauseWithNoCodeSaysItWasProbablyPausedByHand() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(Report.state("PAUSE"))
        let pause = try XCTUnwrap(h.notifications.posted.first { $0.title == "X2D paused" })
        XCTAssertEqual(pause.body, "The printer reported no problem. It was probably paused on the printer or in an app.")
        XCTAssertEqual(h.model.historyRows.first?.pauses, [""])
    }

    /// Listed while printing, seconds before the pause: new with the stop, so it explains it. (A message that stood a
    /// minute is `BambuSnapshotTests`' job: the model reads the real clock.)
    func testAMessageListedJustBeforeThePauseExplainsIt() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running().merging(["hms": [["attr": 0x0700_2000, "code": 0x0002_0001]]]))
        link.report(Report.state("PAUSE"))
        let pause = try XCTUnwrap(h.notifications.posted.first { $0.title == "X2D paused" })
        XCTAssertEqual(pause.body, "Filament ran out in AMS A, slot 1.")
        XCTAssertEqual(h.model.historyRows.first?.pauses, ["0700-2000-0002-0001"])
    }

    /// Already paused when PrintGlance first hears from it: no way to tell a standing message, so the first one shows.
    func testAPrinterFirstSeenPausedShowsItsFirstMessage() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running().merging(["gcode_state": "PAUSE", "hms": [["attr": 0x0500_0200, "code": 0x0003_000A]]]))
        let row = try XCTUnwrap(h.row(x2d.serial))
        XCTAssertEqual(row.hmsCode, "0500-0200-0003-000A")
        XCTAssertEqual(GlanceContent.codeLines(row).map(\.code), ["0500-0200-0003-000A"])
        XCTAssertNil(h.notifications.posted.first { $0.title == "X2D paused" }, "not a pause PrintGlance saw happen")
    }

    func testResumingTakesThePauseOutOfNotificationCenter() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        let beforePause = h.notifications.removed.count
        link.report(["gcode_state": "PAUSE", "print_error": 0x0500_8062])
        XCTAssertNotNil(h.notifications.posted.first { $0.id == "pg.pause.\(x2d.serial)" })
        XCTAssertFalse(h.notifications.removed.dropFirst(beforePause).contains("pg.pause.\(x2d.serial)"))
        let beforeResume = h.notifications.removed.count
        link.report(Report.running(percent: 53))
        XCTAssertTrue(h.notifications.removed.dropFirst(beforeResume).contains("pg.pause.\(x2d.serial)"))
    }

    func testFailedPrintNotifies() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(["gcode_state": "FAILED", "print_error": 0x0300_806E])
        let fail = try XCTUnwrap(h.notifications.posted.first { $0.title == "X2D failed" })
        XCTAssertEqual(fail.subtitle, "Benchy · 52%")
        XCTAssertEqual(fail.body, "The nozzle overheated. Turn the printer off and have it checked.")
    }

    func testTurnedOffNotificationsStayOffAndAreSaved() throws {
        let h = ModelHarness(self)
        h.model.notifyPrefs.finish = false
        h.model.notifyPrefs.comingOff = false
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(Report.state("FINISH"))
        XCTAssertFalse(h.notifications.titles().contains("X2D finished"))
        XCTAssertFalse(h.notifications.titles().contains("X2D finishing soon"))
        XCTAssertFalse(PrintNotifyPrefs.load(h.defaults).finish)
    }

    func testFinishingSoonIsScheduledAndCanceledByPause() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running(minutesLeft: 84))
        let soon = try XCTUnwrap(h.notifications.posted.first { $0.title == "X2D finishing soon" })
        let id = "pg.comingoff.\(x2d.serial).t1"
        XCTAssertEqual(soon.id, id)
        XCTAssertEqual(soon.fireIn, 74 * 60, "10 minutes before the end")
        XCTAssertEqual(soon.subtitle, "Benchy")
        XCTAssertEqual(soon.body, "About 10 minutes left.")
        let cancelledBefore = h.notifications.cancelled.count
        link.report(["gcode_state": "PAUSE"])
        XCTAssertEqual(h.notifications.cancelled.dropFirst(cancelledBefore).first, id)
        XCTAssertEqual(h.notifications.posted.filter { $0.id == id }.count, 1)
    }

    /// The printer's minutes ran fast: it says 10 minutes left while the notice is still a minute
    /// away. The notice comes now, in place of the one on its way.
    func testFinishingSoonComesWhenTheLeadTimeIsReachedEarly() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running(minutesLeft: 11))
        let id = "pg.comingoff.\(x2d.serial).t1"
        XCTAssertEqual(h.notifications.posted.filter { $0.id == id }.map(\.fireIn), [60])
        let cancelledBefore = h.notifications.cancelled.count
        link.report(Report.running(minutesLeft: 10))
        XCTAssertEqual(Array(h.notifications.cancelled.dropFirst(cancelledBefore)), [id], "the one on its way is taken back")
        let soon = h.notifications.posted.filter { $0.id == id }
        XCTAssertEqual(soon.map(\.fireIn), [60, nil], "and replaced by one now")
        XCTAssertEqual(soon.last?.body, "About 10 minutes left.")
        link.report(Report.running(minutesLeft: 9))
        XCTAssertEqual(h.notifications.posted.filter { $0.id == id }.count, 2, "once")
    }

    func testTurningOffFinishingSoonCancelsTheScheduledNotice() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running(minutesLeft: 84))
        let id = "pg.comingoff.\(x2d.serial).t1"
        h.model.notifyPrefs.comingOff = false
        XCTAssertEqual(h.notifications.cancelled.last, id)
        link.report(Report.running(minutesLeft: 83))
        XCTAssertEqual(h.notifications.posted.filter { $0.id == id }.count, 1, "off stays off")
        h.model.notifyPrefs.comingOff = true
        link.report(Report.running(minutesLeft: 82))
        XCTAssertEqual(h.notifications.posted.filter { $0.id == id }.last?.fireIn, 72 * 60, "on again, it is scheduled anew")
    }

    func testTurningOffPrintFinishedDropsAFinishHeldForTheMorning() throws {
        let h = ModelHarness(self)
        h.add(x2d)
        h.model.notifyPrefs.finish = false
        XCTAssertEqual(h.notifications.cancelled, ["pg.finish.\(x2d.serial)"])
    }

    func testANewPrintDropsAFinishHeldForTheMorning() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(Report.state("FINISH"))
        let before = h.notifications.cancelled.count
        link.report(Report.running(task: "t2"))
        XCTAssertTrue(h.notifications.cancelled.dropFirst(before).contains("pg.finish.\(x2d.serial)"))
        XCTAssertTrue(h.notifications.removed.contains("pg.finish.\(x2d.serial)"), "and the delivered one")
    }

    /// The printer names the next job while it still says Finished. That must not use up the
    /// job's notice.
    func testFinishingSoonComesForAPrintStartedWhileWatching() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running(minutesLeft: 84))
        link.report(Report.state("FINISH"))
        link.report(Report.state("FINISH", task: "t2"))
        link.report(Report.running(minutesLeft: 116, task: "t2"))
        let soon = h.notifications.posted.filter { $0.title == "X2D finishing soon" }
        XCTAssertEqual(soon.map(\.id), ["pg.comingoff.\(x2d.serial).t1", "pg.comingoff.\(x2d.serial).t2"])
        XCTAssertEqual(soon.last?.fireIn, 106 * 60)
    }

    func testLeadTimeMovesTheFinishingSoonNotice() throws {
        let h = ModelHarness(self)
        h.model.notifyPrefs.comingOffLead = 30
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running(minutesLeft: 84))
        XCTAssertEqual(h.notifications.posted.first { $0.title == "X2D finishing soon" }?.fireIn, 54 * 60)
        XCTAssertEqual(PrintNotifyPrefs.load(h.defaults).comingOffLead, 30)
    }

    /// The printer's time left ends with the last layer; the app adds what it learned the printer
    /// runs past it, so the card and the finishing-soon notice aim at Finished.
    func testLearnedLatenessMovesTheFinishTimeAndTheNotice() throws {
        let h = ModelHarness(self)
        var learned = Overrun()
        learned.late[x2d.serial] = [280, 300, 320]
        learned.save(h.defaults)
        h.relaunch()
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running(minutesLeft: 84))
        XCTAssertEqual(h.row(x2d.serial)?.remainingS, 84 * 60 + 300)
        XCTAssertEqual(h.notifications.posted.first { $0.title == "X2D finishing soon" }?.fireIn, 74 * 60 + 300)
    }

    func testLowFilamentNotifiesOncePerSpoolAndJob() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running().merging(Report.ams(remain: 15)))
        link.report(Report.running(percent: 53).merging(Report.ams(remain: 14)))
        let low = h.notifications.posted.filter { $0.title == "X2D low on filament" }
        XCTAssertEqual(low.count, 1)
        XCTAssertEqual(low.first?.subtitle, "Benchy")
        XCTAssertEqual(low.first?.body, "PLA Matte in A1 is at 15%.")
        XCTAssertEqual(low.first?.id, "filament.\(x2d.serial)|A1|t1")
        XCTAssertNotNil(h.defaults.data(forKey: FilamentAlert.defaultsKey), "survives a relaunch mid-print")
    }

    func testLowFilamentOffSendsNothing() throws {
        let h = ModelHarness(self)
        h.model.notifyPrefs.lowFilament = false
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running().merging(Report.ams(remain: 15)))
        XCTAssertFalse(h.notifications.titles().contains("X2D low on filament"))
        h.model.notifyPrefs.lowFilament = true
        link.report(Report.running(percent: 53).merging(Report.ams(remain: 14)))
        XCTAssertTrue(h.notifications.titles().contains("X2D low on filament"), "turned on during the print, it still warns once")
    }

    func testFallingSpoolMarksTheBarAndNotifiesOnce() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        // A point of spool per percent of an 8-hour print, 125 g an hour: empty at 30%.
        for p in 10...19 {
            link.report(Report.running(percent: p, minutesLeft: (100 - p) * 5).merging(Report.ams(remain: 30 - p)))
        }
        let runout = try XCTUnwrap(h.row(x2d.serial)?.runout)
        XCTAssertTrue((29...30).contains(runout.percent), "\(runout.percent)")
        XCTAssertEqual(runout.tray, "A1")
        XCTAssertEqual(runout.name, "PLA Matte")
        let notices = h.notifications.posted.filter { $0.title == "X2D may run out of filament" }
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(notices.first?.subtitle, "Benchy")
        XCTAssertTrue(notices.first?.body.hasPrefix("PLA Matte in A1 may run out") == true, notices.first?.body ?? "")
        XCTAssertNotNil(h.defaults.data(forKey: RunoutTracker.defaultsKey), "survives a relaunch mid-print")
    }

    /// A paused or failed notice with a code carries it next to the serial and gets the Look Up button.
    func testNoticesWithAnErrorCodeOfferLookUp() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(["gcode_state": "PAUSE", "hms": [["attr": 0x0700_2000, "code": 0x0002_0001]]])
        let pause = try XCTUnwrap(h.notifications.posted.first { $0.title == "X2D paused" })
        XCTAssertEqual(pause.category, PrintNotifyAlert.lookUpCategory)
        XCTAssertEqual(pause.userInfo, ["serial": x2d.serial, "code": "0700-2000-0002-0001"])

        link.report(Report.running(percent: 53).merging(["hms": [[String: Any]]()]))
        link.report(["gcode_state": "FAILED", "print_error": 0x0300_806E])
        let fail = try XCTUnwrap(h.notifications.posted.first { $0.title == "X2D failed" })
        XCTAssertEqual(fail.category, PrintNotifyAlert.lookUpCategory)
        XCTAssertEqual(fail.userInfo, ["serial": x2d.serial, "code": "0300-806E"])

        XCTAssertEqual(GlanceModel.lookUpCategory().identifier, PrintNotifyAlert.lookUpCategory)
        XCTAssertEqual(GlanceModel.lookUpCategory().actions.map(\.identifier), [PrintNotifyAlert.lookUpAction])
    }

    func testNoticesWithoutAnErrorCodeHaveNoButtons() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running())
        link.report(Report.state("PAUSE"))
        link.report(Report.running(percent: 53))
        link.report(Report.state("FINISH"))
        let posted = h.notifications.posted.filter { ["X2D paused", "X2D finished", "X2D finishing soon"].contains($0.title) }
        XCTAssertEqual(Set(posted.map(\.title)), ["X2D paused", "X2D finished", "X2D finishing soon"])
        for n in posted {
            XCTAssertEqual(n.category, "", n.title)
            XCTAssertEqual(n.userInfo, ["serial": x2d.serial], n.title)
        }
    }

    func testClickedNotificationPicksTheCardOnce() {
        let h = ModelHarness(self)
        _ = h.add(p1s)
        var presentations = 0
        h.model.presentNotificationCard = { presentations += 1 }
        h.model.notificationClicked(serial: "removed")
        XCTAssertEqual(presentations, 0)
        h.model.notificationClicked(serial: p1s.serial)
        XCTAssertEqual(presentations, 1)
        XCTAssertEqual(h.model.takePendingSelection(), p1s.serial)
        XCTAssertNil(h.model.takePendingSelection())
    }

    func testNotificationsOffIsRead() async {
        let h = ModelHarness(self)
        h.notifications.denied = true
        h.model.refreshNotificationStatus()
        let off = await eventually { h.model.notificationsOff }
        XCTAssertTrue(off)
    }

    // MARK: - History

    func testFinishedPrintIsLoggedAndSurvivesARelaunch() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running(percent: 0))
        link.report(Report.running())
        XCTAssertEqual(h.model.historyRows.first?.outcome, nil, "open while printing")
        XCTAssertEqual(h.model.historyRows.first?.sawStart, true, "seen from 0%")
        link.report(Report.state("FINISH"))
        let row = try XCTUnwrap(h.model.historyRows.first)
        XCTAssertEqual(row.job, "Benchy")
        XCTAssertEqual(row.outcome, JobLog.outcomeOK)
        XCTAssertNotNil(row.endedAt)
        XCTAssertNotNil(h.model.occupancyEndedAt, "the menu bar can say how long ago")
        let finished = try XCTUnwrap(h.row(x2d.serial))
        XCTAssertEqual(h.model.occupancyStartedAt(for: finished), row.startAt, "the card can say how long it took")
        XCTAssertEqual(h.model.strip.title, "0m ago")
        h.relaunch()
        XCTAssertEqual(h.model.historyRows.map(\.job), ["Benchy"])
        XCTAssertEqual(h.model.historyRows.map(\.outcome), [JobLog.outcomeOK])
        XCTAssertEqual(h.model.historyRows.first?.endedAt?.timeIntervalSince1970 ?? 0, row.endedAt!.timeIntervalSince1970, accuracy: 1)
    }

    func testSleepKeepsTheCardButOnlyAFreshActiveStateRestartsTiming() throws {
        let h = ModelHarness(self)
        let links = h.add(x2d, p1s)
        for link in links { link.answer(Report.running(percent: 0)) }
        h.model.prepareForSleep()
        h.model.reconnectAfterWake()
        links.forEach { $0.accept() }
        h.model.tick()
        links[1].report(Report.running())
        links[0].report(Report.ams(remain: 70))
        XCTAssertEqual(h.row(x2d.serial)?.state, "RUNNING", "still showing the old row during the wake grace")
        links.forEach { $0.report(Report.state("FINISH")) }

        let missed = try XCTUnwrap(h.model.historyRows.first { $0.serial == x2d.serial })
        XCTAssertEqual(missed.outcome, JobLog.outcomeOK)
        XCTAssertNil(missed.endedAt)
        XCTAssertNil(missed.duration)
        XCTAssertNil(h.model.occupancyEndedAt(for: try XCTUnwrap(h.row(x2d.serial))))
        XCTAssertNotNil(h.model.historyRows.first { $0.serial == p1s.serial }?.duration)
        XCTAssertEqual(h.notifications.titles().filter { $0 == "X2D finished" }.count, 1)
    }

    func testAPrintThatFinishedWhileOfflineStillNotifiesWithoutAnEndTime() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.answer(Report.running(percent: 0))
        link.report(["gcode_state": ""])
        XCTAssertEqual(h.row(x2d.serial)?.state, "OFFLINE")
        link.report(Report.state("FINISH"))
        let alerts = h.notifications.posted.filter { !$0.id.hasPrefix("pg.comingoff.") }
        XCTAssertEqual(alerts.map(\.title), ["Lost connection to X2D", "X2D finished"])
        XCTAssertTrue(h.notifications.removed.contains("pg.offline.\(x2d.serial)"))
        XCTAssertEqual(h.model.historyRows.first?.outcome, JobLog.outcomeOK)
        XCTAssertNil(h.model.historyRows.first?.endedAt)
        XCTAssertNil(h.model.occupancyEndedAt)
    }

    func testHistoryRecoveryRetriesTheBackupAndLogsNoPrintDetails() throws {
        let h = ModelHarness(self)
        let fm = FileManager.default
        let original = Data(#"""
        {"rows":[{"serial":"private-id","job":"Private job","startAt":"broken"},
                 {"serial":"s","name":"P","jobId":"earlier","startAt":"2026-11-01T10:00:00Z","outcome":"ok"}]}
        """#.utf8)
        try original.write(to: h.jobsURL)
        h.relaunch()
        XCTAssertEqual(h.model.historyRows.map(\.jobId), ["earlier"])
        XCTAssertTrue(h.logText.contains("jobs.json: skipped 1 unreadable print"))
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: h.dir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: h.dir.path) }
        link.report(Report.running(task: "new"))
        link.report(Report.state("FINISH", task: "new"))
        XCTAssertEqual(try Data(contentsOf: h.jobsURL), original, "no replacement without a backup")
        XCTAssertTrue(h.logText.contains("Couldn't back up the damaged history"))
        XCTAssertEqual(h.logText.components(separatedBy: "jobs.json: ").count - 1, 2, "one load warning and one write failure")

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: h.dir.path)
        link.report(Report.state("FINISH", task: "new"))
        XCTAssertEqual(try Data(contentsOf: h.jobsURL.appendingPathExtension("bad")), original)
        XCTAssertTrue(h.logText.contains("jobs.json: saved original as jobs.json.bad"))
        XCTAssertFalse(h.logText.contains("Private job"))
        XCTAssertFalse(h.logText.contains("private-id"))
        h.relaunch()
        XCTAssertEqual(h.model.historyRows.map(\.jobId), ["new", "earlier"])
        XCTAssertEqual(h.model.historyRows.map(\.outcome), ["ok", "ok"])
    }

    func testAReadFailureNeverReplacesValidHistoryEvenIfAccessReturns() throws {
        let h = ModelHarness(self)
        let original = Data(#"{"rows":[{"serial":"s","name":"P","jobId":"saved","startAt":"2026-11-01T10:00:00Z"}]}"#.utf8)
        try original.write(to: h.jobsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: h.jobsURL.path)
        h.relaunch()
        var unreadable = JobLog.load(from: h.jobsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: h.jobsURL.path)
        XCTAssertThrowsError(try unreadable.save(to: h.jobsURL))
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running(task: "new"))
        XCTAssertEqual(h.model.historyRows.map(\.jobId), ["new"], "tracking still works in memory")
        link.report(Report.state("FINISH", task: "new"))
        h.model.clearHistory()
        XCTAssertEqual(h.logText.components(separatedBy: "jobs.json: ").count - 1, 1)
        XCTAssertTrue(h.logText.contains("couldn't read history"))
        XCTAssertEqual(try Data(contentsOf: h.jobsURL), original)
        h.relaunch()
        XCTAssertEqual(h.model.historyRows.map(\.jobId), ["saved"])
    }

    func testClearingHistoryForgetsPastPrintsOnDisk() throws {
        let h = ModelHarness(self)
        let links = h.add(x2d, p1s)
        links.forEach { $0.accept() }
        links[0].report(Report.running())
        links[0].report(Report.state("FINISH"))
        links[1].report(Report.running(job: "Gears", task: "t9"))
        XCTAssertEqual(h.model.historyRows.count, 2)
        XCTAssertEqual(h.model.strip.systemImage, "printer.fill", "the running printer has the menu bar")

        h.model.clearHistory()
        XCTAssertEqual(h.model.historyRows.map(\.job), ["Gears"], "the print in progress stays")
        XCTAssertNil(h.model.occupancyEndedAt(for: try XCTUnwrap(h.row(x2d.serial))))
        h.relaunch()
        XCTAssertEqual(h.model.historyRows.map(\.job), ["Gears"])
    }

    func testExportWritesCSV() throws {
        let h = ModelHarness(self)
        let link = try XCTUnwrap(h.add(x2d).first)
        link.accept()
        link.report(Report.running(job: "Bracket, left"))
        link.report(Report.state("FAILED"))
        let url = h.dir.appendingPathComponent("out.csv")
        h.model.exportHistory(to: url)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.first, "started,ended,duration_min,printer,job,filament,outcome")
        XCTAssertTrue(lines.last?.hasSuffix(#",X2D,"Bracket, left",,fail"#) == true, String(lines.last ?? ""))
    }
}
