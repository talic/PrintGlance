import Foundation
import XCTest
@testable import PrintGlance

final class PrepareAmsHmsTests: XCTestCase {
    func testPrepareStages() {
        XCTAssertEqual(label(2), "Heating")
        XCTAssertEqual(label(1), "Leveling")
        XCTAssertEqual(label(24), "Loading filament")
        XCTAssertEqual(label(22), "Unloading filament")
        XCTAssertEqual(label(99), "Starting")
        XCTAssertEqual(
            BambuPrint.stageLabel(state: "PREPARE", printObj: [:]),
            "Starting"
        )
        XCTAssertNil(
            BambuPrint.stageLabel(
                state: "RUNNING",
                printObj: ["stg_cur": 0]
            )
        )
    }

    func testPrepareStripUsesStageNotPercent() {
        var row = Printer(id: "x2d", name: "X2D", state: "PREPARE", percent: 0)
        row.stage = "Heating"
        row.eta = "14:32"
        let strip = GlanceContent.strip(row: row)
        XCTAssertEqual(strip.title, "Heating")
        XCTAssertEqual(strip.systemImage, "printer.fill")
    }

    func testTraysAndExternal() throws {
        let printObj: [String: Any] = [
            "gcode_state": "IDLE",
            "ams": [
                "ams": [[
                    "id": "0",
                    "humidity": "2",
                    "tray": [
                        [
                            "id": "0",
                            "tray_type": "PLA",
                            "tray_info_idx": "GFA01",
                            "remain": 80,
                            "tray_color": "F5C6A0FF",
                        ],
                        ["id": "1", "tray_type": "PLA", "remain": 10],
                        ["id": "2"],
                        [
                            "id": "3",
                            "tray_type": "PETG",
                            "remain": 40,
                        ],
                    ],
                ]],
            ],
            "vt_tray": [
                "tray_type": "ABS",
                "remain": 55,
                "tray_color": "000000FF",
            ],
        ]
        let row = BambuPrint.row(id: "x2d", name: "X2D", printObj: printObj, online: true)
        XCTAssertEqual(row.humidity, 2)
        let trays = try XCTUnwrap(row.trays)
        XCTAssertEqual(trays.map(\.label), ["A1", "A2", "A4", "External"])
        XCTAssertEqual(trays.map(\.unit), ["A", "A", "A", nil])
        XCTAssertEqual(trays[0].name, "PLA Matte")
        XCTAssertEqual(trays[0].remain, 80)
        XCTAssertEqual(trays[0].color, "F5C6A0FF")
        XCTAssertEqual(trays.last?.name, "ABS")
        XCTAssertNil(trays.last?.remain, "the printer can't measure an external spool")
        XCTAssertEqual(GlanceContent.trayLine(trays[0]), "A1 · PLA Matte  80%")
        XCTAssertEqual(GlanceContent.trayLine(trays[3]), "External · ABS")

        let groups = GlanceContent.amsGroups(row)
        XCTAssertEqual(groups.map(\.header), ["AMS A · Humid", nil])
        XCTAssertEqual(groups.map(\.humid), [true, false])
        XCTAssertEqual(groups.first?.trays.map(GlanceContent.trayLine),
                       ["A1 · PLA Matte  80%", "A2 · PLA  10%", "A3 · Empty", "A4 · PETG  40%"],
                       "the slot the printer left out shows as empty, in its place")
        XCTAssertEqual(trays.map(\.label), ["A1", "A2", "A4", "External"], "only the card fills it in")
    }

