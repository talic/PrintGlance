import Foundation
import Network
import Security

/// What `GlanceModel` needs from a printer connection. `MQTT311Client` is the real one; tests drive a fake.
/// Callbacks arrive on the main queue.
protocol MQTTSession: AnyObject {
    var onConnect: (() -> Void)? { get set }
    var onDisconnect: ((String?) -> Void)? { get set }
    var onMessage: ((String, Data) -> Void)? { get set }
    /// `serial` is the printer's: a certificate that names another printer is refused before the access code
    /// is sent. Nil accepts any certificate.
    func connect(host: String, port: UInt16, clientID: String, username: String, password: String, serial: String?)
    func subscribe(_ topic: String)
    func publish(topic: String, payload: Data)
    func disconnect()
}

/// Minimal MQTT 3.1.1 client (connect, subscribe QoS 0, publish QoS 0, ping).
final class MQTT311Client: MQTTSession, @unchecked Sendable {
    var onConnect: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onMessage: ((String, Data) -> Void)?

    private var connection: NWConnection?
    /// An array lets each read compact the partial packet in place, releasing earlier packets.
    private var buffer: [UInt8] = []
    private var pingTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "local.PrintGlance.mqtt")
    private let keepAlive: UInt16 = 30
    /// A PINGREQ goes out at each interval. Silence through the next interval ends the session.
    private let pingInterval: TimeInterval
    private var packetID: UInt16 = 1
    /// Bumped on each `connect` and `disconnect`, on the caller's thread, and when the socket fails, on `queue`.
    /// Every callback checks it again on the main queue, so one from a socket since replaced or closed is dropped.
    private var generationValue: UInt64 = 0
    private let generationLock = NSLock()
    /// PINGREQ sent and nothing received since. Still set at the next tick means the link is dead.
    private var awaitingPong = false
    /// The broker's CONNACK came this session. It must come first. Touched on `queue`.
    private var acknowledged = false
    /// The serial the certificate named when it wasn't the one dialed. Touched on `queue`.
    private var wrongSerial: String?

    /// The reason a dial ends with when the certificate names another printer, followed by that serial.
    static let wrongSerialReason = "serial mismatch"

    /// The largest packet accepted. A full report is tens of KB; the length field allows 256 MB, which a
    /// device impersonating the printer could use to make the app buffer that much.
    static let maxPacketSize = 4 << 20

    /// `pingInterval` is for tests; a printer gets the default.
    init(pingInterval: TimeInterval = 20) {
        self.pingInterval = pingInterval
    }

    deinit {
        // Nothing else holds the client, so no block on `queue` is using its state. Queued blocks hold it
        // weakly and find it gone.
        pingTimer?.cancel()
        connection?.cancel()
    }

    /// 1s, 2s, 4s, 8s, 16s, then 30s. `attempt` is 1 after the first drop.
    static func reconnectDelaySeconds(attempt: Int) -> TimeInterval {
        let n = max(attempt, 1)
        let shift = min(n - 1, 5)
        return min(30, TimeInterval(1 << shift))
    }

    static func reconnectDelayNanoseconds(attempt: Int) -> UInt64 {
        UInt64(reconnectDelaySeconds(attempt: attempt) * 1_000_000_000)
    }

    /// Stable token for glance copy. Do not interpolate `NWError` for refused.
    static func failToken(_ error: NWError) -> String {
        if case .posix(.ECONNREFUSED) = error { return "ECONNREFUSED" }
        return "\(error)"
    }

    /// True if `.waiting` should fail the attempt instead of retrying in Network.framework.
    static func isTerminalWaitError(_ error: NWError) -> Bool {
        if case .posix(.ECONNREFUSED) = error { return true }
        return false
    }

    /// Reason to pass to `fail`, or `nil` to keep waiting (including the 8s GlanceModel timeout).
    static func failReason(for state: NWConnection.State) -> String? {
        switch state {
        case let .failed(err):
            return failToken(err)
        case let .waiting(err) where isTerminalWaitError(err):
            return failToken(err)
        default:
            return nil
        }
    }

    /// The current generation. Read on `queue` and the main queue, so it sits behind a lock.
    var generation: UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generationValue
    }

    /// A new generation for a `connect` or `disconnect`, taken on the caller's thread: a drop already waiting
    /// on the main queue then finds it has moved on.
    private func nextGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        generationValue &+= 1
        return generationValue
    }

    /// Moves past `current` if nothing has yet, and returns the new generation. Nil when a `connect` or
    /// `disconnect` already moved on. One step under the lock, so a `connect` can't land between the check and
    /// the bump and be undone by it.
    private func end(_ current: UInt64) -> UInt64? {
        generationLock.lock()
        defer { generationLock.unlock() }
        guard generationValue == current else { return nil }
        generationValue &+= 1
        return generationValue
    }

    func connect(host: String, port: UInt16, clientID: String, username: String, password: String, serial: String?) {
        let gen = nextGeneration()
        queue.async { [weak self] in
            // A later `connect` or `disconnect` replaced this one before it started.
            guard let self, gen == self.generation else { return }
            self.connectOnQueue(
                host: host, port: port, clientID: clientID, username: username, password: password,
                serial: serial, generation: gen
            )
        }
    }

    private func connectOnQueue(
        host: String,
        port: UInt16,
        clientID: String,
        username: String,
        password: String,
        serial: String?,
        generation: UInt64
    ) {
        pingTimer?.cancel()
        pingTimer = nil
        connection?.cancel()
        connection = nil
        buffer.removeAll()
        awaitingPong = false
        acknowledged = false
        wrongSerial = nil
        // An MQTT string holds at most 65,535 bytes. A longer field ends the dial here, before anything is sent.
        guard let hello = Self.connectPacket(
            clientID: clientID, username: username, password: password, keepAlive: keepAlive
        ) else {
            fail("field too long", generation: generation)
            return
        }
        let tls = NWProtocolTLS.Options()
        // ponytail: trusts any certificate that doesn't name another printer (the printer's is signed by Bambu's
        // own CA), so a device on the LAN can impersonate the printer and read the access code. Upgrade: pin the
        // Bambu CA. The verify block decides; turning peer authentication off would skip it.
        // A printer's certificate names its serial. One that names another printer is a typo in the serial, or
        // another printer now has this IP: refused before CONNECT carries the access code. A name that isn't
        // a serial is let through.
        let expected = serial.map(PrinterSettings.normalizedSerial)
        sec_protocol_options_set_verify_block(
            tls.securityProtocolOptions,
            { [weak self] _, trust, complete in
                let named = PrinterSearch.serial(fromCommonName: Self.leafCommonName(sec_trust_copy_ref(trust).takeRetainedValue()))
                guard let expected, let named, named != expected else { return complete(true) }
                if let self, generation == self.generation { self.wrongSerial = named }
                complete(false)
            },
            queue
        )
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let conn = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? 8883,
            using: params
        )
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, generation == self.generation else { return }
            switch state {
            case .ready:
                self.receiveLoop(generation: generation)
                self.send(hello, generation: generation)
            case .failed, .waiting:
                if let wrong = self.wrongSerial {
                    self.fail("\(Self.wrongSerialReason) \(wrong)", generation: generation)
                } else if let reason = Self.failReason(for: state) {
                    self.fail(reason, generation: generation)
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    /// The common name of the server's own certificate.
    static func leafCommonName(_ trust: SecTrust) -> String? {
        guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return nil }
        var name: CFString?
        SecCertificateCopyCommonName(leaf, &name)
        return name as String?
    }

    func subscribe(_ topic: String) {
        let gen = generation
        queue.async { [weak self] in
            guard let self, gen == self.generation else { return }
            guard let packet = Self.subscribePacket(id: self.nextID(), topic: topic) else {
                self.fail("field too long", generation: gen)
                return
            }
            self.send(packet, generation: gen)
        }
    }

    func publish(topic: String, payload: Data) {
        let gen = generation
        queue.async { [weak self] in
            guard let self, gen == self.generation else { return }
            guard let packet = Self.publishPacket(topic: topic, payload: payload) else {
                self.fail("field too long", generation: gen)
                return
            }
            self.send(packet, generation: gen)
        }
    }

    func disconnect() {
        let gen = nextGeneration()
        // Strong: a client dropped right after `disconnect()` (the iPhone's one-shot fetch) still closes its socket.
        queue.async { [self] in
            guard gen == generation else { return }
            self.pingTimer?.cancel()
            self.pingTimer = nil
            self.connection?.cancel()
            self.connection = nil
            self.buffer.removeAll()
        }
    }

    private func fail(_ reason: String?, generation: UInt64) {
        guard let ended = end(generation) else { return }
        pingTimer?.cancel()
        pingTimer = nil
        connection?.cancel()
        connection = nil
        buffer.removeAll()
        // A drop that lands after the next connect would fail that attempt instead.
        deliver(ended) { $0.onDisconnect?(reason) }
    }

    /// Runs `callback` on the main queue, unless a `connect`, `disconnect`, or failure has moved past `generation`.
    private func deliver(_ generation: UInt64, _ callback: @escaping @Sendable (MQTT311Client) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == self.generation else { return }
            callback(self)
        }
    }

    private func nextID() -> UInt16 {
        packetID = packetID == UInt16.max ? 1 : packetID + 1
        return packetID
    }

    private func send(_ data: Data, generation: UInt64) {
        connection?.send(content: data, completion: .contentProcessed { [weak self] err in
            if let err { self?.fail("\(err)", generation: generation) }
        })
    }

    private func receiveLoop(generation: UInt64) {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, isComplete, err in
            guard let self, generation == self.generation else { return }
            if let err {
                self.fail("\(err)", generation: generation)
                return
            }
            if let data, !data.isEmpty {
                self.buffer.append(contentsOf: data)
                self.drain(generation: generation)
            }
            if isComplete {
                self.fail("closed", generation: generation)
                return
            }
            if generation == self.generation { self.receiveLoop(generation: generation) }
        }
    }

    private func drain(generation: UInt64) {
        let (packets, failure) = Self.takePackets(from: &buffer)
        for packet in packets {
            // A packet before this one ended the session (a refused CONNACK, say).
            guard generation == self.generation else { return }
            handle(packet, generation: generation)
        }
        if let failure { fail(failure, generation: generation) }
    }

    /// Takes the whole packets off the front of `buffer`, oldest first, and leaves a partial one for the next
    /// read. What it takes is removed in place, so `buffer` never holds more than a partial packet and one read.
    /// `failure` says why the bytes can't be read on: a length no header can hold, or a packet over
    /// `maxPacketSize`, refused before its body is buffered.
    static func takePackets(from buffer: inout [UInt8]) -> (packets: [[UInt8]], failure: String?) {
        var packets: [[UInt8]] = []
        var start = 0
        defer { buffer.removeSubrange(0 ..< start) }
        while buffer.count - start >= 2 {
            guard let (len, size) = decodeRemainingLength(buffer, start: start + 1) else {
                // Five bytes hold the longest valid header; anything still undecoded is garbage.
                return (packets, buffer.count - start >= 5 ? "malformed packet" : nil)
            }
            let total = 1 + size + len
            guard total <= maxPacketSize else { return (packets, "packet too large") }
            guard buffer.count - start >= total else { break }
            packets.append(Array(buffer[start ..< start + total]))
            start += total
        }
        return (packets, nil)
    }

    private func handle(_ packet: [UInt8], generation: UInt64) {
        awaitingPong = false
        guard let first = packet.first else { return }
        let type = first >> 4
        // A report before CONNACK must never count as a successful connection.
        guard acknowledged || type == 2 else {
            fail("no CONNACK", generation: generation)
            return
        }
        switch type {
        case 2: // CONNACK
            // Clean session requires a zero session-present flag. MQTT 3.1.1 defines codes 0 through 5.
            guard !acknowledged, packet.count == 4, first == 0x20, packet[1] == 2, packet[2] == 0, packet[3] <= 5 else {
                fail("malformed CONNACK", generation: generation)
                return
            }
            acknowledged = true
            let code = packet[3]
            if code == 0 {
                startPing(generation: generation)
                deliver(generation) { $0.onConnect?() }
            } else {
                fail("MQTT CONNACK \(code)", generation: generation)
            }
        case 3: // PUBLISH
            // A retained message can predate this subscription by any amount.
            guard first & 0x01 == 0 else { return }
            parsePublish(packet, generation: generation)
        case 13: // PINGRESP
            break
        default:
            break
        }
    }

    private func parsePublish(_ packet: [UInt8], generation: UInt64) {
        guard let first = packet.first,
              let (_, size) = Self.decodeRemainingLength(packet, start: 1) else { return }
        let qos = (first >> 1) & 0x03
        var i = 1 + size
        guard i + 2 <= packet.count else { return }
        let tlen = Int(packet[i]) << 8 | Int(packet[i + 1])
        i += 2
        guard i + tlen <= packet.count else { return }
        let topic = String(bytes: packet[i ..< (i + tlen)], encoding: .utf8) ?? ""
        i += tlen
        if qos > 0 { i += 2 }
        guard qos < 3, i <= packet.count else { return }
        let payload = Data(packet[i...])
        deliver(generation) { $0.onMessage?(topic, payload) }
    }

    private func startPing(generation: UInt64) {
        pingTimer?.cancel()
        awaitingPong = false
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + pingInterval, repeating: pingInterval)
        t.setEventHandler { [weak self] in
            guard let self, generation == self.generation else { return }
            if self.awaitingPong {
                self.fail("ping timeout", generation: generation)
                return
            }
            self.awaitingPong = true
            self.send(Data([0xC0, 0x00]), generation: generation)
        }
        t.resume()
        pingTimer = t
    }

    static func decodeRemainingLength(_ data: [UInt8], start: Int) -> (Int, Int)? {
        var multiplier = 1
        var value = 0
        var size = 0
        var i = start
        while i < data.count {
            let encoded = Int(data[i])
            i += 1
            size += 1
            value += (encoded & 127) * multiplier
            if encoded & 128 == 0 { return (value, size) }
            multiplier *= 128
            if size >= 4 { return nil }
        }
        return nil
    }

    static func encodeRemainingLength(_ n: Int) -> Data {
        var x = n
        var out = Data()
        repeat {
            var enc = UInt8(x % 128)
            x /= 128
            if x > 0 { enc |= 0x80 }
            out.append(enc)
        } while x > 0
        return out
    }

    /// The longest string MQTT can carry: its length goes in two bytes.
    static let maxStringBytes = 0xFFFF

    /// `s` with its two-byte length in front, or nil when it is over `maxStringBytes`.
    static func mqttString(_ s: String) -> Data? {
        guard s.utf8.count <= maxStringBytes else { return nil }
        let utf = Data(s.utf8)
        var d = Data([UInt8(utf.count >> 8), UInt8(utf.count & 0xFF)])
        d.append(utf)
        return d
    }

    /// Nil when a field is too long for MQTT.
    static func connectPacket(clientID: String, username: String, password: String, keepAlive: UInt16) -> Data? {
        guard let protocolName = mqttString("MQTT"), let id = mqttString(clientID), let user = mqttString(username),
              let pass = mqttString(password)
        else { return nil }
        var vh = protocolName
        vh.append(contentsOf: [UInt8(4), UInt8(0xC2)])
        vh.append(UInt8(keepAlive >> 8))
        vh.append(UInt8(keepAlive & 0xFF))
        vh.append(id)
        vh.append(user)
        vh.append(pass)
        var pkt = Data([0x10])
        pkt.append(encodeRemainingLength(vh.count))
        pkt.append(vh)
        return pkt
    }

    /// Nil when the topic is too long for MQTT.
    static func subscribePacket(id: UInt16, topic: String) -> Data? {
        guard let name = mqttString(topic) else { return nil }
        var vh = Data([UInt8(id >> 8), UInt8(id & 0xFF)])
        vh.append(name)
        vh.append(UInt8(0))
        var pkt = Data([0x82])
        pkt.append(encodeRemainingLength(vh.count))
        pkt.append(vh)
        return pkt
    }

    /// Nil when the topic is too long for MQTT.
    static func publishPacket(topic: String, payload: Data) -> Data? {
        guard var vh = mqttString(topic) else { return nil }
        vh.append(payload)
        var pkt = Data([0x30])
        pkt.append(encodeRemainingLength(vh.count))
        pkt.append(vh)
        return pkt
    }
}
