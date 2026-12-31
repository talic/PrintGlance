import XCTest
@testable import PrintGlance

/// The print card in each state, read through accessibility the way a VoiceOver user meets it.
/// Text that depends on this Mac's clock format is matched by prefix.
@MainActor
final class CardScreenTests: XCTestCase {
    private func screen(
        _ row: Printer,
        endedAt: Date? = nil,
        startedAt: Date? = nil,
        reason: String? = nil,
        namingPrinter: Bool = false,
        onUpdateCode: (() -> Void)? = nil
    ) throws -> Screen {
        let s = try Screen(Rows.card(
            row, endedAt: endedAt, startedAt: startedAt, reason: reason, namingPrinter: namingPrinter, onUpdateCode: onUpdateCode
        ))
        assertReadsWell(s)
        return s
    }

    func testPrinting() throws {
        let s = try screen(Rows.printing())
        XCTAssertEqual(s.texts, ["Benchy", "Printing", "Estimated finish", "16:25", "1h 24m left", "52%", "Layer 18 / 29", "PLA Matte  80%"])
        XCTAssertEqual(s.controls.map(\.label), ["AMS A · Humid"])
        XCTAssertFalse(s.has("A1 · PLA Matte  80%"))
        try s.press("AMS A · Humid")
        XCTAssertTrue(s.has("A1 · PLA Matte  80%"))
    }

    func testWithSeveralPrintersTheCardNamesItsPrinter() throws {
        XCTAssertEqual(Array(try screen(Rows.printing(), namingPrinter: true).texts.prefix(2)), ["Benchy", "X2D · Printing"])
        XCTAssertEqual(Array(try screen(Rows.paused(), namingPrinter: true).texts.prefix(2)), ["Benchy", "X2D · Paused"])
        XCTAssertEqual(Array(try screen(Rows.idle(), namingPrinter: true).texts.prefix(2)), ["X2D", "Idle"])
        XCTAssertFalse(try screen(Rows.finished(), endedAt: Rows.now - 600, namingPrinter: true).has("X2D"),
                       "no separate printer-name line any more")
    }

    func testPrintingOnADualNozzlePrinterNamesTheNozzle() throws {
        var row = Rows.printing()
        row.nozzle = "Left"
        XCTAssertTrue(try screen(row).has("PLA Matte  80% · Left"))
    }

    func testRunoutLineUnderTheBar() throws {
        var row = Rows.printing()
        row.runout = Runout(percent: 78, at: "15:45", tray: "A1", name: "PLA Matte", color: "F5C6A0FF", backup: "A3")
        let s = try screen(row)
        XCTAssertTrue(s.has("PLA Matte in A1 may run out around 15:45. Matching filament in A3."), "\(s.texts)")
    }

    func testStartingShowsTheStageAndHeaters() throws {
        let s = try screen(Rows.starting())
        XCTAssertEqual(s.texts, ["Benchy", "Heating", "Estimated finish", "16:25", "1h 24m left", "Nozzle 186 / 220° · Bed 48 / 60°", "PLA Matte  80%"],
                       "the heaters come right under the time, and there's no 0% bar or layer 0 yet")
    }

    func testPausedSaysWhyAndOffersTheLookup() throws {
        let s = try screen(Rows.paused())
        XCTAssertEqual(s.texts, [
            "Benchy", "Paused",
            "Filament ran out in AMS A, slot 1.", "Error 0700-2000-0002-0001",
            "52%", "Layer 18 / 29",
            "1h 24m left after resuming",
        ], "the reason leads; time left, which holds still while paused, follows the bar")
        XCTAssertTrue(s.has("A1 · Runout"))
        XCTAssertFalse(s.has("A1 · PLA Matte  80%"))
        XCTAssertFalse(s.has("16:25"), "a paused finish time slides, so the card shows time left")
        XCTAssertEqual(try s.control("Look up error 0700-2000-0002-0001").role, "AXLink")
    }

