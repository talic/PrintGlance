import CryptoKit
import Foundation
import UserNotifications
import XCTest
@testable import PrintGlance

/// Stands in for one printer connection. The test plays the printer: `accept()`, `report(_:)`, `drop(_:)`.
final class FakeMQTT: MQTTSession {
    struct Dial: Equatable {
        var host: String
        var port: UInt16
        var clientID: String
        var username: String
        var password: String
    }

    var onConnect: (() -> Void)?
    var onDisconnect: ((String?) -> Void)?
    var onMessage: ((String, Data) -> Void)?
    private(set) var dials: [Dial] = []
    private(set) var subscriptions: [String] = []
    private(set) var publishes: [(topic: String, payload: String)] = []
    private(set) var disconnects = 0

    /// The serial each dial expected the certificate to name.
    private(set) var serials: [String?] = []

    func connect(host: String, port: UInt16, clientID: String, username: String, password: String, serial: String?) {
        serials.append(serial)
        dials.append(Dial(host: host, port: port, clientID: clientID, username: username, password: password))
    }

    func subscribe(_ topic: String) { subscriptions.append(topic) }

    func publish(topic: String, payload: Data) {
        publishes.append((topic, String(decoding: payload, as: UTF8.self)))
    }

    func disconnect() { disconnects += 1 }

    /// The printer took the access code (CONNACK 0).
    func accept() { onConnect?() }

    /// The printer took the access code and sent its first report, which makes the link connected.
    func answer(_ print: [String: Any] = ["gcode_state": "IDLE"]) {
        accept()
        report(print)
    }

    /// One `device/<serial>/report` message, as `{"print": …}`.
    func report(_ print: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: ["print": print])
        send(data)
    }

    /// Raw bytes from the printer, for hostile payloads.
    func send(_ raw: Data) { onMessage?(subscriptions.last ?? "device/report", raw) }

    /// "MQTT CONNACK 5" is a rejected access code, "ECONNREFUSED" a refused socket.
    func drop(_ reason: String?) { onDisconnect?(reason) }
}

/// Every connection GlanceModel opened, oldest first. Saving settings tears all links down and opens new ones.
final class FakePrinters {
    private(set) var clients: [FakeMQTT] = []

    func make() -> any MQTTSession {
        let client = FakeMQTT()
        clients.append(client)
        return client
    }

    /// The newest connection for this printer, found by the serial's last six characters in the client ID.
    func latest(_ serial: String) -> FakeMQTT? {
        clients.last { $0.dials.first?.clientID.contains("-\(serial.suffix(6))-") == true }
    }
}

/// What GlanceModel asked of Notification Center. Plain values, so assertions read like the banner.
/// `@unchecked Sendable`: tests run on the main thread, and the async closures need a Sendable capture.
final class NotificationLog: @unchecked Sendable {
    struct Posted: Equatable {
        var id: String
        var title: String
        var subtitle: String
        var body: String
        var serial: String?
        /// Everything in `userInfo`, as text.
        var userInfo: [String: String]
        /// Its buttons: `PrintNotifyAlert.lookUpCategory` has Look Up. Empty for none.
        var category: String
        /// The Notification Center stack it joins.
        var thread: String
        /// Seconds until it fires; nil for now.
        var fireIn: TimeInterval?
        var calendar: DateComponents?
    }

    var posted: [Posted] = []
    var cancelled: [String] = []
    /// Delivered alerts taken out of Notification Center.
    var removed: [String] = []
    var permissionRequests = 0
    var denied = false

    var notifier: Notifier {
        Notifier(
            add: { [self] request in
                var fireIn: TimeInterval?
                var calendar: DateComponents?
                if let t = request.trigger as? UNTimeIntervalNotificationTrigger { fireIn = t.timeInterval }
                if let t = request.trigger as? UNCalendarNotificationTrigger { calendar = t.dateComponents }
                posted.append(Posted(
                    id: request.identifier,
                    title: request.content.title,
                    subtitle: request.content.subtitle,
                    body: request.content.body,
                    serial: request.content.userInfo[PendingSelection.serialKey] as? String,
                    userInfo: Dictionary(uniqueKeysWithValues: request.content.userInfo.map { ("\($0.key)", "\($0.value)") }),
                    category: request.content.categoryIdentifier,
                    thread: request.content.threadIdentifier,
                    fireIn: fireIn,
                    calendar: calendar
                ))
            },
            removePending: { [self] ids in cancelled.append(contentsOf: ids) },
            removeDelivered: { [self] ids in removed.append(contentsOf: ids) },
            requestAuthorization: { @MainActor [self] in permissionRequests += 1 },
            isDenied: { @MainActor [self] in denied },
            setCategories: { _ in }
        )
    }

