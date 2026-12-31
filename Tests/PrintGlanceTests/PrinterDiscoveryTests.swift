import XCTest
@testable import PrintGlance

final class PrinterDiscoveryTests: XCTestCase {
    func testParseSSDPReplyIntoIPSerialName() throws {
        let notify = """
        NOTIFY * HTTP/1.1\r
        HOST: 239.255.255.250:1990\r
        SERVER: UPnP/1.0\r
        LOCATION: 192.168.1.10\r
        NT: urn:bambulab-com:device:3dprinter:1\r
        NTS: ssdp:alive\r
        USN: 01P00A123456789\r
        CACHE-CONTROL: max-age=1800\r
        DevModel.bambu.com: C12\r
        DevName.bambu.com: Studio P1S\r
        DevConnect.bambu.com: lan\r
        AccessCode: must-not-fill\r
        """
        let hit = try XCTUnwrap(PrinterDiscovery.parse(notify, from: "192.168.1.10"))
        XCTAssertEqual(hit.ip, "192.168.1.10")
        XCTAssertEqual(hit.serial, "01P00A123456789")
        XCTAssertEqual(hit.name, "Studio P1S")
        XCTAssertEqual(hit.model, "C12")

        let reply = """
        HTTP/1.1 200 OK\r
        Location: http://192.168.1.20/\r
        ST: urn:bambulab-com:device:3dprinter:1\r
        USN: uuid:ABC123XYZ\r
        DevName.bambu.com: X1C\r
        """
        let http = try XCTUnwrap(PrinterDiscovery.parse(reply, from: "192.168.1.20"))
        XCTAssertEqual(http.ip, "192.168.1.20")
        XCTAssertEqual(http.serial, "ABC123XYZ")
        XCTAssertEqual(http.name, "X1C")

        let tv = """
        NOTIFY * HTTP/1.1\r
        LOCATION: http://192.168.1.30:8008/ssdp/device-desc.xml\r
        NT: urn:dial-multiscreen-org:service:dial:1\r
        USN: uuid:deadbeef\r
        """
        XCTAssertNil(PrinterDiscovery.parse(tv, from: "192.168.1.30"))
        XCTAssertNil(PrinterDiscovery.parse("garbage", from: "192.168.1.30"))
        XCTAssertNil(PrinterDiscovery.parse("", from: "192.168.1.30"))
    }

    func testLocationMustMatchTheSenderOnTheLAN() {
        func reply(_ ip: String) -> String {
            "HTTP/1.1 200 OK\r\nLocation: http://\(ip):80/desc.xml\r\nST: urn:bambulab-com:device:3dprinter:1\r\nUSN: example\r\n"
        }
        for ip in ["10.2.3.4", "172.16.0.5", "172.31.90.1", "192.168.0.25", "100.64.0.1", "100.127.0.1", "169.254.10.9"] {
            XCTAssertEqual(PrinterDiscovery.parse(reply(ip), from: ip)?.ip, ip)
            XCTAssertNil(PrinterDiscovery.parse(reply(ip), from: "192.168.0.50"))
        }
        for ip in ["172.15.0.1", "172.32.0.1", "100.63.0.1", "100.128.0.1", "192.0.2.30", "127.0.0.1",
                   "224.0.0.1", "255.255.255.255", "0.0.0.0", "printer.local", "192.168.0.9.invalid", "10..0.1"] {
            XCTAssertNil(PrinterDiscovery.parse(reply(ip), from: ip))
        }
    }

    func testIpChangesMatchesSerialAndSkipsSameAddress() {
        let saved = [
            PrinterSettings(ip: "192.0.2.10", serial: "01P00A123456789", accessCode: "c", name: "A"),
        ]
        let moved = PrinterDiscovery.ipChanges(
            saved: saved,
            hits: [hit("192.0.2.20", "01p00a123456789")]
        )
        XCTAssertEqual(moved.map(\.serial), ["01P00A123456789"])
        XCTAssertEqual(moved.map(\.ip), ["192.0.2.20"])

        let same = PrinterDiscovery.ipChanges(
            saved: saved,
            hits: [hit("192.0.2.10", "01P00A123456789")]
        )
        XCTAssertTrue(same.isEmpty)

        let other = PrinterDiscovery.ipChanges(
            saved: saved,
            hits: [hit("192.0.2.30", "OTHER")]
        )
        XCTAssertTrue(other.isEmpty)

        let blank = PrinterDiscovery.ipChanges(
            saved: saved,
            hits: [hit("192.0.2.40", "")]
        )
        XCTAssertTrue(blank.isEmpty)

        let firstCase = PrinterDiscovery.ipChanges(
            saved: saved,
            hits: [hit("192.0.2.20", "01p00a123456789"), hit("192.0.2.30", "01P00A123456789")]
        )
        XCTAssertEqual(firstCase.map(\.ip), ["192.0.2.20"])
    }

    func testModelCodesBecomeMarketingNames() {
        XCTAssertEqual(PrinterDiscovery.modelName("C12"), "P1S")
        XCTAssertEqual(PrinterDiscovery.modelName("BL-P001"), "X1 Carbon")
        XCTAssertEqual(PrinterDiscovery.modelName("3DPrinter-X1-Carbon"), "X1 Carbon", "older X1 firmware")
        XCTAssertEqual(PrinterDiscovery.modelName(" n2s "), "A1")
        XCTAssertEqual(PrinterDiscovery.modelName("O1E"), "H2D Pro")
        XCTAssertEqual(PrinterDiscovery.modelName("N8"), "N8", "unknown codes show as sent")
        XCTAssertEqual(PrinterDiscovery.modelName(""), "")
    }

    private func hit(_ ip: String, _ serial: String) -> PrinterDiscovery.Hit {
        PrinterDiscovery.Hit(ip: ip, serial: serial, name: "", model: "")
    }
}
