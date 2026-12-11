import XCTest
@testable import PrintGlance

/// The iPhone app's screen: adding a printer only once it answers, saving then asking, removing, and asking
/// every printer, with the printers and the Wi-Fi search played by the test.
@MainActor
final class PhoneModelTests: XCTestCase {
    /// Saturday 2026-08-22 14:02 GMT.
    private let clock = Date(timeIntervalSince1970: 1_787_407_320)
    private let voyager = PrinterSettings(ip: "192.0.2.20", serial: "20P9AJ5B0700123", accessCode: "a1b2c3d4", name: "Voyager")
    private let enterprise = PrinterSettings(ip: "192.0.2.21", serial: "20P9BJ5C2900999", accessCode: "e5f6a7b8", name: "NCC-1701")
    private var store: PhoneStore!
    private var looks: Looks!
    private var wifi: Wifi!
    private var reloads: Counter!

    override func setUp() async throws {
        store = PhoneStore(defaults: scratchDefaults())
        looks = Looks()
        wifi = Wifi()
        reloads = Counter()
    }

    /// The app opening with these printers saved.
    private func model(saved: [PrinterSettings] = []) -> PhoneModel {
        store.save(saved)
        let (looks, wifi, reloads, clock) = (looks!, wifi!, reloads!, clock)
        let model = PhoneModel(
            store: store,
            fetch: { await looks.fetch($0) },
            scan: { wifi.search() },
            reloadWidget: { reloads.count += 1 },
            now: { clock }
        )
        model.appeared()
        return model
    }

    private func hit(_ printer: PrinterSettings) -> PrinterSettings {
        PrinterSettings(ip: printer.ip, serial: printer.serial, accessCode: "", name: "")
    }

    private func row(_ printer: PrinterSettings, state: String = "IDLE") -> Printer {
        var row = state == "RUNNING" ? Rows.printing() : Rows.idle()
        row.id = printer.serial
        row.name = printer.displayName
        return row
    }

    // MARK: Adding a printer

    func testFirstLaunchOpensAddPrinterAndSearches() async {
        wifi.found = [hit(voyager)]
        let model = model()
        XCTAssertEqual(model.sheet, .add, "no printers: Add Printer opens at once, like the Mac's setup window")
        let searched = await eventually { model.found != nil }
        XCTAssertTrue(searched)
        XCTAssertEqual(model.found, [hit(voyager)])
        XCTAssertEqual(model.form, hit(voyager), "one new printer fills the form by itself")
        XCTAssertFalse(model.searching)
        XCTAssertTrue(looks.asked.isEmpty, "nothing is asked before Connect")
    }

    func testWithoutTheAppGroupNothingOpensOrSaves() {
        let model = PhoneModel(store: nil, fetch: { _ in [:] }, scan: { [] }, reloadWidget: {})
        model.appeared()
        XCTAssertNil(model.sheet, "the screen says what's wrong instead")
        model.form = voyager
        XCTAssertNil(model.connect())
        XCTAssertFalse(model.connecting)
    }

    func testConnectAddsThePrinterOnlyOnceItAnswers() async {
        looks.holding = true
        let model = model()
        model.form = voyager
        XCTAssertTrue(model.canConnect)
        let task = model.connect()
        let asked = await eventually { self.looks.waiting == 1 }
        XCTAssertTrue(asked)
        XCTAssertEqual(looks.asked, [[voyager.serial]], "only the printer in the form")
        XCTAssertTrue(model.connecting)
        XCTAssertFalse(model.canConnect, "Connect is off while it asks")
        XCTAssertEqual(model.printers, [], "not added until it answers")
        XCTAssertEqual(store.printers, [])

        looks.answer([voyager.serial: .printer(row(voyager))])
        await task?.value
        XCTAssertEqual(model.printers, [voyager])
        XCTAssertEqual(store.printers, [voyager])
        XCTAssertEqual(model.statuses, [PhoneStatus(printer: row(voyager), at: clock)], "its card shows what it said")
        XCTAssertEqual(store.statuses, model.statuses, "and the widget reads the same")
        XCTAssertEqual(reloads.count, 1, "the widget redraws")
        XCTAssertFalse(model.connecting)
        XCTAssertNil(model.sheet, "the sheet closes")
        XCTAssertNil(model.alert, "the alert waits for the sheet to go")

        model.sheetClosed()
        XCTAssertEqual(model.alert, GlanceCopy.phoneConnected(.printer(row(voyager)), name: "Voyager"))
        XCTAssertEqual(looks.asked.count, 1, "closing the sheet asks nothing more")
    }