    func testTwoAMSAndHTAndDualExternal() throws {
        let tray: [String: Any] = ["id": "0", "tray_type": "PLA", "remain": 50]
        let printObj: [String: Any] = [
            "gcode_state": "IDLE",
            "ams": ["ams": [
                ["id": "0", "info": "1001", "humidity": "5", "tray": [tray, ["id": "3", "tray_type": "PETG"]]],
                ["id": "1", "info": "1003", "humidity": "4", "humidity_raw": "23", "tray": [tray]],
                ["id": "128", "info": "4", "humidity": "3", "humidity_raw": "45", "tray": [tray]],
            ]],
            "vir_slot": [
                ["id": "255", "tray_type": "TPU"],
                ["id": "254", "tray_type": "PLA"],
            ],
            "vt_tray": ["id": "254", "tray_type": "ignored"],
        ]
        let row = BambuPrint.row(id: "h2d", name: "H2D", printObj: printObj, online: true)
        let trays = try XCTUnwrap(row.trays)
        XCTAssertEqual(trays.map(\.label), ["A1", "A4", "B1", "HT-A", "External R", "External L"])
        XCTAssertEqual(trays.map(\.id), ["0", "3", "4", "128", "255", "254"])
        XCTAssertEqual(row.amsUnits?.map(\.id), ["A", "B", "HT-A"])
        XCTAssertEqual(row.amsUnits?.map(\.humidityPercent), [nil, 23, 45], "percent only from AMS 2 Pro and HT")
        XCTAssertEqual(
            GlanceContent.amsGroups(row).map(\.header),
            ["AMS A · Dry", "AMS B · 23%", "AMS HT-A · 45%", nil]
        )

        var single = printObj
        single["vir_slot"] = nil
        let one = BambuPrint.row(id: "x2d", name: "X2D", printObj: single, online: true)
        XCTAssertEqual(one.trays?.last?.label, "External")
        XCTAssertEqual(one.trays?.last?.name, "ignored")
    }

    /// The printer can't measure an external spool. Dual-nozzle printers send `remain` 0 for an empty holder, which
    /// read as a spool at 0%; a loaded one's number means nothing either.
    func testExternalSpoolsHaveNoPercentAndEmptyHoldersAreLeftOut() throws {
        let loadedR: [String: Any] = ["id": "255", "tray_type": "TPU", "tray_info_idx": "GFU01", "remain": 0, "tray_color": "FF6600FF"]
        let loadedL: [String: Any] = ["id": "254", "tray_type": "PLA", "remain": 0]
        let emptyL: [String: Any] = ["id": "254", "tray_type": "", "tray_info_idx": "", "remain": 0, "tray_color": "00000000",
                                     "tray_uuid": "00000000000000000000000000000000"]
        let colorOnly: [String: Any] = ["id": "254", "remain": 0, "tray_color": "FFFFFFFF"]
        let ams: [String: Any] = ["ams": ["ams": [["id": "0", "tray": [
            ["id": "0", "tray_type": "PLA", "remain": 0],
            ["id": "1", "remain": 0],
            ["id": "2"],
        ]]]]]

        // Dual nozzle: `vir_slot`.
        let dual = BambuPrint.trays(ams.merging(["vir_slot": [loadedR, emptyL]]))
        XCTAssertEqual(dual.map(\.label), ["A1", "A2", "External R"], "no External L")
        XCTAssertEqual(dual.map(\.remain), [0, 0, nil], "AMS trays keep their 0, even a slot with only a percent")
        XCTAssertEqual(dual.last?.name, "TPU 95A")
        XCTAssertEqual(dual.map(GlanceContent.trayLine), ["A1 · PLA  0%", "A2  0%", "External R · TPU 95A"])
        let both = BambuPrint.trays(["vir_slot": [loadedR, loadedL]])
        XCTAssertEqual(both.map(\.label), ["External R", "External L"])
        XCTAssertEqual(both.map(\.remain), [nil, nil])
        XCTAssertTrue(BambuPrint.trays(["vir_slot": [emptyL, emptyL.merging(["id": "255"])]]).isEmpty)

        // One nozzle: `vt_tray`.
        let single = BambuPrint.trays(["vt_tray": loadedL])
        XCTAssertEqual(single.map(\.label), ["External"])
        XCTAssertEqual(single.map(\.remain), [nil])
        XCTAssertEqual(single.map(GlanceContent.trayLine), ["External · PLA"])
        XCTAssertTrue(BambuPrint.trays(["vt_tray": emptyL]).isEmpty)
        XCTAssertEqual(BambuPrint.trays(["vt_tray": colorOnly]).map(\.color), ["FFFFFFFF"], "a color alone is a spool")

        let row = BambuPrint.row(id: "h2d", name: "H2D", printObj: ["gcode_state": "IDLE", "vir_slot": [loadedR, emptyL]], online: true)
        XCTAssertEqual(GlanceContent.amsGroups(row).map { $0.trays.map(GlanceContent.trayLine) }, [["External R · TPU 95A"]])
    }

