import Darwin
import Foundation

/// Bambu SSDP on UDP 1990/2021 multicast. Access code is never in the packet.
enum PrinterDiscovery {
    struct Hit: Equatable, Hashable, Identifiable, Sendable {
        var ip: String
        var serial: String
        var name: String
        var model: String

        var id: String { serial.isEmpty ? ip : serial }
    }

    static let timeout: TimeInterval = 4

    /// `DevModel.bambu.com` code to the name on the box. Unknown codes show as sent.
    static func modelName(_ code: String) -> String {
        modelNames[code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()] ?? code
    }

    /// Bambu Studio `resources/printers/<code>.json` (`printer_type`). X1 firmware has sent both forms.
    private static let modelNames: [String: String] = [
        "3DPRINTER-X1-CARBON": "X1 Carbon",
        "BL-P001": "X1 Carbon",
        "3DPRINTER-X1": "X1",
        "BL-P002": "X1",
        "C11": "P1P",
        "C12": "P1S",
        "C13": "X1E",
        "N1": "A1 mini",
        "N2S": "A1",
        "N6": "X2D",
        "N7": "P2S",
        "N9": "A2L",
        "O1C": "H2C",
        "O1C2": "H2C",
        "O1D": "H2D",
        "O1E": "H2D Pro",
        "O1S": "H2S",
    ]

    /// A Bambu reply that came from `source`, the address the packet was sent from. Its `Location` must be that
    /// same address, on a home or office network (`isLANAddress`): anything else on the Wi-Fi could otherwise
    /// point rediscovery, and the access code, at another host.
    static func parse(_ packet: String, from source: String) -> Hit? {
        var location = ""
        var usn = ""
        var name = ""
        var model = ""
        var nt = ""
        var st = ""
        for raw in packet.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "location": location = value
            case "usn": usn = value
            case "devname.bambu.com": name = value
            case "devmodel.bambu.com": model = value
            case "nt": nt = value
            case "st": st = value
            default: break
            }
        }
        guard let ip = host(fromLocation: location), ip == source, isLANAddress(ip) else { return nil }
        let bambu = nt.localizedCaseInsensitiveContains("bambulab")
            || st.localizedCaseInsensitiveContains("bambulab")
            || !name.isEmpty
            || !model.isEmpty
        guard bambu else { return nil }
        return Hit(ip: ip, serial: serial(fromUSN: usn), name: name, model: model)
    }

    /// Returns saved serials whose reply has a different IP. The first reply wins when two serials differ only by case.
    static func ipChanges(saved: [PrinterSettings], hits: [Hit]) -> [(serial: String, ip: String)] {
        var ipBySerial: [String: String] = [:]
        for hit in hits {
            let key = PrinterSettings.normalizedSerial(hit.serial)
            let ip = hit.ip.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !ip.isEmpty else { continue }
            if ipBySerial[key] == nil {
                ipBySerial[key] = ip
            }
        }
        var out: [(serial: String, ip: String)] = []
        for printer in saved {
            let key = PrinterSettings.normalizedSerial(printer.serial)
            guard !key.isEmpty, let ip = ipBySerial[key] else { continue }
            if ip == printer.ip.trimmingCharacters(in: .whitespacesAndNewlines) { continue }
            out.append((printer.serial, ip))
        }
        return out
    }

    static func scan(timeout: TimeInterval = timeout) async -> [Hit] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: collect(timeout: timeout))
            }
        }
    }

    private static let multicast = "239.255.255.250"
    private static let ports: [UInt16] = [1990, 2021]
    private static let msearch = Data(
        """
        M-SEARCH * HTTP/1.1\r
        HOST: 239.255.255.250:1990\r
        MAN: "ssdp:discover"\r
        ST: urn:bambulab-com:device:3dprinter:1\r
        MX: 3\r
        \r

        """.utf8
    )

    private static func host(fromLocation raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let url = URL(string: s), let host = url.host, !host.isEmpty {
            return host
        }
        return s.split(separator: "/").first.map(String.init) ?? s
    }

    /// An IPv4 address on a private network (10/8, 172.16/12, 192.168/16), link-local (169.254/16), or behind
    /// carrier-grade NAT (100.64/10), where a printer on the Wi-Fi gets its address. Not loopback, multicast, or
    /// broadcast, and nothing on the internet.
    static func isLANAddress(_ ip: String) -> Bool {
        var address = in_addr()
        guard !ip.utf8.contains(0), inet_pton(AF_INET, ip, &address) == 1 else { return false }
        let n = UInt32(bigEndian: address.s_addr)
        return n >> 24 == 10 || n >> 20 == 0xAC1 || n >> 16 == 0xC0A8 || n >> 16 == 0xA9FE || n >> 22 == 0x191
    }

    private static func serial(fromUSN raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("uuid:") {
            return String(s.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        }
        if let range = s.range(of: "::", options: .backwards) {
            return String(s[range.upperBound...])
        }
        return s
    }

    private static func collect(timeout: TimeInterval) -> [Hit] {
        var fds: [Int32] = []
        for port in ports {
            if let fd = udpSocket(port: port) { fds.append(fd) }
        }
        if let fd = udpSocket(port: 0) { fds.append(fd) }
        guard !fds.isEmpty else { return [] }

        let lock = NSLock()
        var hits: [String: Hit] = [:]
        let queue = DispatchQueue(label: "local.PrintGlance.ssdp")
        let sources: [DispatchSourceRead] = fds.map { fd in
            sendMSearch(fd)
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler {
                var buf = [UInt8](repeating: 0, count: 4096)
                var from = sockaddr_in()
                var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, &buf, buf.count, 0, $0, &fromLength)
                    }
                }
                guard n > 0, from.sin_family == sa_family_t(AF_INET) else { return }
                let source = dotted(UInt32(bigEndian: from.sin_addr.s_addr))
                let text = String(bytes: buf[0..<n], encoding: .utf8)
                    ?? String(bytes: buf[0..<n], encoding: .ascii)
                guard let text, let hit = parse(text, from: source) else { return }
                lock.lock()
                hits[hit.id] = hit
                lock.unlock()
            }
            src.setCancelHandler { close(fd) }
            src.resume()
            return src
        }

        Thread.sleep(forTimeInterval: timeout)
        sources.forEach { $0.cancel() }
        lock.lock()
        let result = hits.values.sorted {
            ($0.name, $0.ip, $0.serial) < ($1.name, $1.ip, $1.serial)
        }
        lock.unlock()
        return result
    }

    private static func dotted(_ n: UInt32) -> String {
        [24, 16, 8, 0].map { String((n >> UInt32($0)) & 0xFF) }.joined(separator: ".")
    }

    private static func udpSocket(port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bound != 0 {
            close(fd)
            return nil
        }
        var mreq = ip_mreq()
        inet_pton(AF_INET, multicast, &mreq.imr_multiaddr)
        mreq.imr_interface.s_addr = INADDR_ANY
        setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size))
        var ttl: UInt8 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1)
        return fd
    }

    private static func sendMSearch(_ fd: Int32) {
        for port in ports {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            inet_pton(AF_INET, multicast, &addr.sin_addr)
            msearch.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = sendto(
                            fd, base, msearch.count, 0, $0,
                            socklen_t(MemoryLayout<sockaddr_in>.size)
                        )
                    }
                }
            }
        }
    }
}