    func testAPrinterThatDoesNotAnswerKeepsTheSheetOpenAndSaysWhy() async {
        looks.answers = [voyager.serial: .failed("MQTT CONNACK 5")]
        let model = model()
        model.form = voyager
        await model.connect()?.value
        XCTAssertEqual(model.sheet, .add)
        XCTAssertEqual(model.form, voyager, "what was typed stays")
        XCTAssertEqual(model.sheetAlert, GlanceCopy.phoneConnected(.failed("MQTT CONNACK 5"), name: "Voyager"))
        XCTAssertNil(model.alert)
        XCTAssertFalse(model.connecting)
        XCTAssertEqual(store.printers, [], "nothing saved")
        XCTAssertEqual(reloads.count, 0)

        model.sheet = nil
        model.sheetClosed()
        XCTAssertNil(model.alert, "Cancel says nothing more")
        XCTAssertEqual(store.printers, [])
    }

    func testCancelWhileConnectingAddsNothing() async {
        looks.holding = true
        let model = model()
        model.form = voyager
        let task = model.connect()
        let asked = await eventually { self.looks.waiting == 1 }
        XCTAssertTrue(asked)

        model.sheet = nil
        model.sheetClosed()
        XCTAssertFalse(model.connecting)
        looks.answer([voyager.serial: .printer(row(voyager))])
        await task?.value
        XCTAssertEqual(model.printers, [])
        XCTAssertEqual(store.printers, [], "a printer that answers after Cancel isn't added")
        XCTAssertEqual(store.statuses, [])
        XCTAssertNil(model.alert)
        XCTAssertNil(model.sheetAlert)
        XCTAssertEqual(reloads.count, 0)
    }

    func testConnectIsOffForAPrinterAlreadyAddedOrHalfTyped() {
        let model = model(saved: [voyager])
        XCTAssertNil(model.sheet, "with a printer saved, the screen opens on its card")
        model.add()
        var typed = voyager
        typed.serial = " 20p9aj5b0700123 "
        model.form = typed
        XCTAssertEqual(model.alreadyAdded, GlanceContent.phoneAlreadyAdded(typed, saved: [voyager]))
        XCTAssertFalse(model.canConnect)
        model.form = enterprise
        XCTAssertNil(model.alreadyAdded)
        XCTAssertTrue(model.canConnect)
        model.form.accessCode = ""
        XCTAssertFalse(model.canConnect, "no code yet")
    }

    func testAFifthPrinterIsTurnedAway() async {
        let four = (1 ... 4).map {
            PrinterSettings(ip: "192.0.2.3\($0)", serial: "01P00A00000000\($0)", accessCode: "c0de", name: "P\($0)")
        }
        let model = model(saved: four)
        model.add()
        XCTAssertNil(model.sheet, "+ with four saved")
        XCTAssertEqual(model.alert, GlanceCopy.phoneTooMany())

        model.form = voyager
        XCTAssertNil(model.connect(), "the sheet's Connect checks too")
        XCTAssertEqual(model.sheetAlert, GlanceCopy.phoneTooMany())
        XCTAssertTrue(looks.asked.isEmpty)
    }

