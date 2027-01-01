import Network
import XCTest
@testable import PrintGlance

final class MQTT311ClientTests: XCTestCase {
    func testReconnectBackoffCapsAt30s() {
        XCTAssertEqual(MQTT311Client.reconnectDelaySeconds(attempt: 1), 1)
        XCTAssertEqual(MQTT311Client.reconnectDelaySeconds(attempt: 2), 2)
        XCTAssertEqual(MQTT311Client.reconnectDelaySeconds(attempt: 3), 4)
        XCTAssertEqual(MQTT311Client.reconnectDelaySeconds(attempt: 4), 8)
        XCTAssertEqual(MQTT311Client.reconnectDelaySeconds(attempt: 5), 16)
        XCTAssertEqual(MQTT311Client.reconnectDelaySeconds(attempt: 6), 30)
        XCTAssertEqual(MQTT311Client.reconnectDelaySeconds(attempt: 20), 30)
        XCTAssertEqual(MQTT311Client.reconnectDelaySeconds(attempt: 0), 1)
        XCTAssertEqual(
            MQTT311Client.reconnectDelayNanoseconds(attempt: 1),
            1_000_000_000
        )
    }

    func testFailReasonWaitingRefused() {
        XCTAssertEqual(
            MQTT311Client.failReason(for: .waiting(.posix(.ECONNREFUSED))),
            "ECONNREFUSED"
        )
        XCTAssertEqual(
            MQTT311Client.failReason(for: .failed(.posix(.ECONNREFUSED))),
            "ECONNREFUSED"
        )
        XCTAssertEqual(MQTT311Client.failToken(.posix(.ECONNREFUSED)), "ECONNREFUSED")
        XCTAssertTrue(MQTT311Client.isTerminalWaitError(.posix(.ECONNREFUSED)))
    }

    func testFailReasonWaitingNonRefusedIsNil() {
        XCTAssertNil(MQTT311Client.failReason(for: .waiting(.posix(.EAGAIN))))
        XCTAssertNil(MQTT311Client.failReason(for: .waiting(.posix(.ETIMEDOUT))))
        XCTAssertFalse(MQTT311Client.isTerminalWaitError(.posix(.ETIMEDOUT)))
        XCTAssertFalse(MQTT311Client.isTerminalWaitError(.posix(.EAGAIN)))
    }

    func testRemainingLengthRoundTrip() {
        for n in [0, 1, 127, 128, 16383] {
            let encoded = MQTT311Client.encodeRemainingLength(n)
            var packet = Data([0x10])
            packet.append(encoded)
            packet.append(Data(repeating: 0, count: n))
            let decoded = MQTT311Client.decodeRemainingLength([UInt8](packet), start: 1)
            XCTAssertEqual(decoded?.0, n, "n=\(n)")
        }
        // drain decodes from at most 5 header bytes: the largest length fits, a fifth continuation byte does not.
        let maxHeader = [UInt8(0x30)] + [UInt8](MQTT311Client.encodeRemainingLength(268_435_455))
        XCTAssertEqual(MQTT311Client.decodeRemainingLength(maxHeader, start: 1)?.0, 268_435_455)
        XCTAssertNil(MQTT311Client.decodeRemainingLength([0x30, 0x80, 0x80, 0x80, 0x80], start: 1))
    }

    func testTakingPacketsLeavesOnlyThePartialOne() {
        let a: [UInt8] = [0x30, 0x03, 0x00, 0x01, 0x61]
        let b: [UInt8] = [0xD0, 0x00]
        var buffer = a + b + [0x30, 0x05, 0x00]
        let (packets, failure) = MQTT311Client.takePackets(from: &buffer)
        XCTAssertEqual(packets, [a, b])
        XCTAssertNil(failure)
        XCTAssertEqual(buffer, [0x30, 0x05, 0x00], "the partial packet waits for the next read")

        var header: [UInt8] = [0x30, 0x80, 0x80]
        XCTAssertTrue(MQTT311Client.takePackets(from: &header).packets.isEmpty)
        XCTAssertEqual(header, [0x30, 0x80, 0x80], "a header still arriving is kept")

        var empty: [UInt8] = []
        XCTAssertTrue(MQTT311Client.takePackets(from: &empty).packets.isEmpty)
    }

    func testTakingPacketsStopsAtBytesNoPacketCanStartWith() {
        var garbage: [UInt8] = [0xD0, 0x00, 0x30, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]
        let (packets, failure) = MQTT311Client.takePackets(from: &garbage)
        XCTAssertEqual(packets, [[0xD0, 0x00]], "what came before is still read")
        XCTAssertEqual(failure, "malformed packet")

        var huge: [UInt8] = [0x30, 0x80, 0x80, 0x80, 0x03] // 6 MB announced, nothing sent
        XCTAssertEqual(MQTT311Client.takePackets(from: &huge).failure, "packet too large")
    }

    /// Bytes read are dropped from the front as packets are taken, however many go through.
    func testTakingPacketsKeepsTheBufferSmall() {
        let packet: [UInt8] = [0x30, 0x80, 0x08] + [UInt8](repeating: 0x61, count: 1024)
        var buffer: [UInt8] = []
        for _ in 0..<2_000 { // 2 MB, read a packet and a half at a time
            buffer += packet + packet.prefix(500)
            _ = MQTT311Client.takePackets(from: &buffer)
            buffer += packet.dropFirst(500)
            XCTAssertEqual(MQTT311Client.takePackets(from: &buffer).packets.count, 1)
        }
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertLessThan(buffer.capacity, 16 << 10)
    }
}