    func titles() -> [String] { posted.map(\.title) }
}

/// The Wi-Fi as discovery sees it. Keep the scan count and its assertions on the same actor.
@MainActor
final class FakeNetwork {
    var hits: [PrinterDiscovery.Hit] = []
    var scans = 0

    var scan: @Sendable () async -> [PrinterDiscovery.Hit] {
        { @MainActor [self] in
            scans += 1
            return hits
        }
    }
}

/// A GlanceModel wired to fakes, with its own preferences domain, history file, and log.
@MainActor
final class ModelHarness {
    let defaults: UserDefaults
    let dir: URL
    var reportTime: Date?
    let printers = FakePrinters()
    let notifications = NotificationLog()
    let network = FakeNetwork()
    private(set) var model: GlanceModel!
    /// Signs this harness's pretend releases; the model's installer trusts only it.
    let signingKey = Curve25519.Signing.PrivateKey()
    /// Where the model's installer would replace itself. Nothing is there until `installApp()`.
    var appURL: URL { dir.appendingPathComponent("Applications/PrintGlance.app", isDirectory: true) }
    /// Each time the model asked to quit and reopen after an install, in place of quitting.
    private(set) var reopened: [URL] = []
    /// What the model hears back when it asks to quit and reopen.
    var reopens = true

    var logText: String { (try? String(contentsOf: dir.appendingPathComponent("PrintGlance.log"), encoding: .utf8)) ?? "" }
    var jobsURL: URL { dir.appendingPathComponent("jobs.json") }

    /// `saved` is written before the model loads, like printers a previous launch saved.
    init(_ test: XCTestCase, saved: SavedPrinters = .empty, connectTimeout: Duration = .seconds(60)) {
        defaults = test.scratchDefaults()
        dir = test.scratchDirectory()
        saved.save(to: defaults)
        model = makeModel(connectTimeout: connectTimeout)
    }

    /// A fresh model over the same preferences and history, like relaunching the app.
    func relaunch(connectTimeout: Duration = .seconds(60)) {
        model = makeModel(connectTimeout: connectTimeout)
    }

    private func makeModel(connectTimeout: Duration) -> GlanceModel {
        GlanceModel(
            jobLogURL: jobsURL,
            defaults: defaults,
            logURL: dir.appendingPathComponent("PrintGlance.log"),
            notifier: notifications.notifier,
            makeClient: { [printers] in printers.make() },
            scan: network.scan,
            connectTimeout: connectTimeout,
            clock: { [weak self] in self?.reportTime ?? Date() },
            updates: AppUpdateChecker(defaults: defaults, localVersion: Self.version, session: StubGitHub.session()),
            installer: AppInstaller(
                appURL: appURL,
                bundleID: FakeRelease.bundleID,
                localVersion: Self.version,
                key: signingKey.publicKey.rawRepresentation.base64EncodedString()
            ),
            quitAndReopen: { [weak self] url in
                guard let self else { return false }
                self.reopened.append(url)
                return self.reopens
            }
        )
    }

    /// Puts this version of the app where the installer replaces it, like a copy in Applications.
    func installApp() throws {
        try FakeRelease.app(at: appURL, version: Self.version)
    }