    func testComingBackToAddPrinterSearchesAgainUntilSomethingIsFound() async {
        let model = model()
        let first = await eventually { model.found == [] }
        XCTAssertTrue(first, "under iOS's Local Network question, the first search finds nothing")
        XCTAssertEqual(wifi.searches, 1)

        wifi.found = [hit(enterprise), hit(voyager)]
        model.becameActive()
        let again = await eventually { model.found?.count == 2 }
        XCTAssertTrue(again, "answering the question brings the app back, so it looks again")
        XCTAssertEqual(wifi.searches, 2)
        XCTAssertEqual(model.form, .empty, "two to choose from")

        model.pick(model.hits[0])
        XCTAssertEqual(model.form, hit(enterprise))
        XCTAssertEqual(model.hits.map(\.picked), [true, false])
        model.form.accessCode = "e5f6a7b8"

        model.becameActive()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wifi.searches, 2, "printers were found: no new search")
        XCTAssertEqual(model.form.accessCode, "e5f6a7b8")
    }

    // MARK: Editing and removing

    func testSaveSavesAtOnceThenAsksOnceTheSheetHasGone() async {
        looks.answers = [voyager.serial: .failed("connect timed out")]
        let model = model(saved: [voyager, enterprise])
        model.edit(voyager)
        XCTAssertEqual(model.sheet, .edit(voyager.serial))
        XCTAssertEqual(model.draft, voyager)
        model.draft.name = " Voyager 2 "
        model.draft.ip = "192.0.2.80"
        XCTAssertEqual(model.editName(voyager.serial), "Voyager", "the title keeps the saved name until Save")

        model.save(voyager.serial)
        let renamed = PrinterSettings(ip: "192.0.2.80", serial: voyager.serial, accessCode: "a1b2c3d4", name: "Voyager 2")
        XCTAssertEqual(store.printers, [renamed, enterprise], "saved at once, so a printer that's off can still be renamed")
        XCTAssertEqual(model.printers, [renamed, enterprise])
        XCTAssertNil(model.sheet)
        XCTAssertTrue(looks.asked.isEmpty, "not while the sheet is still going")

        model.sheetClosed()
        let spoke = await eventually { model.alert != nil }
        XCTAssertTrue(spoke)
        XCTAssertEqual(looks.asked, [[voyager.serial]], "only the printer just edited, at its new address")
        XCTAssertEqual(model.alert, GlanceCopy.phoneSaved(.failed("connect timed out"), name: "Voyager 2"))
        XCTAssertEqual(model.failures[voyager.serial], GlanceCopy.phoneFetchFailed(reason: "connect timed out"))
    }

    func testSaveSaysNothingWhenThePrinterAnswers() async {
        looks.answers = [voyager.serial: .printer(row(voyager))]
        let model = model(saved: [voyager])
        model.edit(voyager)
        model.save(voyager.serial)
        model.sheetClosed()
        let recorded = await eventually { !model.statuses.isEmpty }
        XCTAssertTrue(recorded)
        XCTAssertNil(model.alert, "its card shows it")
        XCTAssertEqual(reloads.count, 1)
    }

    func testRemoveDropsThePrinterItsStatusAndItsSheet() async {
        looks.answers = [voyager.serial: .printer(row(voyager)), enterprise.serial: .failed("connect timed out")]
        let model = model(saved: [voyager, enterprise])
        await model.refresh()
        XCTAssertEqual(model.statuses.count, 1)
        XCTAssertNotNil(model.failures[enterprise.serial])

        model.edit(voyager)
        model.remove(voyager.serial)
        XCTAssertEqual(model.printers, [enterprise])
        XCTAssertEqual(store.printers, [enterprise])
        XCTAssertEqual(store.statuses, [], "its saved status goes too")
        XCTAssertEqual(model.statuses, [])
        XCTAssertNil(model.sheet, "Remove Printer closes its Edit sheet")
        XCTAssertEqual(reloads.count, 2, "the widget forgets it")

        model.remove(enterprise.serial)
        XCTAssertNil(model.failures[enterprise.serial], "swiping left removes it too, and why it didn't answer")
        XCTAssertEqual(store.printers, [])
    }

    // MARK: Asking every printer

    func testRefreshAsksEveryPrinterAtOnceAndKeepsWhyOnesDidNotAnswer() async {
        looks.answers = [voyager.serial: .printer(row(voyager, state: "RUNNING")), enterprise.serial: .failed("connect timed out")]
        let model = model(saved: [voyager, enterprise])
        await model.refresh()
        XCTAssertEqual(looks.asked, [[voyager.serial, enterprise.serial]], "one look for all")
        XCTAssertEqual(model.statuses, [PhoneStatus(printer: row(voyager, state: "RUNNING"), at: clock)])
        XCTAssertNil(model.failures[voyager.serial])
        XCTAssertEqual(model.failures[enterprise.serial], GlanceCopy.phoneFetchFailed(reason: "connect timed out"))
        XCTAssertEqual(reloads.count, 1, "then the widget redraws from what was saved")

        looks.answers[enterprise.serial] = .printer(row(enterprise))
        await model.refresh()
        XCTAssertNil(model.failures[enterprise.serial], "it answered this time")
        XCTAssertEqual(model.statuses.count, 2)
    }

    func testRefreshWhileOneIsUnderWayAsksOnce() async {
        looks.holding = true
        let model = model(saved: [voyager])
        let first = Task { await model.refresh() }
        let asked = await eventually { self.looks.waiting == 1 }
        XCTAssertTrue(asked)
        await model.refresh()
        XCTAssertEqual(looks.asked.count, 1, "a pull while the app is asking waits for that look")
        looks.answer([voyager.serial: .printer(row(voyager))])
        await first.value
        XCTAssertEqual(model.statuses.count, 1)
    }

    func testComingToTheFrontAsksEveryPrinter() async {
        looks.answers = [voyager.serial: .printer(row(voyager))]
        let model = model(saved: [voyager])
        XCTAssertTrue(looks.asked.isEmpty)
        model.becameActive()
        let asked = await eventually { !model.statuses.isEmpty }
        XCTAssertTrue(asked)
        XCTAssertEqual(looks.asked, [[voyager.serial]])
        XCTAssertEqual(wifi.searches, 0, "no Add Printer sheet: no search")
    }

    func testNoPrintersNoLook() async {
        let model = model()
        await model.refresh()
        XCTAssertTrue(looks.asked.isEmpty)
        XCTAssertEqual(reloads.count, 0)
    }

    func testTheCardCountsDownBetweenLooks() async {
        looks.answers = [voyager.serial: .printer(row(voyager, state: "RUNNING"))]
        let model = model(saved: [voyager])
        await model.refresh()
        XCTAssertEqual(model.lines(voyager, now: clock).detail, "1h 24m left")
        XCTAssertEqual(model.lines(voyager, now: clock + 30 * 60).detail, "54m left", "the screen passes the minute it draws")
        XCTAssertEqual(model.lines(enterprise, now: clock).state, "Can't reach printer", "never reached")
    }
}

