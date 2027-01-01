import XCTest
@testable import PrintGlance

/// The card before a report and the VoiceOver labels on its printer list.
@MainActor
final class CardPresentationTests: XCTestCase {
    func testBeforeAnyPrinterReportsTheCardSaysWhy() {
        XCTAssertEqual(GlanceContent.placeholderHeadline(.needsSetup), "Add your printer")
        XCTAssertNil(GlanceContent.placeholderDetail(.needsSetup, feedDownReason: nil), "the card offers Add Printer instead")

        XCTAssertEqual(GlanceContent.placeholderHeadline(.connecting), "Connecting")
        XCTAssertEqual(GlanceContent.placeholderDetail(.connecting, feedDownReason: nil), "Connecting to the printer.")

        XCTAssertEqual(GlanceContent.placeholderHeadline(.feedDown), "Can't reach printer")
        XCTAssertEqual(GlanceContent.placeholderHeadline(.feedDown), GlanceContent.strip(.feedDown).accessibilityLabel, "as the menu bar says")
        XCTAssertEqual(
            GlanceContent.placeholderDetail(.feedDown, feedDownReason: "connect timed out"),
            "It may be switched off. If it's on, check Wi-Fi and the IP address."
        )
        XCTAssertEqual(
            GlanceContent.placeholderDetail(.feedDown, feedDownReason: "ECONNREFUSED"),
            "It may be switched off or still starting up. If it's on, check the IP address on the printer's LAN or Network page."
        )
        XCTAssertEqual(
            GlanceContent.placeholderDetail(.feedDown, feedDownReason: "MQTT CONNACK 5"),
            "The access code was rejected. Check the access code on the printer's LAN or Network page."
        )

        let empty = FeedResult.doc(PrintDoc(v: 1, printers: []))
        XCTAssertEqual(GlanceContent.placeholderHeadline(empty), "No printer")
        XCTAssertNil(GlanceContent.placeholderDetail(empty, feedDownReason: nil), "not said twice")
    }

    func testAListRowSaysWhatTheMenuBarSays() {
        XCTAssertEqual(GlanceContent.listAccessibilityLabel(Rows.printing()), "X2D, printing, 52 percent, finish 16:25, layer 18 / 29")
        XCTAssertEqual(GlanceContent.listAccessibilityLabel(Rows.failed()), "X2D, failed, 37 percent", "how far it got")
        var canceled = Rows.failed()
        canceled.printError = GlanceContent.cancelCode
        XCTAssertEqual(GlanceContent.listAccessibilityLabel(canceled), "X2D, canceled, 37 percent")
        for row in [Rows.starting(), Rows.printing(), Rows.paused(hms: nil), Rows.failed(), canceled, Rows.finished(), Rows.idle()] {
            XCTAssertEqual(GlanceContent.listAccessibilityLabel(row), GlanceContent.strip(row: row).accessibilityLabel, row.state)
        }
    }

    func testListReadsTheVisibleSlotAndConnectionProblem() {
        let paused = Rows.paused(hms: "0701-2200-0002-0001")
        XCTAssertEqual(GlanceContent.listAccessibilityLabel(paused), "X2D, paused, 52 percent, layer 18 / 29, B3 is out of filament")
        XCTAssertEqual(GlanceContent.listAccessibilityLabel(Rows.offline(was: "RUNNING")), "X2D, offline, connection lost")
        var offline = Rows.offline(was: "IDLE")
        XCTAssertEqual(GlanceContent.listAccessibilityLabel(offline), "X2D, offline")
        offline.codeRejected = true
        XCTAssertEqual(GlanceContent.listAccessibilityLabel(offline), "X2D, offline, code rejected")
        offline.codeRejected = false
        offline.awaitingState = true
        XCTAssertEqual(GlanceContent.listAccessibilityLabel(offline), "X2D, offline, awaiting status")
    }
}