    func testOneAMSWithoutHumidityHasNoHeader() {
        var row = Printer(id: "a1", name: "A1", state: "IDLE")
        row.trays = [AMSTray(id: "0", name: "PLA", remain: nil, color: nil, label: "A1", unit: "A")]
        row.amsUnits = [AMSUnit(id: "A")]
        let groups = GlanceContent.amsGroups(row)
        XCTAssertEqual(groups.map(\.header), [nil])
        XCTAssertEqual(groups.first?.trays.first, row.trays![0])
        XCTAssertEqual(GlanceContent.trayLine(row.trays![0]), "A1 · PLA")
    }

    func testHumidityWords() {
        XCTAssertEqual((1...5).map { GlanceContent.humidityText(AMSUnit(id: "A", humidityLevel: $0)) },
                       ["Humid", "Humid", "OK", "Dry", "Dry"])
        XCTAssertEqual(GlanceContent.humidityText(AMSUnit(id: "A", humidityLevel: 1, humidityPercent: 61)), "61%")
        XCTAssertNil(GlanceContent.humidityText(AMSUnit(id: "A")))
    }

    func testHumidAMSIsAWarning() {
        XCTAssertEqual((1...5).map { GlanceContent.isHumid(AMSUnit(id: "A", humidityLevel: $0)) },
                       [true, true, false, false, false], "the levels that read Humid")
        XCTAssertTrue(GlanceContent.isHumid(AMSUnit(id: "A", humidityPercent: 60)), "Bambu Studio's level 2 starts at 60%")
        XCTAssertFalse(GlanceContent.isHumid(AMSUnit(id: "A", humidityPercent: 59)))
        XCTAssertFalse(GlanceContent.isHumid(AMSUnit(id: "A", humidityLevel: 2, humidityPercent: 45)), "the percent shown decides")
        XCTAssertFalse(GlanceContent.isHumid(AMSUnit(id: "A")))

        var row = Printer(id: "x2d", name: "X2D", state: "IDLE")
        row.trays = [AMSTray(id: "0", name: "PLA", remain: 50, color: nil, label: "A1", unit: "A")]
        row.amsUnits = [AMSUnit(id: "A", humidityLevel: 2, humidityPercent: 65)]
        let group = GlanceContent.amsGroups(row)[0]
        XCTAssertEqual(group.header, "AMS A · 65%")
        XCTAssertEqual(group.title, "AMS A")
        XCTAssertEqual(group.humidity, "65%")
        XCTAssertTrue(group.humid)
    }

    func testEmptySlotsKeepTheirPlace() {
        let tray = { (id: String, type: String) -> [String: Any] in ["id": id, "tray_type": type, "remain": 50] }
        let printObj: [String: Any] = ["ams": ["ams": [
            ["id": "0", "humidity": "4", "tray": [tray("3", "PETG"), tray("0", "PLA"), ["id": "1"], ["id": "2"]]],
            ["id": "1", "humidity": "4", "tray": [["id": "0"], ["id": "1"], ["id": "2"], ["id": "3"]]],
            ["id": "128", "info": "4", "humidity": "3", "humidity_raw": "45", "tray": [tray("0", "PA-CF")]],
        ]], "vt_tray": ["id": "254", "tray_type": "TPU"]]
        let row = BambuPrint.row(id: "h2d", name: "H2D", printObj: printObj, online: true)
        XCTAssertEqual(row.trays?.map(\.label), ["A4", "A1", "HT-A", "External"], "parsing still leaves empty slots out")

        let groups = GlanceContent.amsGroups(row)
        XCTAssertEqual(groups.map(\.header), ["AMS A · Dry", "AMS HT-A · 45%", nil],
                       "an AMS with nothing loaded may have sent no slots at all, so it stays out")
        XCTAssertEqual(groups.map { $0.trays.map(GlanceContent.trayLine) }, [
            ["A1 · PLA  50%", "A2 · Empty", "A3 · Empty", "A4 · PETG  50%"],
            ["HT-A · PA-CF  50%"],
            ["External · TPU"],
        ])
        XCTAssertEqual(groups[0].trays.map(GlanceContent.isEmptySlot), [false, true, true, false])
        XCTAssertEqual(Set(groups[0].trays.map(\.id)).count, 4, "each slot has its own id for the list")
    }