    /// GitHub's latest release at `tag`, with a zip of that version signed by this harness.
    /// `signedBy` signs with another key instead; `signature: false` leaves the signature out.
    func publish(_ tag: String, signedBy key: Curve25519.Signing.PrivateKey? = nil, signature: Bool = true) throws {
        let work = dir.appendingPathComponent("release-\(UUID().uuidString)", isDirectory: true)
        let zip = try FakeRelease.zip(FakeRelease.app(at: work.appendingPathComponent("PrintGlance.app"), version: AppUpdate.version(ofTag: tag)), in: work)
        StubGitHub.reply(200, FakeRelease.json(tag, signature: signature))
        StubGitHub.serve(FakeRelease.zipURL(tag), zip)
        StubGitHub.serve(FakeRelease.signatureURL(tag), FakeRelease.sign(zip, with: key ?? signingKey))
    }

    /// The version the model thinks it is. Its update checks reach `StubGitHub`, which is offline until a test replies.
    static let version = "1.3.0"

    /// Adds printers the way the setup window does and returns each one's connection.
    @discardableResult
    func add(_ list: PrinterSettings..., file: StaticString = #filePath, line: UInt = #line) -> [FakeMQTT] {
        var next = model.settings
        for p in list { next = next.adding(p) }
        model.saveSettings(next)
        return list.enumerated().map { index, printer in
            if let link = printers.latest(printer.serial) { return link }
            XCTFail("The model did not dial printer \(index + 1).", file: file, line: line)
            // Keep one result per input so indexing the failed test's links doesn't crash the suite.
            return FakeMQTT()
        }
    }

    var doc: PrintDoc? {
        if case let .doc(doc) = model.content.result { return doc }
        return nil
    }

    func row(_ serial: String) -> Printer? {
        doc?.printers.first { $0.id == serial }
    }
}

/// A count a polling closure can read. Swift 6 won't let a `@MainActor` closure capture a `var`.
@MainActor
final class Counter {
    var count = 0
}

extension PrinterSettings {
    static func x2d(ip: String = "192.0.2.10", code: String = "a1b2c3d4") -> PrinterSettings {
        PrinterSettings(ip: ip, serial: "20P9AJ5B0700123", accessCode: code, name: "X2D")
    }

    static func p1s(ip: String = "192.0.2.11", code: String = "p1s-code") -> PrinterSettings {
        PrinterSettings(ip: ip, serial: "01P00A411800456", accessCode: code, name: "P1S")
    }
}

extension XCTestCase {
    /// An absolute suite path puts the preferences plist in the test's temporary folder.
    /// A named suite can leave an empty plist in the user's Preferences folder after teardown.
    func scratchDefaults() -> UserDefaults {
        UserDefaults(suiteName: scratchDirectory().appendingPathComponent("defaults").path)!
    }

    /// A temporary directory, removed after the test.
    func scratchDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrintGlanceTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Polls `condition` on the main actor until it holds or `timeout` passes.
    @MainActor
    func eventually(timeout: TimeInterval = 3, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date() + timeout
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

/// Bambu `print` reports, trimmed to the fields the app reads.
enum Report {
    static func running(
        percent: Int = 52,
        minutesLeft: Int = 84,
        job: String = "Benchy",
        task: String = "t1",
        layer: Int = 18,
        total: Int = 29
    ) -> [String: Any] {
        [
            "gcode_state": "RUNNING",
            "mc_percent": percent,
            "mc_remaining_time": minutesLeft,
            "subtask_name": job,
            "task_id": task,
            "layer_num": layer,
            "total_layer_num": total,
        ]
    }

    static func state(_ state: String, task: String = "t1") -> [String: Any] {
        ["gcode_state": state, "task_id": task]
    }

    /// One AMS with the active spool in A1 at `remain` percent.
    static func ams(remain: Int, trayNow: Int = 0) -> [String: Any] {
        [
            "ams": [
                "tray_now": "\(trayNow)",
                "ams": [[
                    "id": "0",
                    "humidity": "4",
                    "tray": [
                        ["id": "0", "tray_type": "PLA", "tray_info_idx": "GFA01", "remain": remain, "tray_color": "F5C6A0FF"],
                        ["id": "1", "tray_type": "PETG", "tray_info_idx": "GFG02", "remain": 60, "tray_color": "2850E0FF"],
                    ],
                ]],
            ],
        ]
    }
}

extension Dictionary where Key == String, Value == Any {
    func merging(_ other: [String: Any]) -> [String: Any] {
        merging(other) { _, new in new }
    }
}