    func testRunoutRequiresMatchingSlotAndStop() {
        var row = Rows.paused(hms: "0701-2200-0002-0001")
        XCTAssertEqual(GlanceContent.runoutSlot(row), "B3")
        row.filamentSlot = "A1"
        XCTAssertNotNil(GlanceContent.filamentLine(row))
        row.state = "RUNNING"
        XCTAssertNil(GlanceContent.runoutSlot(row))
        XCTAssertNil(GlanceContent.finishMessage(duration: nil))
        XCTAssertEqual(GlanceContent.finishMessage(duration: 3670), "Took 1h 01m.")
    }

    func testPausedWithTwoCodesExplainsEach() throws {
        var row = Rows.paused()
        row.printError = "0700-8002"
        let s = try screen(row)
        XCTAssertEqual(Array(s.texts.prefix(6)), [
            "Benchy", "Paused",
            "Filament ran out in AMS A, slot 1.", "Error 0700-2000-0002-0001",
            "The filament cutter is stuck.", "Error 0700-8002",
        ])
        XCTAssertEqual(s.controls.map(\.label), ["Look up error 0700-2000-0002-0001", "Look up error 0700-8002", "AMS A · Humid"])

        row.hmsCode = "0700-4500-0002-0003"
        let same = try screen(row)
        XCTAssertEqual(Array(same.texts.prefix(5)), [
            "Benchy", "Paused", "The filament cutter is stuck.", "Error 0700-4500-0002-0003", "Error 0700-8002",
        ], "one reason, said once")
    }

    func testPausedWithoutACodeSaysSo() throws {
        let s = try screen(Rows.paused(hms: nil))
        XCTAssertEqual(Array(s.texts.prefix(4)), ["Benchy", "Paused", "No error reported.", "52%"])
        XCTAssertFalse(s.controls.contains { $0.role == "AXLink" })
    }

    func testFailed() throws {
        let s = try screen(Rows.failed())
        XCTAssertEqual(Array(s.texts.prefix(6)), [
            "Benchy", "Failed",
            "The nozzle overheated. Turn the printer off and have it checked.", "Error 0300-806E",
            "Stopped at 37% · Layer 18 / 29",
        ])
        XCTAssertFalse(s.has("37%"), "no progress bar once it stopped")
    }

    func testFailedBeforeItGotGoingHasNoStoppedLine() throws {
        var row = Rows.failed()
        row.percent = 0
        XCTAssertFalse(try screen(row).texts.contains { $0.hasPrefix("Stopped at") })
    }

    func testCanceledHasNoCodeToLookUp() throws {
        var row = Rows.failed()
        row.printError = GlanceContent.cancelCode
        let s = try screen(row)
        XCTAssertEqual(Array(s.texts.prefix(2)), ["Benchy", "Canceled"])
        XCTAssertFalse(s.has("Error 0300-400C"))
        XCTAssertFalse(s.has("No error reported."))
        XCTAssertFalse(s.controls.contains { $0.role == "AXLink" })
    }

    func testFinishedSaysHowLongAgoAndHowLongItTook() throws {
        let ended = Rows.now - 40 * 60
        let s = try screen(Rows.finished(), endedAt: ended, startedAt: ended - 283 * 60)
        XCTAssertEqual(Array(s.texts.prefix(5)), ["Benchy", "Finished", "40m ago", "Took 4h 43m"])
        XCTAssertTrue(s.has("A1 · PLA Matte  80%"))
    }

    func testFinishedHoursAgoShowsWhenItFinished() throws {
        let ended = Rows.now - 3 * 3600
        let s = try screen(Rows.finished(), endedAt: ended, startedAt: ended - 283 * 60)
        XCTAssertEqual(s.texts[2], GlanceContent.dayTime(ended, now: Rows.now), "the clock time, not \"3h 00m ago\"")
        XCTAssertEqual(s.texts[3], "Took 4h 43m")
        XCTAssertFalse(s.texts.contains { $0.hasSuffix("ago") })
    }