    func testHostileNumbersDoNotTrap() throws {
        let json = #"""
        {"gcode_state": "RUNNING", "mc_percent": 1e300, "mc_remaining_time": 9223372036854775807,
         "ams": {"ams": [{"id": 9223372036854775807,
                          "tray": [{"id": 9223372036854775807, "tray_type": "PLA", "remain": 50}]}]}}
        """#
        let printObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
        let row = BambuPrint.row(id: "x2d", name: "X2D", printObj: printObj, online: true)
        XCTAssertEqual(row.state, "RUNNING")
        XCTAssertNil(row.percent)
        XCTAssertEqual(row.remainingS, 43_200 * 60)
        XCTAssertEqual(row.trays?.count, 1)
    }

    func testHMSCodeOnFailBody() {
        let printObj: [String: Any] = [
            "gcode_state": "FAILED",
            "subtask_name": "Print in Parts",
            "hms": [[
                "attr": 0x0300_0000,
                "code": 0x0100_0001,
            ]],
        ]
        let row = BambuPrint.row(id: "x2d", name: "X2D", printObj: printObj, online: true)
        XCTAssertEqual(row.hmsCode, "0300-0000-0100-0001")

        var n = PrintNotify(prefs: .default)
        _ = n.observe(GlanceContent(result: .doc(PrintDoc(
            v: 1,
            updatedAt: nil,
            focusId: "x2d",
            printers: [Printer(id: "x2d", name: "X2D", state: "RUNNING", job: "Print in Parts", jobId: "t1")]
        ))))
        var failed = row
        failed.jobId = "t1"
        failed.job = "Print in Parts"
        let out = n.observe(GlanceContent(result: .doc(PrintDoc(
            v: 1,
            updatedAt: nil,
            focusId: "x2d",
            printers: [failed]
        ))))
        XCTAssertEqual(out.alert?.kind, .fail)
        XCTAssertEqual(out.alert?.body, "Error 0300-0000-0100-0001", "no reason, so the code")
    }

    func testPrintErrorFormatsLikeBambuStudio() {
        XCTAssertEqual(BambuPrint.printErrorCode(117_473_282), "0700-8002")
        XCTAssertEqual(BambuPrint.printErrorCode("50348044"), "0300-400C")
        XCTAssertNil(BambuPrint.printErrorCode(0))
        XCTAssertNil(BambuPrint.printErrorCode(-1))
        XCTAssertNil(BambuPrint.printErrorCode(nil))
        let row = BambuPrint.row(
            id: "x2d",
            name: "X2D",
            printObj: ["gcode_state": "PAUSE", "print_error": 117_473_282],
            online: true
        )
        XCTAssertEqual(row.printError, "0700-8002")
    }

    func testErrorCodesOnlyWhenPausedOrFailed() {
        var row = Printer(id: "01P00A000000001", name: "P1S", state: "PAUSE", percent: 40)
        row.hmsCode = "0700-2000-0002-0001"
        row.printError = "0700-8002"
        XCTAssertEqual(GlanceContent.errorCodes(row), ["0700-2000-0002-0001", "0700-8002"])
        row.state = "FAILED"
        XCTAssertEqual(GlanceContent.errorCodes(row).count, 2)
        row.state = "RUNNING"
        XCTAssertEqual(GlanceContent.errorCodes(row), [], "print_error can linger after the problem is gone")
        row.state = "PAUSE"
        row.hmsCode = nil
        row.printError = nil
        XCTAssertEqual(GlanceContent.errorCodes(row), [])
    }

    func testErrorLookupURLs() {
        let hms = GlanceContent.errorLookup(code: "0700-2000-0002-0001", serial: "01P00A000000001")
        XCTAssertEqual(
            hms.url.absoluteString,
            "https://e.bambulab.com/index.php?e=0700200000020001&d=01P&s=device_hms&lang=en"
        )
        XCTAssertFalse(hms.copiesCode)
        let pe = GlanceContent.errorLookup(code: "0700-8002", serial: "01P00A000000001")
        XCTAssertEqual(pe.url.absoluteString, "https://wiki.bambulab.com/en/hms/error-code#:~:text=0700%2D8002")
        XCTAssertTrue(pe.copiesCode)
    }

    func testReasonsNameTheAMSUnitAndSlot() {
        func reason(_ code: String) -> String? { GlanceContent.errorReason(code: code) }
        XCTAssertEqual(reason("0700-2000-0002-0001"), "Filament ran out in AMS A, slot 1.")
        XCTAssertEqual(reason("0700-2100-0002-0001"), "Filament ran out in AMS A, slot 2.")
        XCTAssertEqual(reason("0702-2300-0002-0001"), "Filament ran out in AMS C, slot 4.")
        XCTAssertEqual(reason("1200-2200-0002-0001"), "Filament ran out in AMS A, slot 3.", "AMS lite is unit A on the card")
        XCTAssertEqual(reason("1801-2000-0002-0001"), "Filament ran out in AMS HT-B.", "one slot, so no number")
        XCTAssertEqual(reason("1880-2000-0002-0001"), "Filament ran out in AMS HT-A.", "HT units also appear as 80 to 87")
        XCTAssertEqual(reason("0701-8011"), "Filament ran out in AMS B.", "print_error has the unit but no slot")
        XCTAssertEqual(reason("07FF-2000-0002-0001"), "The external spool ran out of filament.")
        XCTAssertEqual(reason("07FE-8011"), "The external spool ran out of filament.")
        XCTAssertEqual(reason("0700-7100-0002-0004"), "Couldn't pull the filament back into AMS A, slot 2.")
        XCTAssertEqual(
            reason("0701-0100-0002-0002"),
            "The feed motor in AMS B is overloaded. A spool may be tangled or stuck.",
            "a motor code names the unit only"
        )
        XCTAssertEqual(reason("0700-4500-0002-0003"), "The filament cutter is stuck.")
        XCTAssertEqual(reason("0300-1E00-0001-0004"), "The nozzle heater or its sensor has a fault.", "left nozzle")
        XCTAssertEqual(reason("0300-806E"), "The nozzle overheated. Turn the printer off and have it checked.")
        XCTAssertEqual(reason("0300-400C"), "The print was canceled.")
    }

    func testUnknownCodesKeepJustTheCode() {
        XCTAssertNil(GlanceContent.errorReason(code: "0300-0000-0100-0001"))
        XCTAssertNil(GlanceContent.errorReason(code: "0700-2000-0002-0099"))
        XCTAssertNil(GlanceContent.errorReason(code: "0708-2000-0002-0001"), "AMS units stop at H")
        XCTAssertNil(GlanceContent.errorReason(code: "0700-2000-0002"))
        XCTAssertNil(GlanceContent.errorReason(code: "not a code"))

        var row = Printer(id: "x2d", name: "X2D", state: "PAUSE")
        row.hmsCode = "0300-0000-0100-0001"
        XCTAssertNil(GlanceContent.errorReason(row))
        row.printError = "0700-8002"
        XCTAssertEqual(GlanceContent.errorReason(row), "The filament cutter is stuck.", "the first code that has a reason")
        row.state = "RUNNING"
        XCTAssertNil(GlanceContent.errorReason(row), "only while paused or failed")
    }

    func testEveryCodeShowsItsOwnReason() {
        typealias Line = GlanceContent.CodeLine
        var row = Printer(id: "x2d", name: "X2D", state: "PAUSE")
        row.hmsCode = "0700-2000-0002-0001"
        row.printError = "0700-8002"
        XCTAssertEqual(GlanceContent.codeLines(row), [
            Line(reason: "Filament ran out in AMS A, slot 1.", code: "0700-2000-0002-0001"),
            Line(reason: "The filament cutter is stuck.", code: "0700-8002"),
        ], "the second code's reason isn't hidden behind the first")

        row.hmsCode = "0700-4500-0002-0003"
        XCTAssertEqual(GlanceContent.codeLines(row), [
            Line(reason: "The filament cutter is stuck.", code: "0700-4500-0002-0003"),
            Line(reason: nil, code: "0700-8002"),
        ], "the same reason isn't said twice")

        row.hmsCode = "0300-0000-0100-0001"
        XCTAssertEqual(GlanceContent.codeLines(row), [
            Line(reason: "The filament cutter is stuck.", code: "0700-8002"),
            Line(reason: nil, code: "0300-0000-0100-0001"),
        ], "the explained code leads, like the notification")
        XCTAssertEqual(GlanceContent.leadErrorCode(row), GlanceContent.codeLines(row).first?.code)

        row.printError = nil
        XCTAssertEqual(GlanceContent.codeLines(row), [Line(reason: nil, code: "0300-0000-0100-0001")])
        row.hmsCode = nil
        XCTAssertEqual(GlanceContent.codeLines(row), [])
        row.hmsCode = "0700-2000-0002-0001"
        row.state = "RUNNING"
        XCTAssertEqual(GlanceContent.codeLines(row), [], "only while paused or failed")
    }

    func testPauseBodyStartsWithTheReason() {
        var n = PrintNotify(prefs: .default)
        _ = n.observe(GlanceContent(result: .doc(PrintDoc(
            v: 1,
            updatedAt: nil,
            focusId: "x2d",
            printers: [Printer(id: "x2d", name: "X2D", state: "RUNNING", job: "Benchy", jobId: "t1")]
        ))))
        var paused = Printer(id: "x2d", name: "X2D", state: "PAUSE", job: "Benchy", jobId: "t1")
        paused.hmsCode = "0700-2100-0002-0001"
        let out = n.observe(GlanceContent(result: .doc(PrintDoc(v: 1, updatedAt: nil, focusId: "x2d", printers: [paused]))))
        XCTAssertEqual(out.alert?.body, "Filament ran out in AMS A, slot 2.")
    }

    func testFailWithoutHMSUnchanged() {
        var n = PrintNotify(prefs: .default)
        _ = n.observe(GlanceContent(result: .doc(PrintDoc(
            v: 1,
            updatedAt: nil,
            focusId: "x2d",
            printers: [Printer(id: "x2d", name: "X2D", state: "RUNNING", job: "Print in Parts", jobId: "t1")]
        ))))
        let out = n.observe(GlanceContent(result: .doc(PrintDoc(
            v: 1,
            updatedAt: nil,
            focusId: "x2d",
            printers: [Printer(
                id: "x2d",
                name: "X2D",
                state: "FAILED",
                job: "Print in Parts",
                jobId: "t1"
            )]
        ))))
        XCTAssertEqual(out.alert?.subtitle, "Print in Parts")
        XCTAssertEqual(out.alert?.body, "The printer didn't say why.")
    }

    /// The owner's printers send no code when the print is paused on the printer or in an app (never 0300-8001).
    func testAStopWithNoCodeSaysWhatThatMostLikelyMeans() {
        var paused = Printer(id: "x2d", name: "X2D", state: "PAUSE")
        XCTAssertEqual(GlanceContent.stopNoticeBody(paused), "The printer reported no problem. It was probably paused on the printer or in an app.")
        paused.printError = "0300-8003"
        XCTAssertEqual(GlanceContent.stopNoticeBody(paused), "The camera spotted what looks like spaghetti.")
        paused.printError = nil
        paused.hmsCode = "0503-0000-0003-0027"
        XCTAssertEqual(GlanceContent.stopNoticeBody(paused), "Error 0503-0000-0003-0027")
        XCTAssertEqual(GlanceContent.stopNoticeBody(Printer(id: "x2d", name: "X2D", state: "FAILED")), "The printer didn't say why.")
    }

    func testEveryHMSCodeInTheReportInOrder() {
        let printObj: [String: Any] = ["hms": [
            ["attr": 0x0500_0200, "code": 0x0003_000A],
            ["attr": 0, "code": 0],
            "not an entry",
            ["attr": 0x0700_2000, "code": 0x0002_0001],
        ] as [Any]]
        XCTAssertEqual(BambuPrint.hmsCodes(printObj), ["0500-0200-0003-000A", "0700-2000-0002-0001"])
        XCTAssertEqual(BambuPrint.row(id: "x2d", name: "X2D", printObj: printObj, online: true).hmsCode, "0500-0200-0003-000A", "a row read on its own leads with the first")
        XCTAssertEqual(BambuPrint.hmsCodes([:]), [])
        XCTAssertEqual(BambuPrint.hmsCodes(["hms": "garbage"]), [])
    }

    /// A message that showed a minute or more before the stop was there already. One that came with the stop,
    /// or in the minute before it, explains it.
    func testTheStopsCodeSkipsMessagesThatStoodThroughThePrint() {
        let stop = Date(timeIntervalSince1970: 1_700_000_000)
        let standing = "0500-0200-0003-000A"
        let runout = "0700-2000-0002-0001"
        let seen = [standing: stop - 600]
        XCTAssertNil(BambuPrint.stopHMSCode([standing], firstSeen: seen, stoppedAt: stop))
        XCTAssertEqual(BambuPrint.stopHMSCode([standing, runout], firstSeen: seen, stoppedAt: stop), runout, "new with the stop, behind the standing one")
        XCTAssertEqual(BambuPrint.stopHMSCode([standing], firstSeen: [standing: stop - 59], stoppedAt: stop), standing, "listed a report before the pause")
        XCTAssertNil(BambuPrint.stopHMSCode([standing], firstSeen: [standing: stop - 60], stoppedAt: stop), "a minute is standing")
        XCTAssertNil(BambuPrint.stopHMSCode([], firstSeen: seen, stoppedAt: stop))
    }

    func testHeatingUnderRunningIsStarting() {
        func row(_ printObj: [String: Any]) -> Printer {
            BambuPrint.row(id: "x2d", name: "X2D", printObj: printObj, online: true)
        }
        let heating: [String: Any] = [
            "gcode_state": "RUNNING", "stg_cur": 2, "layer_num": 0, "mc_percent": 0,
            "nozzle_temper": 186.5, "nozzle_target_temper": 220, "bed_temper": 48.2, "bed_target_temper": 60,
        ]
        let starting = row(heating)
        XCTAssertEqual(starting.state, "PREPARE")
        XCTAssertEqual(starting.stage, "Heating")
        XCTAssertEqual(starting.nozzleTemp, Temp(current: 186, target: 220))
        XCTAssertEqual(GlanceContent.heatLine(starting), "Nozzle 186 / 220° · Bed 48 / 60°")
        XCTAssertEqual(GlanceContent.strip(row: starting).title, "Heating")

        var noLayerYet = heating
        noLayerYet["layer_num"] = nil
        XCTAssertEqual(row(noLayerYet).state, "PREPARE", "a new job's layer arrives later")

        var printing = heating
        printing["stg_cur"] = 0
        printing["layer_num"] = 1
        XCTAssertEqual(row(printing).state, "RUNNING")
        XCTAssertNil(row(printing).nozzleTemp, "no temperatures while printing, so rows stay equal")

        var swap = heating
        swap["stg_cur"] = 4
        swap["layer_num"] = 37
        XCTAssertEqual(row(swap).state, "RUNNING", "a filament change mid-print is printing")

        var paused = heating
        paused["gcode_state"] = "PAUSE"
        XCTAssertEqual(row(paused).state, "PAUSE")
        XCTAssertNil(row(paused).nozzleTemp)

        XCTAssertEqual(row(["gcode_state": "PREPARE", "gcode_file_prepare_percent": "40"]).state, "PREPARE")
    }

    func testHeatLine() {
        var row = Printer(id: "x2d", name: "X2D", state: "PREPARE")
        XCTAssertNil(GlanceContent.heatLine(row))
        row.nozzleTemp = Temp(current: 45, target: 0)
        row.bedTemp = Temp(current: 48, target: 60)
        row.chamberTemp = Temp(current: 30, target: 0)
        XCTAssertEqual(GlanceContent.heatLine(row), "Nozzle 45° · Bed 48 / 60°", "chamber hidden while it isn't heating")
        row.chamberTemp = Temp(current: 31, target: 45)
        XCTAssertEqual(GlanceContent.heatLine(row), "Nozzle 45° · Bed 48 / 60° · Chamber 31 / 45°")
        row.state = "RUNNING"
        XCTAssertNil(GlanceContent.heatLine(row))
    }

    func testPackedTemperatures() {
        XCTAssertEqual(BambuPrint.packedTemp(14_418_140), Temp(current: 220, target: 220))
        XCTAssertEqual(BambuPrint.packedTemp(3_604_535), Temp(current: 55, target: 55))
        XCTAssertEqual(BambuPrint.packedTemp(45), Temp(current: 45, target: 0), "under 65536: no target")
        XCTAssertEqual(BambuPrint.packedTemp(186 | 220 << 16), Temp(current: 186, target: 220))
        XCTAssertNil(BambuPrint.packedTemp(-1))
        XCTAssertNil(BambuPrint.packedTemp(nil))
    }

    /// Values from a real X2D report: the left nozzle (id 1) is down at 220°, the other idles at 45°.
    func testDualNozzleReadsTheActiveNozzle() {
        var x2d: [String: Any] = [
            "nozzle_temper": 199.0,
            "nozzle_target_temper": 0.0,
            "bed_temper": 55.0,
            "bed_target_temper": 55.0,
            "device": [
                "extruder": [
                    "state": 33042,
                    "info": [["id": 0, "temp": 45], ["id": 1, "temp": 14_418_140]],
                ],
                "bed": ["info": ["temp": 3_604_535], "state": 2],
                "bed_temp": 3_604_535,
                "ctc": ["info": ["temp": 34], "state": 0],
            ],
        ]
        XCTAssertEqual(BambuPrint.nozzleTemp(x2d), Temp(current: 220, target: 220), "top-level nozzle ignored")
        XCTAssertEqual(BambuPrint.bedTemp(x2d), Temp(current: 55, target: 55))
        XCTAssertEqual(BambuPrint.chamberTemp(x2d), Temp(current: 34, target: 0))

        x2d["device"] = ["extruder": ["state": 2 | 0 << 4, "info": [["id": 1, "temp": 45], ["id": 0, "temp": 186 | 220 << 16]]]]
        XCTAssertEqual(BambuPrint.nozzleTemp(x2d), Temp(current: 186, target: 220), "matched by id, not position")
        XCTAssertEqual(BambuPrint.bedTemp(x2d), Temp(current: 55, target: 55), "top-level bed without a device block")
    }

    func testSingleNozzleReadsTopLevelFields() {
        let a1: [String: Any] = [
            "nozzle_temper": 186.9375,
            "nozzle_target_temper": 220,
            "bed_temper": 47.96875,
            "bed_target_temper": 60,
            "chamber_temper": 5,
        ]
        XCTAssertEqual(BambuPrint.nozzleTemp(a1), Temp(current: 186, target: 220), "cut off, not rounded")
        XCTAssertEqual(BambuPrint.bedTemp(a1), Temp(current: 47, target: 60))
        XCTAssertEqual(BambuPrint.chamberTemp(a1), Temp(current: 5, target: 0), "placeholder without a sensor")
        XCTAssertNil(BambuPrint.nozzleTemp([:]))

        let h2d: [String: Any] = ["chamber_temper": 49, "ctt": 60, "device": ["ctc": ["info": ["temp": 48 | 60 << 16]]]]
        XCTAssertEqual(BambuPrint.chamberTemp(h2d), Temp(current: 48, target: 60), "device.ctc wins, like Bambu Studio")
        XCTAssertEqual(BambuPrint.chamberTemp(["chamber_temper": 49, "ctt": 60]), Temp(current: 49, target: 60))
    }

    func testNestedObjectsMergeKeyByKey() {
        var dst: [String: Any] = [
            "gcode_state": "PREPARE",
            "device": [
                "bed": ["info": ["temp": 3_604_535]],
                "extruder": ["state": 33042, "info": [["id": 0, "temp": 45], ["id": 1, "temp": 100]]],
            ],
            "hms": [["attr": 1, "code": 2]],
        ]
        BambuPrint.merge(&dst, incoming: [
            "device": ["extruder": ["info": [["id": 1, "temp": 150 | 220 << 16]]]],
            "hms": [],
        ])
        XCTAssertEqual(BambuPrint.bedTemp(dst), Temp(current: 55, target: 55), "bed kept")
        let extruder = (dst["device"] as? [String: Any])?["extruder"] as? [String: Any]
        XCTAssertEqual(extruder?["state"] as? Int, 33042, "state kept")
        XCTAssertEqual((extruder?["info"] as? [Any])?.count, 1, "arrays are replaced whole")
        XCTAssertEqual((dst["hms"] as? [Any])?.count, 0)
        XCTAssertEqual(dst["gcode_state"] as? String, "PREPARE")
    }

    private func label(_ stg: Int) -> String? {
        BambuPrint.stageLabel(state: "PREPARE", printObj: ["stg_cur": stg])
    }
}