/// Stands in for `PrinterFetch.fetchAll`: records who was asked, and answers at once from `answers`, or,
/// while `holding`, when the test calls `answer`.
@MainActor
private final class Looks {
    private(set) var asked: [[String]] = []
    var answers: [String: PrinterFetch.Outcome] = [:]
    var holding = false
    private var pending: [CheckedContinuation<[String: PrinterFetch.Outcome], Never>] = []

    var waiting: Int { pending.count }

    func fetch(_ printers: [PrinterSettings]) async -> [String: PrinterFetch.Outcome] {
        asked.append(printers.map(\.serial))
        if holding {
            return await withCheckedContinuation { pending.append($0) }
        }
        var outcomes: [String: PrinterFetch.Outcome] = [:]
        for p in printers { outcomes[p.serial] = answers[p.serial] ?? .failed("connect timed out") }
        return outcomes
    }

    func answer(_ outcomes: [String: PrinterFetch.Outcome]) {
        pending.removeFirst().resume(returning: outcomes)
    }
}

/// Stands in for `PrinterSearch.scan`: what the search finds, and how often it ran.
@MainActor
private final class Wifi {
    var found: [PrinterSettings] = []
    private(set) var searches = 0

    func search() -> [PrinterSettings] {
        searches += 1
        return found
    }
}
