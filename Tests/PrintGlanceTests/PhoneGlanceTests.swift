import XCTest
@testable import PrintGlance

/// The iPhone app and widget: one look at the printer, the shared status, and what the widget says.
@MainActor
final class PhoneGlanceTests: XCTestCase {
    private let gb = Locale(identifier: "en_GB")
    private var gmt: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "GMT")!
        return c
    }

    /// Saturday 2026-08-22 14:02 GMT.
    private let fetched = Date(timeIntervalSince1970: 1_787_407_320)
    private let pushall = #"{"pushing":{"command":"pushall","sequence_id":"0"}}"#

    // MARK: One look

    private func fetching(
        _ settings: PrinterSettings = .x2d(),
        timeout: Duration = .seconds(8)
    ) async -> (FakeMQTT, Task<PrinterFetch.Outcome, Never>) {
        let client = FakeMQTT()
        let task = Task { await PrinterFetch.fetch(settings, client: client, timeout: timeout) }
        let dialed = await eventually { !client.dials.isEmpty }
        XCTAssertTrue(dialed, "the fetch dials the printer")
        return (client, task)
    }

    func testOneLookAsksForAFullReportAndHangsUp() async {
        let (client, task) = await fetching()
        XCTAssertEqual(client.dials.first?.host, "192.0.2.10")
        XCTAssertEqual(client.dials.first?.port, 8883)
        XCTAssertEqual(client.dials.first?.username, "bblp")
        XCTAssertEqual(client.dials.first?.password, "a1b2c3d4")
        let id = client.dials.first?.clientID ?? ""
        XCTAssertTrue(id.hasPrefix("pg-phone-700123-"), "its own ID, so it never knocks the Mac or the feed off: \(id)")
        XCTAssertFalse(id.contains("a1b2c3d4"))

        client.accept()
        XCTAssertEqual(client.subscriptions, ["device/20P9AJ5B0700123/report"])
        XCTAssertEqual(client.publishes.map(\.topic), ["device/20P9AJ5B0700123/request"])
        XCTAssertEqual(client.publishes.map(\.payload), [pushall], "read-only: pushall is the only publish")

        client.report(Report.running())
        guard case let .printer(row) = await task.value else { return XCTFail("expected a printer") }
        XCTAssertEqual(row.state, "RUNNING")
        XCTAssertEqual(row.percent, 52)
        XCTAssertEqual(row.remainingS, 84 * 60)
        XCTAssertEqual(row.name, "X2D")
        XCTAssertEqual(client.disconnects, 1)
        XCTAssertNil(client.onMessage, "a late report can't reach a finished fetch")
    }

    func testOneLookWaitsForAReportWithAState() async {
        let (client, task) = await fetching()
        client.accept()
        client.send(Data("not json".utf8))
        client.report(["mc_percent": 60])
        XCTAssertEqual(client.disconnects, 0, "a delta without a state isn't the full report")
        client.report(Report.state("RUNNING"))
        guard case let .printer(row) = await task.value else { return XCTFail("expected a printer") }
        XCTAssertEqual(row.percent, 60, "deltas before the full report merge in")
    }

    /// An idle A1 or P1 that missed the first ask sends no state until asked again, so the look asks once more half
    /// way through its wait, with the same pushall.
    func testALookAsksOnceMoreWhenThePrinterSendsNoState() async {
        let (client, task) = await fetching(timeout: .seconds(1))
        client.accept()
        client.report(["wifi_signal": "-52dBm"])
        let askedAgain = await eventually { client.publishes.count == 2 }
        XCTAssertTrue(askedAgain, "half way through the wait")
        client.report(Report.state("IDLE"))
        guard case let .printer(row) = await task.value else { return XCTFail("expected a printer") }
        XCTAssertEqual(row.state, "IDLE")
        XCTAssertEqual(client.publishes.map(\.topic), ["device/20P9AJ5B0700123/request", "device/20P9AJ5B0700123/request"])
        XCTAssertEqual(client.publishes.map(\.payload), [pushall, pushall], "read-only: pushall is the only publish")
    }

    func testALookAsksTwiceAtMostThenTimesOut() async {
        let (client, task) = await fetching(timeout: .milliseconds(600))
        client.accept()
        let outcome = await task.value
        XCTAssertEqual(outcome, .failed("connect timed out"))
        XCTAssertEqual(client.publishes.map(\.payload), [pushall, pushall])
    }

    func testALookThatGetsItsStateAsksOnce() async throws {
        let (client, task) = await fetching(timeout: .milliseconds(200))
        client.answer()
        guard case .printer = await task.value else { return XCTFail("expected a printer") }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(client.publishes.map(\.payload), [pushall], "the state came, so no second ask")
    }

    func testRejectedCodeEndsTheLookWithTheReason() async {
        let (client, task) = await fetching()
        client.drop("MQTT CONNACK 5")
        let outcome = await task.value
        XCTAssertEqual(outcome, .failed("MQTT CONNACK 5"))
        XCTAssertEqual(client.disconnects, 1)
    }

    func testSilentPrinterTimesOut() async {
        let (client, task) = await fetching(timeout: .milliseconds(50))
        let outcome = await task.value
        XCTAssertEqual(outcome, .failed("connect timed out"))
        XCTAssertEqual(client.disconnects, 1)
    }

    func testIncompletePrinterIsNotDialed() async {
        let client = FakeMQTT()
        let outcome = await PrinterFetch.fetch(.x2d(code: ""), client: client)
        XCTAssertEqual(outcome, .failed(nil))
        XCTAssertTrue(client.dials.isEmpty)
    }

    func testEveryPrinterIsAskedAtOnce() async {
        var clients = [FakeMQTT(), FakeMQTT()]
        let made = clients
        let p1s = PrinterSettings(ip: "192.0.2.12", serial: "01P00A000000001", accessCode: "c0de", name: "P1S")
        let task = Task { await PrinterFetch.fetchAll([.x2d(), p1s], makeClient: { clients.removeFirst() }) }
        let dialed = await eventually { made.allSatisfy { !$0.dials.isEmpty } }
        XCTAssertTrue(dialed, "both dial before either answers")
        made[0].accept()
        made[0].report(Report.running())
        made[1].drop("MQTT CONNACK 5")
        let outcomes = await task.value
        guard case let .printer(row) = outcomes["20P9AJ5B0700123"] else { return XCTFail("\(outcomes)") }
        XCTAssertEqual(row.percent, 52)
        XCTAssertEqual(outcomes["01P00A000000001"], .failed("MQTT CONNACK 5"))
    }

    // MARK: Shared status

    func testStoreKeepsPrintersAndTheirLastStatuses() {
        let store = PhoneStore(defaults: scratchDefaults())
        XCTAssertEqual(store.printers, [])
        XCTAssertEqual(store.statuses, [])

        let p1s = PrinterSettings(ip: "192.0.2.12", serial: "01P00A000000001", accessCode: "c0de", name: "P1S")
        store.save([PrinterSettings(ip: " 192.0.2.10 ", serial: "20P9AJ5B0700123", accessCode: "a1b2c3d4", name: "X2D"), p1s])
        XCTAssertEqual(store.printers, [.x2d(), p1s], "saved trimmed, in order")

        var x2dRow = Rows.printing()
        x2dRow.id = "20P9AJ5B0700123"
        var p1sRow = Rows.idle()
        p1sRow.id = p1s.serial
        store.record(["20P9AJ5B0700123": .printer(x2dRow), p1s.serial: .printer(p1sRow)], at: fetched)
        XCTAssertEqual(Set(store.statuses.map(\.printer.id)), ["20P9AJ5B0700123", p1s.serial])

        x2dRow.percent = 60
        store.record(["20P9AJ5B0700123": .printer(x2dRow), p1s.serial: .failed("connect timed out")], at: fetched + 900)
        XCTAssertEqual(store.statuses.first { $0.printer.id == "20P9AJ5B0700123" }, PhoneStatus(printer: x2dRow, at: fetched + 900))
        XCTAssertEqual(store.statuses.first { $0.printer.id == p1s.serial }?.at, fetched, "a printer that didn't answer keeps its last status")

        XCTAssertEqual(store.statuses.first { $0.printer.id == p1s.serial }?.unreachable, true)
        store.save([p1s])
        XCTAssertEqual(store.statuses.map(\.printer.id), [p1s.serial], "a removed printer's status goes too")
    }

    func testStoreIsAbsentOutsideTheIPhoneApp() {
        XCTAssertNil(PhoneStore.shared, "only a bundle whose Info.plist names PGAppGroup has one")
    }

    // MARK: What the widget says

    private func lines(_ row: Printer, at now: Date? = nil) -> PhoneLines {
        GlanceContent.phone(PhoneStatus(printer: row, at: fetched), printer: .x2d(), now: now ?? fetched, calendar: gmt, locale: gb)
    }

    func testPrintingCountsDownToTheFinishTime() {
        XCTAssertEqual(lines(Rows.printing()), PhoneLines(
            id: "x2d",
            title: "Benchy",
            state: "X2D · Printing",
            hero: "15:26",
            detail: "1h 24m left",
            percent: 52,
            extra: ["Layer 18 / 29", "PLA Matte  80%"],
            footer: "Updated 14:02",
            short: "52% · 15:26",
            systemImage: "printer.fill"
        ))
        XCTAssertEqual(lines(Rows.printing(), at: fetched + 5).detail, "1h 24m left", "seconds after the look, still the printer's minutes")
        let later = lines(Rows.printing(), at: fetched + 30 * 60)
        XCTAssertNil(later.hero)
        XCTAssertEqual(later.state, "X2D · Last known · Printing")
        XCTAssertEqual(later.footer, "Last seen 30m ago")
        XCTAssertEqual(later.detail, "Estimated finish 15:26")
        XCTAssertEqual(later.percent, 52, "the percent is what the printer said, not a guess")
        XCTAssertEqual(lines(Rows.printing(), at: fetched + 84 * 60 - 30).detail, "Estimated finish 15:26")
        XCTAssertEqual(lines(Rows.printing(), at: fetched + 84 * 60).detail, "Finish unconfirmed")
        XCTAssertEqual(lines(Rows.printing(), at: fetched + 24 * 3600).footer, "Last seen 14:02 yesterday")
    }

    func testRunoutOverridesThePreviousSlotReading() throws {
        let row = Rows.paused()
        let tray = try XCTUnwrap(GlanceContent.amsGroups(row).flatMap(\.trays).first { $0.label == "A1" })
        XCTAssertFalse(GlanceContent.slotInUse(tray, row: row))
        XCTAssertEqual(GlanceContent.slotDescription(tray, row: row), "A1 · PLA Matte · Runout")
        var active = Rows.printing()
        active.filamentSlot = "A1"
        XCTAssertTrue(GlanceContent.slotInUse(tray, row: active))
        XCTAssertFalse(GlanceContent.slotInUse(tray, row: Rows.idle()))
        let status = PhoneStatus(printer: row, at: fetched, unreachable: true)
        let lines = GlanceContent.phone(status, printer: .x2d(), now: fetched, calendar: gmt, locale: gb)
        XCTAssertTrue(lines.outdated)
        XCTAssertTrue(lines.state.contains("Last known"))
        XCTAssertEqual(lines.footer, "Last seen 14:02")
    }

    func testStartingNamesTheStage() {
        let l = lines(Rows.starting())
        XCTAssertEqual(l.state, "X2D · Heating")
        XCTAssertEqual(l.short, "Heating · 15:26")
        XCTAssertEqual(l.percent, 0)
    }

    func testPausedHoldsTimeLeftAndSaysWhy() {
        let l = lines(Rows.paused())
        XCTAssertEqual(l.state, "X2D · Paused")
        XCTAssertNil(l.hero)
        XCTAssertEqual(l.warning, "A1 is out of filament")
        XCTAssertEqual(l.detail, "Filament ran out in AMS A, slot 1.")
        XCTAssertEqual(l.short, "Paused · 52%")
        XCTAssertEqual(l.systemImage, "pause.fill")
        XCTAssertEqual(l.tint, .paused, "orange, like the Mac card")
        XCTAssertEqual(lines(Rows.paused(), at: fetched + 3600).extra.last, "1h 24m left after resuming")
    }

    func testFailedFinishedAndIdle() {
        let failed = lines(Rows.failed())
        XCTAssertEqual(failed.state, "X2D · Failed")
        XCTAssertEqual(failed.detail, GlanceContent.errorReason(Rows.failed()))
        XCTAssertNil(failed.percent)
        XCTAssertEqual(failed.tint, .failed, "red, like the Mac card")
        XCTAssertEqual(failed.systemImage, "xmark")

        let finished = lines(Rows.finished())
        XCTAssertEqual([finished.title, finished.state, finished.detail], ["Benchy", "X2D · Finished", nil])
        XCTAssertNil(finished.hero)
        XCTAssertEqual(finished.short, "Finished")
        XCTAssertNil(finished.tint)

        let idle = lines(Rows.idle())
        XCTAssertEqual([idle.title, idle.state, idle.short], ["X2D", "Idle", "Idle"])
        XCTAssertNil(idle.detail)
        XCTAssertEqual(idle.extra, [])
        XCTAssertNil(idle.tint)
    }

    func testOnlyPausedAndFailedTakeAColor() {
        XCTAssertEqual(GlanceContent.phoneTint(Rows.paused()), .paused)
        XCTAssertEqual(GlanceContent.phoneTint(Rows.failed()), .failed)
        for row in [Rows.printing(), Rows.starting(), Rows.finished(), Rows.idle(), Rows.offline(was: "PAUSE")] {
            XCTAssertNil(GlanceContent.phoneTint(row), row.state)
        }
        XCTAssertNil(GlanceContent.phone(nil, printer: .x2d(), now: fetched).tint, "never reached")
        var canceled = Rows.failed()
        canceled.hmsCode = nil
        canceled.printError = GlanceContent.cancelCode
        XCTAssertNil(GlanceContent.phoneTint(canceled), "canceled is calm")
        let lines = GlanceContent.phone(PhoneStatus(printer: canceled, at: fetched), printer: .x2d(), now: fetched)
        XCTAssertEqual(lines.short, "Canceled")
        XCTAssertTrue(lines.state.hasSuffix("Canceled"), lines.state)
        XCTAssertEqual(lines.detail, GlanceContent.stoppedLine(canceled), "how far it got, not the cancel code's reason")
    }

    func testBeforeTheFirstLook() {
        let none = GlanceContent.phone(nil, printer: nil, now: fetched)
        XCTAssertEqual([none.title, none.detail], ["Add your printer", "Open PrintGlance to set it up."])
        let unreached = GlanceContent.phone(nil, printer: .x2d(), now: fetched)
        XCTAssertEqual([unreached.id, unreached.title, unreached.state], ["20P9AJ5B0700123", "X2D", "Can't reach printer"])
        XCTAssertEqual(unreached.detail, "PrintGlance updates when this iPhone is on the printer's Wi-Fi.")
        XCTAssertNil(unreached.footer)
    }

    func testCardsPutThePrinterThatNeedsYouFirst() {
        let a1 = PrinterSettings(ip: "192.0.2.13", serial: "03900A000000003", accessCode: "c0de", name: "A1")
        let p1s = PrinterSettings(ip: "192.0.2.12", serial: "01P00A000000001", accessCode: "c0de", name: "P1S")
        var idle = Rows.idle()
        idle.id = PrinterSettings.x2d().serial
        var printing = Rows.printing()
        printing.id = p1s.serial
        printing.name = "P1S"
        let statuses = [PhoneStatus(printer: idle, at: fetched), PhoneStatus(printer: printing, at: fetched)]
        let cards = GlanceContent.phoneCards([.x2d(), a1, p1s], statuses: statuses, now: fetched, calendar: gmt, locale: gb)
        XCTAssertEqual(cards.map(\.id), [p1s.serial, "20P9AJ5B0700123", a1.serial], "printing, then idle, then never reached")
        XCTAssertEqual(cards.map(\.title), ["Benchy", "X2D", "A1"])
        XCTAssertEqual(cards[2].state, "Can't reach printer")
        XCTAssertEqual(GlanceContent.phoneCards([], statuses: statuses, now: fetched).map(\.title), ["Add your printer"])
    }

    func testRedrawsEachMinuteUntilJustAfterTheFinish() {
        let printing = PhoneStatus(printer: Rows.printing(), at: fetched)
        let paused = PhoneStatus(printer: Rows.paused(), at: fetched)
        let dates = GlanceContent.phoneEntryDates([paused, printing], now: fetched)
        XCTAssertEqual(dates.count, 86, "now, then each minute to one past the 84-minute finish")
        XCTAssertEqual(dates.last, fetched + 85 * 60)
        XCTAssertEqual(GlanceContent.phoneEntryDates([printing], now: fetched + 2 * 3600), [fetched + 2 * 3600])

        var long = Rows.printing()
        long.remainingS = 10 * 3600
        XCTAssertEqual(GlanceContent.phoneEntryDates([printing, PhoneStatus(printer: long, at: fetched)], now: fetched).count, 122)
        XCTAssertEqual(GlanceContent.phoneEntryDates([paused], now: fetched), [fetched, fetched + 1200])
        XCTAssertEqual(GlanceContent.phoneEntryDates([], now: fetched), [fetched])
    }

    func testAsksAgainSoonerWhileAPrintRuns() {
        func next(_ rows: Printer...) -> TimeInterval {
            GlanceContent.phoneNextFetch(rows.map { PhoneStatus(printer: $0, at: fetched) }, now: fetched).timeIntervalSince(fetched)
        }
        XCTAssertEqual(next(Rows.printing()), 15 * 60)
        XCTAssertEqual(next(Rows.paused()), 15 * 60)
        XCTAssertEqual(next(Rows.idle()), 3600)
        XCTAssertEqual(next(), 3600)
        XCTAssertEqual(next(Rows.idle(), Rows.printing()), 15 * 60, "the busiest printer sets the pace")
        var nearlyDone = Rows.printing()
        nearlyDone.remainingS = 5 * 60
        XCTAssertEqual(next(Rows.printing(), nearlyDone), 6 * 60, "just after the first finish time, to catch Finished")
    }

    /// The app reloads the widget right after its own look; asking the printer again seconds later would take
    /// another of the few connections it allows.
    func testTheWidgetDoesNotAskAPrinterTheAppJustAsked() {
        let p1s = PrinterSettings(ip: "192.0.2.12", serial: "01P00A000000001", accessCode: "c0de", name: "P1S")
        var x2dRow = Rows.printing()
        x2dRow.id = PrinterSettings.x2d().serial
        var p1sRow = Rows.idle()
        p1sRow.id = p1s.serial
        let statuses = [PhoneStatus(printer: x2dRow, at: fetched), PhoneStatus(printer: p1sRow, at: fetched - 3600)]
        func asks(_ now: Date, _ statuses: [PhoneStatus] = statuses) -> [String] {
            GlanceContent.phoneNeedsFetch(statuses: statuses, printers: [.x2d(), p1s], now: now).map(\.serial)
        }
        XCTAssertEqual(asks(fetched + 2), [p1s.serial], "the X2D answered the app 2 s ago; the P1S an hour ago")
        XCTAssertEqual(asks(fetched + 2, [PhoneStatus(printer: x2dRow, at: fetched), PhoneStatus(printer: p1sRow, at: fetched)]), [],
                       "every status fresh: the widget only redraws")
        XCTAssertEqual(asks(fetched + 59, [PhoneStatus(printer: x2dRow, at: fetched)]), [p1s.serial], "never reached: asked")
        XCTAssertEqual(asks(fetched + 60), ["20P9AJ5B0700123", p1s.serial], "a minute on, it asks again")
        XCTAssertEqual(asks(fetched - 600), ["20P9AJ5B0700123", p1s.serial], "a status from the future (the clock moved back) isn't fresh")
        XCTAssertEqual(asks(fetched, []), ["20P9AJ5B0700123", p1s.serial])
        var spaced = PrinterSettings.x2d()
        spaced.serial = " 20P9AJ5B0700123 "
        XCTAssertEqual(GlanceContent.phoneNeedsFetch(statuses: statuses, printers: [spaced], now: fetched + 2), [], "serials match trimmed")
    }

    /// A reload the widget scheduled itself always asks, so it never misses Finished.
    func testAScheduledReloadIsNeverFresh() {
        for seconds in [1, 30, 59, 60, 84 * 60] {
            var row = Rows.printing()
            row.id = PrinterSettings.x2d().serial
            row.remainingS = seconds
            let statuses = [PhoneStatus(printer: row, at: fetched)]
            let next = GlanceContent.phoneNextFetch(statuses, now: fetched)
            XCTAssertEqual(GlanceContent.phoneNeedsFetch(statuses: statuses, printers: [.x2d()], now: next), [.x2d()], "\(seconds) s left")
        }
    }

    func testFailureSaysWhatToCheckOnTheIPhone() {
        XCTAssertEqual(
            GlanceCopy.phoneFetchFailed(reason: "connect timed out"),
            "Can't reach the printer. Check that this iPhone is on the printer's Wi-Fi, and check the IP address. PrintGlance also needs Local Network access in Settings."
        )
        XCTAssertEqual(GlanceCopy.phoneFetchFailed(reason: "MQTT CONNACK 5"), GlanceCopy.feedDownDetail(reason: "MQTT CONNACK 5"))
        XCTAssertEqual(GlanceCopy.phoneFetchFailed(reason: "ECONNREFUSED"), GlanceCopy.feedDownDetail(reason: "ECONNREFUSED"))
    }

    // MARK: Finding printers

    func testSearchCoversTheSubnetButNotTheIPhone() {
        let home = PrinterSearch.neighbors(ip: "192.168.1.37", netmask: "255.255.255.0")
        XCTAssertEqual(home.count, 253)
        XCTAssertEqual(home.first, "192.168.1.1")
        XCTAssertEqual(home.last, "192.168.1.254")
        XCTAssertFalse(home.contains("192.168.1.37"))

        let big = PrinterSearch.neighbors(ip: "10.0.5.9", netmask: "255.255.0.0")
        XCTAssertEqual(big.count, 253, "a /16 searches only the /24 around the iPhone")
        XCTAssertEqual([big.first, big.last], ["10.0.5.1", "10.0.5.254"])
        XCTAssertEqual(PrinterSearch.neighbors(ip: "192.168.1.1", netmask: "255.255.255.252"), ["192.168.1.2"])
        XCTAssertEqual(PrinterSearch.neighbors(ip: "192.168.1.1", netmask: "255.255.255.255"), [])
        XCTAssertEqual(PrinterSearch.neighbors(ip: "not an address", netmask: "255.255.255.0"), [])
        XCTAssertEqual(PrinterSearch.neighbors(ip: "192.168.1.300", netmask: "255.255.255.0"), [])
    }

    func testOnlyASerialCountsAsAPrinter() {
        XCTAssertEqual(PrinterSearch.serial(fromCommonName: "20P9AJ5B0700123"), "20P9AJ5B0700123")
        XCTAssertEqual(PrinterSearch.serial(fromCommonName: "01P00A123456789"), "01P00A123456789")
        for other in ["localhost", "mqtt.home.lan", "Home Assistant", "ABC", "20p9aj5b0700123", "", nil] as [String?] {
            XCTAssertNil(PrinterSearch.serial(fromCommonName: other), "\(other ?? "nil")")
        }
    }

    func testPickingAnotherPrinterDropsTheOldCode() {
        let x2d = PrinterSettings.x2d()
        let other = PrinterSettings(ip: "192.0.2.51", serial: "20P9BJ5C2900999", accessCode: "", name: "")
        XCTAssertEqual(x2d.picking(other, saved: [x2d]), other, "the X2D's code would be rejected by the other printer")
        XCTAssertEqual(PrinterSettings.empty.picking(other, saved: []), other)

        let movedX2D = PrinterSettings(ip: "192.0.2.80", serial: x2d.serial, accessCode: "", name: "")
        XCTAssertEqual(PrinterSettings.empty.picking(movedX2D, saved: [other, x2d]), .x2d(ip: "192.0.2.80"), "back to a saved printer: its code and name return")
        var typed = other
        typed.accessCode = "typed123"
        typed.name = "NCC-1701"
        XCTAssertEqual(typed.picking(other, saved: [x2d]), typed, "what was typed for this printer stays")
    }

    func testConnectSaysHowItWent() {
        XCTAssertEqual(GlanceCopy.phoneConnected(.printer(Rows.idle()), name: "NCC-1701"), PhoneAlert(
            title: "Connected to NCC-1701",
            message: "Its card shows on this screen. To see it on your Home Screen, add the PrintGlance widget."
        ))
        let rejected = PhoneAlert(
            title: "Can't connect to NCC-1701",
            message: "The access code was rejected. Check the access code on the printer's LAN or Network page."
        )
        XCTAssertEqual(GlanceCopy.phoneConnected(.failed("MQTT CONNACK 5"), name: "NCC-1701"), rejected)
        XCTAssertEqual(GlanceCopy.phoneTooMany(), PhoneAlert(
            title: "Can't add another printer",
            message: "PrintGlance watches up to four printers. To add another, tap a printer, tap Edit, then tap Remove Printer."
        ))
        XCTAssertEqual(SavedPrinters.maxCount, 4, "the alert's number")
    }

    func testSaveOnlySpeaksUpWhenThePrinterDoesNotAnswer() {
        XCTAssertNil(GlanceCopy.phoneSaved(.printer(Rows.idle()), name: "NCC-1701"), "the card shows it")
        XCTAssertEqual(
            GlanceCopy.phoneSaved(.failed("MQTT CONNACK 5"), name: "NCC-1701"),
            GlanceCopy.phoneConnected(.failed("MQTT CONNACK 5"), name: "NCC-1701")
        )
    }

    func testRemoveAsksInTheMacsWords() {
        XCTAssertEqual(GlanceCopy.phoneRemove(name: "Voyager"), PhoneAlert(
            title: "Remove Voyager?",
            message: "PrintGlance stops watching this printer. To watch it again, add it and enter its access code."
        ))
    }

    // MARK: Adding a printer

    private let voyager = PrinterSettings(ip: "192.0.2.20", serial: "20P9AJ5B0700123", accessCode: "a1b2c3d4", name: "Voyager")
    private let newHit = PrinterSettings(ip: "192.0.2.21", serial: "20P9BJ5C2900999", accessCode: "", name: "")

    func testSearchResultsMarkPrintersAlreadyAdded() {
        let movedVoyager = PrinterSettings(ip: "192.0.2.80", serial: voyager.serial, accessCode: "", name: "")
        let hits = GlanceContent.phoneHits([movedVoyager, newHit], saved: [voyager], form: .empty)
        XCTAssertEqual(hits, [
            PhoneHit(serial: voyager.serial, ip: "192.0.2.80", title: "Voyager", added: true, picked: false),
            PhoneHit(serial: newHit.serial, ip: "192.0.2.21", title: "20P9BJ5C2900999", added: false, picked: false),
        ], "the saved name and Added, else the serial the printer's screen shows; each at the address it answered from")

        var lower = voyager
        lower.serial = " 20p9aj5b0700123 "
        XCTAssertTrue(GlanceContent.phoneHits([movedVoyager], saved: [lower], form: .empty)[0].added, "serials match ignoring case and spaces")
        var unnamed = voyager
        unnamed.name = ""
        XCTAssertEqual(GlanceContent.phoneHits([movedVoyager], saved: [unnamed], form: .empty)[0].title, "Printer")
    }

    func testThePickedResultIsChecked() {
        let picked = PrinterSettings.empty.picking(newHit, saved: [voyager])
        let hits = GlanceContent.phoneHits([voyager, newHit], saved: [voyager], form: picked)
        XCTAssertEqual(hits.map(\.picked), [false, true])
        XCTAssertEqual(GlanceContent.phoneHits([newHit], saved: [], form: .empty).map(\.picked), [false])
    }

    func testOneNewPrinterFillsTheFormByItself() {
        XCTAssertEqual(PrinterSettings.empty.autoPicking(from: [newHit], saved: []), newHit)
        XCTAssertEqual(PrinterSettings.empty.autoPicking(from: [voyager, newHit], saved: [voyager]), newHit, "the one not added yet")
        XCTAssertEqual(PrinterSettings.empty.autoPicking(from: [voyager], saved: [voyager]), .empty, "already added")
        let other = PrinterSettings(ip: "192.0.2.22", serial: "01P00A411800456", accessCode: "", name: "")
        XCTAssertEqual(PrinterSettings.empty.autoPicking(from: [newHit, other], saved: []), .empty, "two to choose from")
        XCTAssertEqual(PrinterSettings.empty.autoPicking(from: [], saved: []), .empty)
        var typed = PrinterSettings.empty
        typed.serial = "01P00A411800456"
        XCTAssertEqual(typed.autoPicking(from: [newHit], saved: []), typed, "a typed serial stays")
        var typedIP = PrinterSettings.empty
        typedIP.ip = "192.0.2.99"
        XCTAssertEqual(typedIP.autoPicking(from: [newHit], saved: []), typedIP, "a typed IP stays")
        var early = PrinterSettings.empty
        early.accessCode = "12345678"
        early.name = "NCC-1701"
        XCTAssertEqual(
            early.autoPicking(from: [newHit], saved: []),
            PrinterSettings(ip: newHit.ip, serial: newHit.serial, accessCode: "12345678", name: "NCC-1701"),
            "a code and name typed while it searched are for this printer"
        )
    }

    func testAddingAPrinterAlreadySavedIsTurnedAway() {
        var typed = voyager
        typed.serial = "20p9aj5b0700123"
        XCTAssertEqual(
            GlanceContent.phoneAlreadyAdded(typed, saved: [voyager]),
            "You already added this printer. To change it, tap Cancel, tap its card, then tap Edit."
        )
        XCTAssertNil(GlanceContent.phoneAlreadyAdded(newHit, saved: [voyager]))
        XCTAssertNil(GlanceContent.phoneAlreadyAdded(.empty, saved: [voyager]), "nothing typed yet")
    }

    /// One rule for the Mac's setup window and the iPhone's sheets.
    func testAccessCodeHint() {
        XCTAssertNil(PrinterSettings.codeHint(""))
        XCTAssertNil(PrinterSettings.codeHint("   "))
        XCTAssertNil(PrinterSettings.codeHint("12345678"))
        XCTAssertNil(PrinterSettings.codeHint(" AB12cd34 "), "trimmed before counting")
        XCTAssertEqual(PrinterSettings.codeHint("1234"), "Access codes are usually 8 characters.")
        XCTAssertEqual(PrinterSettings.codeHint("123456789"), "Access codes are usually 8 characters.")
    }

    func testProbeReadsTheSerialFromTheCertificateAndSendsNothing() async throws {
        let broker = try FakeBroker(commonName: "20P9AJ5B0700123")
        let name = await PrinterSearch.commonName(host: "127.0.0.1", port: broker.port, timeout: 5)
        XCTAssertEqual(name, "20P9AJ5B0700123")
        XCTAssertTrue(broker.packets.isEmpty, "no MQTT login, no access code, no publish")
    }

    func testProbeGivesUpOnAClosedPort() async {
        let started = Date()
        let name = await PrinterSearch.commonName(host: "127.0.0.1", port: 1, timeout: 0.3)
        XCTAssertNil(name)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    // MARK: The card

    func testCardReadsInOrder() throws {
        let small = try Screen(PhoneCard(lines: lines(Rows.printing())).frame(width: 140, height: 140))
        assertReadsWell(small)
        XCTAssertEqual(small.texts, ["Benchy", "X2D · Printing", "15:26", "1h 24m left", "52%", "Updated 14:02"])

        let medium = try Screen(PhoneCard(lines: lines(Rows.paused()), showsExtra: true).frame(width: 320, height: 140))
        assertReadsWell(medium)
        XCTAssertEqual(medium.texts, [
            "Benchy", "X2D · Paused", "A1 is out of filament", "52%",
            "Layer 18 / 29", "1h 24m left after resuming", "Updated 14:02",
        ])
    }
}