    func testFinishedWhileTheAppWasClosedHasNoTime() throws {
        let s = try screen(Rows.finished())
        XCTAssertEqual(Array(s.texts.prefix(3)), ["Benchy", "Finished"])
        XCTAssertFalse(s.texts.contains { $0.hasSuffix("ago") || $0.hasPrefix("Took") })
    }

    func testIdleListsTheSlotsLikeThePrinter() throws {
        let s = try screen(Rows.idle())
        XCTAssertEqual(s.texts, ["X2D", "Idle"])
        XCTAssertNotNil(s.find("AMS A · Humid"))
        for label in ["A1 · PLA Matte  80%", "A2 · PLA Basic  12%", "A3 · Empty", "A4 · PETG HF  40%"] {
            XCTAssertTrue(s.has(label), label)
        }
    }

    func testIdleWithEveryUnitAndExternalSpools() throws {
        let s = try screen(Rows.idle(Rows.fullAMS))
        for header in ["AMS A · Dry", "AMS D · Dry", "AMS HT-A · Humidity 45%"] {
            XCTAssertNotNil(s.find(header), header)
        }
        try s.press("AMS HT-A · Humidity 45%")
        XCTAssertTrue(s.has("HT-A · PLA Matte  80%"))
        try s.press("External")
        XCTAssertTrue(s.has("External R · TPU 95A"), "no percent: the printer can't measure an external spool")
        XCTAssertTrue(s.has("External L · PLA Basic"))
        XCTAssertFalse(s.texts.contains { $0.hasPrefix("External") && $0.hasSuffix("%") }, "\(s.texts)")
    }

    func testOfflineKeepsWhatItLastKnew() throws {
        let s = try screen(Rows.offline(was: "RUNNING"), reason: "connect timed out")
        XCTAssertEqual(Array(s.texts.prefix(2)), ["Benchy", "Offline"])
        XCTAssertTrue(s.texts.contains { $0.hasPrefix("Last update ") }, "\(s.texts)")
        XCTAssertTrue(s.has("Was printing · 52% · Layer 18 / 29"))
        XCTAssertTrue(s.texts.contains { $0.hasPrefix("Expected to finish ") })
        XCTAssertTrue(s.has("Can't reach the printer. Check Wi-Fi and the IP address."))
        XCTAssertFalse(s.has("52%"), "no live bar for a printer we can't hear")
    }

    func testOfflinePaused() throws {
        let s = try screen(Rows.offline(was: "PAUSE"), reason: "ECONNREFUSED")
        XCTAssertTrue(s.has("Was paused at 52%"))
        XCTAssertTrue(s.has(GlanceCopy.feedDownDetail(reason: "ECONNREFUSED")))
    }

    func testSwitchedOffReadsCalm() throws {
        let s = try screen(Rows.offline(was: "IDLE"), reason: "connect timed out")
        XCTAssertEqual(Array(s.texts.prefix(2)), ["X2D", "Offline"])
        XCTAssertTrue(s.texts[2].hasPrefix("Last update "), "\(s.texts)")
        XCTAssertEqual(Array(s.texts.dropFirst(3)), ["It may be switched off. If it's on, check Wi-Fi and the IP address."])
        XCTAssertTrue(s.controls.isEmpty, "nothing to fix")

        let never = try screen(Printer(id: "x2d", name: "X2D", state: "OFFLINE"), reason: "ECONNREFUSED")
        XCTAssertEqual(never.texts, [
            "X2D",
            "Offline",
            "It may be switched off or still starting up. If it's on, check the IP address on the printer's LAN or Network page.",
        ])
    }

    func testAPrinterThatSendsNoStateSaysSoNotSwitchedOff() throws {
        var row = Printer(id: "a1", name: "A1 mini", state: "OFFLINE")
        row.awaitingState = true
        let s = try screen(row, reason: "closed")
        XCTAssertEqual(s.texts, [
            "A1 mini",
            "Offline",
            "Connected, but the printer hasn't sent its status. Try restarting the printer.",
        ])
        XCTAssertTrue(s.controls.isEmpty, "nothing to press: restarting is on the printer")
    }

