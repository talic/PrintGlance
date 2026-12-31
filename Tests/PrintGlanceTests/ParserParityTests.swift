import Foundation
import XCTest
@testable import PrintGlance

final class ParserParityTests: XCTestCase {
    /// The fixture's cases when this was written. Fewer means cases were lost, and an empty list would pass
    /// without comparing anything. Raise it when adding cases; `Tests/Feed/test_parser_parity.py` keeps the same floor.
    static let minimumCases = 12
    /// Each kind of check the fixture can ask for. Every one must run at least once.
    static let checks: Set<String> = ["job", "filament", "state", "remainingS"]

    func testAppMatchesTheSharedParserFixture() throws {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "parser-parity", withExtension: "json", subdirectory: "Fixtures")
        )
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, Self.minimumCases, "parser-parity.json lost cases")
        var ids = Set<String>()
        var ran = Set<String>()
        for item in cases {
            let id = try XCTUnwrap(item["id"] as? String)
            XCTAssertFalse(id.isEmpty)
            XCTAssertTrue(ids.insert(id).inserted, "duplicate parser case \(id)")
            let printObj = try XCTUnwrap(item["print"] as? [String: Any], "\(id) has no print object")
            let asks = Self.checks.intersection(item.keys)
            XCTAssertFalse(asks.isEmpty, "\(id) checks nothing; it needs one of \(Self.checks.sorted())")
            ran.formUnion(asks)
            if asks.contains("job") {
                let job = try XCTUnwrap(item["job"] as? String, "\(id) has an invalid job expectation")
                XCTAssertEqual(
                    BambuPrint.jobLabel(printObj),
                    job,
                    "\(id): BambuPrint.jobLabel in Sources/PrintGlance/BambuSnapshot.swift is the source of truth. Update bambu.job_label to match it."
                )
            }
            if asks.contains("filament") {
                let filament = try XCTUnwrap(item["filament"] as? String, "\(id) has an invalid filament expectation")
                XCTAssertEqual(
                    BambuPrint.activeFilament(printObj).type,
                    filament,
                    "\(id): BambuPrint.activeFilament is the source of truth. Update bambu.active_filament and bambu._find_ams_tray to match it."
                )
            }
            if asks.contains("state") {
                let state = try XCTUnwrap(item["state"] as? String, "\(id) has an invalid state expectation")
                XCTAssertEqual(
                    BambuPrint.row(id: "x", name: "X", printObj: printObj, online: true).state,
                    state,
                    "\(id): BambuPrint.row and BambuPrint.isStartSequence are the source of truth. Update bambu.is_start_sequence to match them."
                )
            }
            if asks.contains("remainingS") {
                let remaining = try XCTUnwrap(item["remainingS"] as? Int, "\(id) has an invalid remainingS expectation")
                let row = BambuPrint.row(id: "x", name: "X", printObj: printObj, online: true)
                XCTAssertEqual(
                    row.remainingS,
                    remaining,
                    "\(id): BambuPrint.row caps remaining time at 30 days. Update bambu.printer_row to use MAX_REMAINING_MIN."
                )
            }
        }
        XCTAssertEqual(ran, Self.checks, "every kind of check runs at least once")
    }
}