    func testRejectedCodeOffersToUpdateIt() throws {
        var pressed = 0
        let s = try screen(Printer(id: "x2d", name: "X2D", state: "OFFLINE"), reason: "MQTT CONNACK 5", onUpdateCode: { pressed += 1 })
        XCTAssertTrue(s.has("The access code was rejected. Check the access code on the printer's LAN or Network page."))
        try s.press("Update Access Code…")
        XCTAssertEqual(pressed, 1)
    }

    // MARK: - Menu bar and printer list

    func testMenuBarItemReadsAsOneSentence() throws {
        let s = try Screen(StripLabel(strip: GlanceContent.strip(row: Rows.printing())))
        XCTAssertEqual(s.elements.map(\.label), ["X2D, printing, 52 percent, finish 16:25, layer 18 / 29"])
    }

    func testCompactMenuBarItemDrawsNoTextButSaysTheSameSentence() throws {
        let full = try Screen(StripLabel(strip: GlanceContent.strip(row: Rows.printing())))
        let compact = try Screen(StripLabel(strip: GlanceContent.menuBarStrip(GlanceContent.strip(row: Rows.printing()), compact: true)))
        XCTAssertEqual(compact.elements.map(\.label), ["X2D, printing, 52 percent, finish 16:25, layer 18 / 29"])
        XCTAssertEqual(compact.texts, [])
        XCTAssertLessThan(compact.size.width, full.size.width / 2, "just the icon")
    }

    func testPrinterListRowsSayStateAndProgress() throws {
        var p1s = Rows.paused()
        p1s.id = "p1s"
        p1s.name = "P1S"
        var a1 = Rows.idle()
        a1.id = "a1"
        a1.name = "A1 mini"
        var selected: [String] = []
        let s = try Screen(PrinterList(
            printers: [Rows.printing(), p1s, a1],
            shownId: "x2d",
            onSelect: { selected.append($0) },
            onEdit: { _ in },
            onRemove: { _ in }
        ).frame(width: 220))
        XCTAssertEqual(s.controls.map(\.label), [
            "X2D, printing, 52 percent, finish 16:25, layer 18 / 29",
            "P1S, paused, 52 percent, layer 18 / 29, A1 is out of filament",
            "A1 mini, idle",
        ])
        XCTAssertEqual(s.controls.first?.label, GlanceContent.strip(row: Rows.printing()).accessibilityLabel, "the menu bar's sentence")
        try s.press("P1S, paused, 52 percent, layer 18 / 29, A1 is out of filament")
        XCTAssertEqual(selected, ["p1s"])
    }

    func testPrinterListSaysCanceledAndOffline() throws {
        var canceled = Rows.failed()
        canceled.printError = GlanceContent.cancelCode
        var off = Rows.offline(was: "IDLE")
        off.id = "p1s"
        off.name = "P1S"
        let s = try Screen(PrinterList(
            printers: [canceled, off],
            shownId: "x2d",
            onSelect: { _ in },
            onEdit: { _ in },
            onRemove: { _ in }
        ).frame(width: 220))
        assertReadsWell(s)
        XCTAssertEqual(s.controls.map(\.label), ["X2D, canceled, 37 percent", "P1S, offline"], "how far a canceled print got, as in the menu bar")
    }
}

/// Every button, link, field, and toggle has a name VoiceOver can say, and no Swift optional
/// leaked into the text ("Optional(…)" is what interpolating one prints).
@MainActor
func assertReadsWell(_ s: Screen, file: StaticString = #filePath, line: UInt = #line) {
    for c in s.controls where c.label.isEmpty {
        XCTFail("unnamed \(c.role) (value \"\(c.value)\")", file: file, line: line)
    }
    for e in s.elements where e.role == "AXImage" && e.label.isEmpty {
        XCTFail("unnamed image", file: file, line: line)
    }
    for e in s.elements where e.text.contains("Optional(") {
        XCTFail("optional in \"\(e.text)\"", file: file, line: line)
    }
}
