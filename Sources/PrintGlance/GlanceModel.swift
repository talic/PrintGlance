import AppKit
import Combine
import Foundation
import Network
import UserNotifications

/// Notification Center behind closures, because it traps outside an app bundle. Tests record instead.
struct Notifier {
    var add: (UNNotificationRequest) -> Void = { UNUserNotificationCenter.current().add($0) }
    var removePending: ([String]) -> Void = {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: $0)
    }
    /// Takes alerts that are no longer true out of Notification Center.
    var removeDelivered: ([String]) -> Void = {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: $0)
    }
    /// Nonisolated: the completion runs on Apple's notify queue, and a MainActor closure traps (SIGTRAP).
    var requestAuthorization: @Sendable () async -> Void = {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }
    /// Nonisolated: `UNNotificationSettings` is not Sendable in the macOS 15 SDK.
    var isDenied: @Sendable () async -> Bool = {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }
    /// The notices' buttons: Look Up on paused and failed notices that name an error code.
    var setCategories: (Set<UNNotificationCategory>) -> Void = {
        UNUserNotificationCenter.current().setNotificationCategories($0)
    }
}

enum LinkStatus: Equatable {
    case connecting
    case connected
    /// Stays failed through retries until a connect succeeds.
    case failed(reason: String?)
}

@MainActor
final class GlanceModel: ObservableObject {
    @Published private(set) var content = GlanceContent(result: .needsSetup)
    /// Per printer serial, separate from `content` and `Link.failed`.
    @Published private(set) var linkStatus: [String: LinkStatus] = [:]
    @Published private(set) var availableUpdate: String?
    /// The check started from the version in the menu, until the panel next opens.
    @Published private(set) var updateCheck: UpdateCheck?
    /// Installing the update after **Update available** is clicked. A failure shows until the panel next opens.
    @Published private(set) var updateInstall: UpdateInstall?
    @Published var settings: SavedPrinters
    @Published var notifyPrefs: PrintNotifyPrefs {
        didSet {
            notify.prefs = notifyPrefs
            notifyPrefs.save(defaults)
            withdrawTurnedOff(was: oldValue)
            let moved = oldValue.comingOffLead != notifyPrefs.comingOffLead || oldValue.quietWindow != notifyPrefs.quietWindow
            if oldValue.comingOff, notifyPrefs.comingOff, moved, case let .doc(doc) = content.result {
                updateReminders(doc.printers, now: Date())
            }
        }
    }
    @Published var menuMode: MenuBarMode {
        didSet {
            defaults.set(menuMode.rawValue, forKey: "pg.menuBar.mode")
            defaults.set(compactMenuBar, forKey: Self.compactMenuBarKey)
        }
    }
    var compactMenuBar: Bool {
        get { menuMode == .compact }
        set { menuMode = newValue ? .compact : .detailed }
    }
    /// The user turned PrintGlance's notifications off in System Settings.
    @Published private(set) var notificationsOff = false
    @Published private(set) var occupancyNow = Date()
    @Published private(set) var historyRows: [JobLogRow] = []

    private final class Link {
        let mqtt: any MQTTSession
        let snapshot: BambuSnapshot
        var printer: PrinterSettings
        var timeout: Task<Void, Never>?
        var failed = false
        /// CONNACK for this attempt. A prior session can still have `hasReport`.
        var handshake = false
        /// The cached state still drives the card during wake and reconnect. It cannot vouch for a finish.
        var awaitingStateAfterGap = true
        var reconnectAttempt = 0
        /// CONNACK time of the current session, nil when not connected.
        var connectedAt: Date?
        /// `pushall` asks this session, and when the last went: `Pushall.asksAgain` decides on another.
        var asks = 0
        var lastAskAt: Date?
        /// Dial this address. Preferences keep the saved IP until connect succeeds.
        var candidateIP: String?
        /// The saved IP answered and rejected the access code.
        var authRejected = false

        init(printer: PrinterSettings, mqtt: any MQTTSession) {
            self.printer = printer
            self.mqtt = mqtt
            snapshot = BambuSnapshot(printerID: printer.serial, name: printer.displayName)
        }

        func tearDown() {
            timeout?.cancel()
            timeout = nil
            mqtt.onConnect = nil
            mqtt.onDisconnect = nil
            mqtt.onMessage = nil
            mqtt.disconnect()
        }
    }

    private var links: [String: Link] = [:]
    private var adoptScan: Task<Void, Never>?
    private var lastAdoptScanAt: Date?
    private var waitingOnScan: Set<String> = []
    private var rediscoverPausedSerial: String?
    private static let adoptGap: TimeInterval = 60
    private static let instanceTag = String(UInt16.random(in: .min ... .max), radix: 16)
    private let updates: AppUpdateChecker
    private let installer: AppInstaller
    /// Starts the new copy once this one quits, then quits. False when it couldn't, so this copy stays.
    private let quitAndReopen: @MainActor (URL) -> Bool
    private var filament: FilamentAlert
    private var runout: RunoutTracker
    private var overrun: Overrun
    private var staleTask: Task<Void, Never>?
    private var notify: PrintNotify
    private let notifyPresenter = PrintNotifyPresenter()
    private var pendingSelection = PendingSelection()
    private var jobLog: JobLog
    private let jobLogURL: URL
    /// Each printer's row as its report reads, before lateness and runout: reused for the printers that didn't
    /// report this pass.
    private var parsedRows: [String: Printer] = [:]
    private var printerFileInput: (rows: [Printer], history: [JobLogRow], reportedAt: [String: Date])?
    private let clock: () -> Date
    /// Files whose last write failed: logged once, and written again on the next pass.
    private var failedWrites: Set<URL> = []
    private var occupancyTask: Task<Void, Never>?
    private var comingOff = ComingOff()
    private let pathMonitor = NWPathMonitor()
    private var pathSignature: String?
    private var macOnline = true
    private var networkChangedAt: Date?
    private let defaults: UserDefaults
    private let logURL: URL
    private let notifier: Notifier
    private let makeClient: () -> any MQTTSession
    private let scan: @Sendable () async -> [PrinterDiscovery.Hit]
    private let connectTimeout: Duration

    /// The defaults are the app. Tests pass their own so nothing reaches the network, Notification
    /// Center, or this Mac's real preferences and log.
    init(
        jobLogURL: URL = JobLog.fileURL(),
        defaults: UserDefaults = .standard,
        logURL: URL = GlanceModel.defaultLogURL,
        notifier: Notifier = Notifier(),
        makeClient: @escaping () -> any MQTTSession = { MQTT311Client() },
        scan: @escaping @Sendable () async -> [PrinterDiscovery.Hit] = { await PrinterDiscovery.scan() },
        connectTimeout: Duration = .seconds(8),
        clock: @escaping () -> Date = Date.init,
        updates: AppUpdateChecker? = nil,
        installer: AppInstaller = .running,
        quitAndReopen: @escaping @MainActor (URL) -> Bool = GlanceModel.quitAndReopen
    ) {
        self.defaults = defaults
        self.updates = updates ?? AppUpdateChecker(defaults: defaults)
        self.installer = installer
        self.quitAndReopen = quitAndReopen
        self.logURL = logURL
        self.notifier = notifier
        self.makeClient = makeClient
        self.scan = scan
        self.connectTimeout = connectTimeout
        self.clock = clock
        let settings = SavedPrinters.load(from: defaults)
        let prefs = PrintNotifyPrefs.load(defaults)
        self.settings = settings
        self.notifyPrefs = prefs
        self.menuMode = defaults.string(forKey: "pg.menuBar.mode").flatMap(MenuBarMode.init(rawValue:))
            ?? (defaults.bool(forKey: Self.compactMenuBarKey) ? .compact : .detailed)
        self.notify = PrintNotify(prefs: prefs)
        PrintNotify.forgetStamps(defaults)
        self.jobLogURL = jobLogURL
        let log = JobLog.load(from: jobLogURL)
        self.jobLog = log
        self.historyRows = log.recent(JobLog.cap)
        self.comingOff = ComingOff.load(defaults)
        self.runout = RunoutTracker.load(defaults)
        self.overrun = Overrun.load(defaults)
        self.filament = FilamentAlert.load(defaults)
        self.updates.onAvailable = { [weak self] tag in
            guard let self, self.availableUpdate != tag else { return }
            self.availableUpdate = tag
        }
        // Trim before the first log line, including a warning about the history we just loaded.
        // ponytail: crude 1 MB cap, wipes all history; rotate instead if old lines ever matter.
        if let size = try? logURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 1_000_000 {
            try? FileManager.default.removeItem(at: logURL)
        }
        if let problem = log.loadProblem { self.log(problem.logLine) }
    }

    nonisolated static let defaultLogURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/PrintGlance.log")

    nonisolated static let compactMenuBarKey = "pg.menuBar.compact"
    /// Set when the hidden-icon notice was shown, so it never shows again.
    nonisolated static let hiddenIconNoticeKey = "pg.menuBar.hiddenNoticeShown"

    /// The hidden-icon notice shows once ever.
    var hiddenIconNoticeShown: Bool {
        defaults.bool(forKey: Self.hiddenIconNoticeKey)
    }

    /// Call as the notice goes up: it never shows again, on this launch or the next.
    func markHiddenIconNoticeShown() {
        defaults.set(true, forKey: Self.hiddenIconNoticeKey)
        log("menu bar icon notice shown")
    }

    /// Appends a line to the connection log (`~/Library/Logs/PrintGlance.log`, or the harness's file).
    func log(_ msg: String) {
        let line = "\(Date().ISO8601Format()) \(msg)\n"
        let url = logURL
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    /// The log's line for each launch, so after an update it shows which version and which copy started.
    nonisolated static func launchLine(info: [String: Any]?, bundlePath: String) -> String {
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "launched \(version) (\(build)) \(bundlePath)"
    }

    /// Writes `jobs.json` or `printers.json`. The first failure in a row is logged by file name (neither file
    /// holds an access code), and the caller writes again on its next pass.
    @discardableResult
    private func saveFile(_ url: URL, _ save: (URL) throws -> Void) -> Bool {
        do {
            try save(url)
            failedWrites.remove(url)
            return true
        } catch {
            if failedWrites.insert(url).inserted { log("\(url.lastPathComponent): \(error.localizedDescription)") }
            return false
        }
    }

    private func saveJobLog() {
        // A read error needs a fresh load. Retrying a write from an empty log could erase a valid file.
        if case .unreadable = jobLog.loadProblem { return }
        saveFile(jobLogURL) { url in
            if let backup = try jobLog.save(to: url) {
                log("jobs.json: saved original as \(backup.lastPathComponent)")
            }
        }
    }

    var strip: StripPresentation {
        GlanceContent.menuPresentation(
            GlanceContent.strip(
                content.result,
                occupancyEndedAt: occupancyEndedAt,
                now: occupancyNow,
                feedDownReason: feedDownReason
            ),
            result: content.result, mode: menuMode
        )
    }

    /// Why no printer has reported yet, for the menu bar and the panel: see `GlanceCopy.feedDownReason`.
    var feedDownReason: String? {
        let reasons = settings.printers.compactMap { p -> String? in
            if case let .failed(reason) = linkStatus[p.serial] { return reason }
            return nil
        }
        return GlanceCopy.feedDownReason(focused: disconnectReason(for: settings.focusId), all: reasons)
    }

    var occupancyEndedAt: Date? {
        content.row.flatMap(occupancyEndedAt(for:))
    }

    func occupancyEndedAt(for row: Printer) -> Date? {
        jobLog.occupancyEndedAt(serial: row.id, state: row.state, jobId: row.jobId)
    }

    /// When the finished print the card shows started, for "Took 4h 43m".
    func occupancyStartedAt(for row: Printer) -> Date? {
        jobLog.occupancyStartedAt(serial: row.id, state: row.state, jobId: row.jobId)
    }

    func exportHistory(to url: URL) {
        try? jobLog.csv().write(to: url, atomically: true, encoding: .utf8)
    }

    /// Forgets ended prints, on disk too. A print in progress stays and is logged when it ends.
    func clearHistory() {
        jobLog.clearEnded()
        saveJobLog()
        historyRows = jobLog.recent(JobLog.cap)
    }

    func start() {
        log(Self.launchLine(info: Bundle.main.infoDictionary, bundlePath: Bundle.main.bundlePath))
        // Bambu's descriptions for codes without a reason of ours. A tenth of a second or so, usually done before
        // the first printer answers; until then a code without one of our reasons shows as "Error <code>".
        Task.detached(priority: .utility) { GlanceContent.bambuWords.set(BambuCodeList.read(folders: BambuCodeList.folders)) }
        presentNotificationCard = { [weak self] in
            if let self { CardWindow.show(model: self, resetSelection: true) }
        }
        notifyPresenter.model = self
        UNUserNotificationCenter.current().delegate = notifyPresenter
        notifier.setCategories([Self.lookUpCategory()])
        updates.start()
        refreshNotificationStatus()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let signature = "\(path.status) \(path.availableInterfaces.map(\.name)) \(path.gateways)"
            MainActor.assumeIsolated { self?.notePath(online: online, signature: signature) }
        }
        pathMonitor.start(queue: .main)
        applySettingsAndConnect()
        staleTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                self.tick()
            }
        }
        _ = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reconnectAfterWake()
                await self?.updates.checkIfDue()
            }
        }
        _ = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Inline, not a Task: the freeze must land before the Mac sleeps.
            MainActor.assumeIsolated {
                self?.prepareForSleep()
            }
        }
    }

    /// The first update is the starting state, not a change. Repeats with the same interfaces and gateways are ignored.
    private func notePath(online: Bool, signature: String) {
        defer { pathSignature = signature }
        macOnline = online
        guard let pathSignature, pathSignature != signature else { return }
        networkChangedAt = Date()
        log("mac network changed: \(signature)")
    }

    /// A notice turned off doesn't come later either: finishing soon is already scheduled, and Quiet Hours
    /// may be holding a finish for the morning.
    private func withdrawTurnedOff(was old: PrintNotifyPrefs) {
        var ids: [String] = []
        if old.comingOff, !notifyPrefs.comingOff {
            ids += comingOff.cancelScheduled()
            comingOff.save(defaults)
        }
        if old.finish, !notifyPrefs.finish {
            ids += settings.printers.map { PrintNotifyAlert.identifier(.finish, serial: $0.serial) }
        }
        if !ids.isEmpty { notifier.removePending(ids) }
    }

    func refreshNotificationStatus() {
        let isDenied = notifier.isDenied
        Task {
            let off = await isDenied()
            if notificationsOff != off { notificationsOff = off }
        }
    }

    /// The card's printer for this panel open: a clicked notification's printer, once. Nil means the menu bar's printer.
    func takePendingSelection() -> String? {
        pendingSelection.take()
    }

    var presentNotificationCard: (() -> Void)?

    func notificationClicked(serial: String) {
        guard settings.printers.contains(where: { $0.serial == serial }) else { return }
        pendingSelection.serial = serial
        presentNotificationCard?()
    }

    /// A notice's Look Up button, like the card's Look up. The next panel open shows that printer, as a click would.
    func lookUpError(code: String, serial: String) {
        if !serial.isEmpty { pendingSelection.serial = serial }
        Self.openLookup(code: code, serial: serial)
    }

    /// Bambu's page for a code in the browser, as the card's **Look up** and the notice's **Look Up** do.
    /// A `print_error` code's page is a table, so the code also goes on the clipboard.
    static func openLookup(code: String, serial: String) {
        let lookup = GlanceContent.errorLookup(code: code, serial: serial)
        if lookup.copiesCode {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        }
        NSWorkspace.shared.open(lookup.url)
    }

    /// Paused and failed notices with an error code join this category for their Look Up button.
    static func lookUpCategory() -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: PrintNotifyAlert.lookUpCategory,
            actions: [UNNotificationAction(identifier: PrintNotifyAlert.lookUpAction, title: "Look Up", options: [])],
            intentIdentifiers: [],
            options: []
        )
    }

    func openUpdatePage() {
        NSWorkspace.shared.open(updates.downloadURL)
    }

    /// True when **Update available** installs the update; otherwise it opens the download in the browser.
    var canInstallUpdate: Bool {
        updates.release != nil && installer.canInstall
    }

    /// **Update available**: download, check, swap, reopen. A release without a signature, or a copy
    /// that can't replace itself, opens the download in the browser instead.
    func installUpdate() {
        guard updateInstall == nil || updateInstall == .failed else { return }
        guard canInstallUpdate, let release = updates.release else {
            openUpdatePage()
            return
        }
        updateInstall = .downloading
        Task { [weak self] in
            guard let self else { return }
            guard let files = await self.updates.download(release) else {
                self.log("update \(release.tag): download failed")
                self.updateInstall = .failed
                return
            }
            self.updateInstall = .installing
            do {
                try await self.installer.install(zip: files.zip, signature: files.signature, tag: release.tag)
            } catch {
                self.log("update \(release.tag): \(error)")
                self.updateInstall = .failed
                return
            }
            self.log("update \(release.tag): installed, reopening")
            if !self.quitAndReopen(self.installer.appURL) {
                self.updateInstall = .installed
            }
        }
    }

    static func quitAndReopen(_ appURL: URL) -> Bool {
        guard AppInstaller.reopenAfterQuit(appURL) else { return false }
        NSApp.terminate(nil)
        return true
    }

    /// Clicking the version asks GitHub now. A newer version shows as **Update available**.
    func checkForUpdate() {
        guard updateCheck != .checking else { return }
        updateCheck = .checking
        Task { [weak self] in
            guard let self else { return }
            let answered = await self.updates.checkNow()
            self.updateCheck = answered ? .upToDate : .failed
        }
    }

    /// A finished check's line goes when the panel opens again. One still running stays.
    func forgetUpdateCheck() {
        if updateCheck != .checking { updateCheck = nil }
        if updateInstall == .failed { updateInstall = nil }
    }

    func removePrinter(serial: String) {
        saveSettings(settings.removing(serial: serial))
    }

    func focusPrinter(_ id: String) {
        let next = settings.focusing(id)
        next.save(to: defaults)
        settings = next
        publishSnapshot()
    }

    func setRediscoverPausedSerial(_ serial: String?) {
        rediscoverPausedSerial = serial.map(PrinterSettings.normalizedSerial)
    }

    func saveSettings(_ next: SavedPrinters) {
        let before = settings
        next.save(to: defaults)
        settings = next
        applySettingsAndConnect(before: before)
    }

    /// A printer whose IP and access code didn't change keeps its connection and its last report, so editing
    /// or adding one printer doesn't drop the others (whose first rows would read as Offline after Printing).
    /// A kept printer that is failing dials again at once, so Connect in the setup window is a fresh try.
    private func applySettingsAndConnect(before: SavedPrinters? = nil) {
        let complete = settings.printers.filter(\.isComplete)
        let wanted = Dictionary(complete.map { ($0.serial, $0) }) { first, _ in first }
        var redial: [String] = []
        var removed: [String] = []
        for (id, link) in links {
            if let next = wanted[id], let old = before?.printers.first(where: { $0.serial == id }),
               old.ip == next.ip, old.accessCode == next.accessCode
            {
                link.printer.name = next.name
                link.snapshot.name = next.displayName
                if link.failed { redial.append(id) }
                continue
            }
            link.tearDown()
            links[id] = nil
            parsedRows[id] = nil
            waitingOnScan.remove(id)
            // A new connection: its first rows are not print edges.
            notify.forget(id)
            if wanted[id] == nil { removed.append(id) }
        }
        forgetPrinters(removed)
        let status = Dictionary(complete.map { p in
            let kept = links[p.serial] != nil && !redial.contains(p.serial)
            return (p.serial, kept ? linkStatus[p.serial] ?? .connecting : LinkStatus.connecting)
        }) { first, _ in first }
        if linkStatus != status { linkStatus = status }
        guard !complete.isEmpty else {
            writePrinterFile(PrintDoc(v: 1, printers: []), [:])
            apply(GlanceContent(result: .needsSetup))
            return
        }
        for printer in complete where links[printer.serial] == nil {
            let id = printer.serial
            let link = Link(printer: printer, mqtt: makeClient())
            link.mqtt.onConnect = { [weak self] in self?.didConnect(id) }
            link.mqtt.onDisconnect = { [weak self] reason in self?.didDisconnect(id, reason) }
            link.mqtt.onMessage = { [weak self] topic, data in
                guard topic == "device/\(id)/report" else { return }
                self?.didMessage(id, data)
            }
            links[id] = link
            beginConnect(id)
        }
        for id in redial {
            guard let link = links[id] else { continue }
            link.reconnectAttempt = 0
            waitingOnScan.remove(id)
            beginConnect(id)
        }
        publishSnapshot()
    }

    /// Removed printers: their pending notices are canceled and what PrintGlance learned about them goes.
    /// History keeps their ended prints; a print still open would never close, so it goes too.
    private func forgetPrinters(_ serials: [String]) {
        guard !serials.isEmpty else { return }
        var pending: [String] = []
        for id in serials {
            pending += comingOff.forget(serial: id)
            pending.append(PrintNotifyAlert.identifier(.finish, serial: id))
            notify.forget(id)
            runout.jobs[id] = nil
            overrun.forget(id)
            filament.forget(id)
            jobLog.forgetOpen(serial: id)
        }
        notifier.removePending(pending)
        comingOff.save(defaults)
        runout.save(defaults)
        overrun.save(defaults)
        filament.save(defaults)
        saveJobLog()
        historyRows = jobLog.recent(JobLog.cap)
    }

    func prepareForSleep() {
        let now = clock()
        for link in links.values {
            link.snapshot.willSleep(now: now)
            link.handshake = false
            link.awaitingStateAfterGap = true
        }
        if case let .doc(doc) = content.result {
            writePrinterFile(doc, links.mapValues(\.snapshot), now: now)
        }
    }

    func reconnectAfterWake() {
        let now = clock()
        links.values.forEach { $0.snapshot.didWake(now: now) }
        if case let .doc(doc) = content.result {
            writePrinterFile(doc, links.mapValues(\.snapshot), now: now)
        }
        if links.isEmpty {
            applySettingsAndConnect()
            return
        }
        for id in links.keys {
            guard let link = links[id] else { continue }
            link.reconnectAttempt = 0
            if link.failed, !link.authRejected {
                requestRediscover(id) { self.beginConnect(id) }
            } else {
                beginConnect(id)
            }
        }
    }

    private func beginConnect(_ id: String) {
        guard let link = links[id] else { return }
        link.timeout?.cancel()
        link.handshake = false
        link.connectedAt = nil
        link.asks = 0
        link.lastAskAt = nil
        // Keep `failed` through retries. Clearing it publishes `.connecting`,
        // remounts the extra as `printer` on Tahoe, and the icon flashes off.
        if case .failed = linkStatus[id] {} else { setLink(id, .connecting) }
        let printer = link.printer
        log("connecting \(printer.ip):8883")
        link.mqtt.connect(
            host: printer.ip,
            port: 8883,
            clientID: "pg-app-\(id.suffix(6))-\(Self.instanceTag)",
            username: "bblp",
            password: printer.accessCode,
            serial: id
        )
        link.timeout = Task { @MainActor [weak self, connectTimeout] in
            try? await Task.sleep(for: connectTimeout)
            guard let self, !Task.isCancelled else { return }
            guard let link = self.links[id], !link.handshake else { return }
            link.failed = true
            link.authRejected = false
            link.snapshot.connectionLost(now: self.clock())
            self.setLink(id, .failed(reason: "connect timed out"))
            self.log("connect timed out \(id)")
            link.mqtt.disconnect()
            self.publishSnapshot()
            self.revertCandidate(id)
            self.requestRediscover(id) { self.scheduleReconnect(id) }
        }
    }

    private func scheduleReconnect(_ id: String) {
        guard let link = links[id] else { return }
        link.timeout?.cancel()
        link.reconnectAttempt += 1
        let attempt = link.reconnectAttempt
        let ns = MQTT311Client.reconnectDelayNanoseconds(attempt: attempt)
        log("reconnect \(id) in \(MQTT311Client.reconnectDelaySeconds(attempt: attempt))s")
        link.timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: ns)
            guard let self, !Task.isCancelled else { return }
            self.beginConnect(id)
        }
    }

    private func requestRediscover(_ id: String, ifSkipped: () -> Void) {
        guard links[id] != nil else { return }
        if adoptScan != nil {
            waitingOnScan.insert(id)
            return
        }
        if let lastAdoptScanAt, Date().timeIntervalSince(lastAdoptScanAt) < Self.adoptGap {
            ifSkipped()
            return
        }
        waitingOnScan.insert(id)
        startAdoptScan()
    }

    private func startAdoptScan() {
        lastAdoptScanAt = Date()
        adoptScan = Task { @MainActor [weak self, scan] in
            let hits = await scan()
            guard let self else { return }
            self.adoptScan = nil
            self.finishAdoptScan(hits: hits)
        }
    }

    private func finishAdoptScan(hits: [PrinterDiscovery.Hit]) {
        let waiting = waitingOnScan
        waitingOnScan = []
        let pairs = PrinterDiscovery.ipChanges(saved: settings.printers, hits: hits)
        var adopted = Set<String>()
        for (serial, ip) in pairs {
            guard let link = links[serial], link.failed, !link.authRejected, link.candidateIP == nil else {
                continue
            }
            if serial == rediscoverPausedSerial { continue }
            link.candidateIP = ip
            var printer = link.printer
            printer.ip = ip
            link.printer = printer
            link.reconnectAttempt = 0
            beginConnect(serial)
            adopted.insert(serial)
        }
        for id in waiting where !adopted.contains(id) {
            // Reconnected during the scan (after wake, say): redialing would drop a healthy link.
            guard let link = links[id], link.failed else { continue }
            scheduleReconnect(id)
        }
    }

    private func savedPrinter(serial: String) -> PrinterSettings? {
        settings.printers.first { $0.serial == serial }
    }

    private func revertCandidate(_ id: String) {
        guard let link = links[id], link.candidateIP != nil else { return }
        link.candidateIP = nil
        if let saved = savedPrinter(serial: id) {
            link.printer = saved
        }
    }

    private func commitCandidate(_ id: String) {
        guard let link = links[id], let candidate = link.candidateIP else { return }
        link.candidateIP = nil
        guard let old = savedPrinter(serial: id)?.ip,
              let next = settings.changingIP(serial: id, to: candidate)
        else { return }
        next.save(to: defaults)
        settings = next
        log("ip \(id) \(old) -> \(candidate)")
    }

    private func didConnect(_ id: String) {
        guard let link = links[id] else { return }
        link.timeout?.cancel()
        link.failed = false
        link.handshake = true
        link.connectedAt = clock()
        link.authRejected = false
        commitCandidate(id)
        log("connected \(id)")
        link.mqtt.subscribe("device/\(id)/report")
        link.asks = 0
        askForEverything(id, link, now: clock())
        publishSnapshot()
    }

    /// `pushall`, the only message PrintGlance sends a printer: at CONNACK, and again from `tick` while the printer
    /// hasn't sent its state.
    private func askForEverything(_ id: String, _ link: Link, now: Date) {
        link.mqtt.publish(topic: Pushall.topic(serial: id), payload: Pushall.payload)
        link.asks += 1
        link.lastAskAt = now
    }

    /// Every 5 seconds from `start()`. A printer that took the connection but hasn't sent its state is asked again on
    /// `Pushall`'s schedule (it may have missed the first ask, and an idle A1 or P1 sends its state only when asked);
    /// then every row is rebuilt, so a silent printer goes Offline and finish times move on time. Tests pass `now`.
    func tick(now: Date? = nil) {
        let now = now ?? clock()
        for (id, link) in links where link.handshake && Pushall.asksAgain(
            hasState: link.snapshot.hasState,
            asks: link.asks,
            lastAskAt: link.lastAskAt,
            now: now
        ) {
            log("no state from \(id), asking again")
            askForEverything(id, link, now: now)
        }
        publishSnapshot()
    }

    private func didDisconnect(_ id: String, _ reason: String?) {
        guard let link = links[id] else { return }
        setLink(id, .failed(reason: reason))
        log("disconnected \(id) \(reason ?? "")")
        link.handshake = false
        link.snapshot.connectionLost(now: clock())
        link.failed = true
        // Reset backoff only after a stable session, so accept-then-drop keeps backing off.
        if let at = link.connectedAt, clock().timeIntervalSince(at) >= 30 {
            link.reconnectAttempt = 0
        }
        link.connectedAt = nil
        publishSnapshot()
        if GlanceCopy.codeRejected(reason) {
            link.authRejected = true
            revertCandidate(id)
            scheduleReconnect(id)
        } else {
            link.authRejected = false
            revertCandidate(id)
            requestRediscover(id) { self.scheduleReconnect(id) }
        }
    }

    private func didMessage(_ id: String, _ data: Data) {
        guard let link = links[id], link.handshake else { return }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        // Connected once the printer talks, not at CONNACK: the access code alone gets a CONNACK, and a
        // serial that isn't the printer's subscribes to a topic it never sends on.
        setLink(id, .connected)
        let now = clock()
        if !link.snapshot.isOnline(now: now) { link.awaitingStateAfterGap = true }
        // Wait for an actual state. A tick, another printer or an AMS delta can all replay the old
        // Running row before the first fresh report. Only a new active state can restart timing.
        link.snapshot.ingest(obj, now: now)
        if link.awaitingStateAfterGap, link.snapshot.hasState {
            link.awaitingStateAfterGap = false
            jobLog.hadTimed[id] = nil
            overrun.promises[id] = nil
        }
        publishSnapshot(reported: id, at: now)
    }

    /// One pass from the snapshots to `content` and its side effects, all on one clock. `reported` is the
    /// printer whose report started the pass: only its row is built again, and the others are reused until the
    /// 5-second tick, which rebuilds every row so a silent printer goes Offline and finish times move on time.
    private func publishSnapshot(reported: String? = nil, at receipt: Date? = nil) {
        let now = receipt ?? clock()
        // History that couldn't be saved goes again on every pass until it is.
        if failedWrites.contains(jobLogURL) { saveJobLog() }
        let complete = settings.printers.filter(\.isComplete)
        guard !complete.isEmpty else {
            parsedRows = [:]
            apply(GlanceContent(result: .needsSetup), now: now)
            return
        }
        let snaps = Dictionary(uniqueKeysWithValues: links.map { ($0.key, $0.value.snapshot) })
        if snaps.values.contains(where: { $0.hasReport }) {
            var doc = BambuSnapshot.fleetDoc(
                printers: complete,
                snapshots: snaps,
                focusId: settings.focusId,
                now: now,
                reusing: reported.map { id in parsedRows.filter { $0.key != id } } ?? [:]
            )
            parsedRows = Dictionary(doc.printers.map { ($0.id, $0) }) { first, _ in first }
            // After the cache, so a reused row follows its link. Only the link knows a rejected code, or a printer that
            // took the connection but sent no state even when asked again, which tell a real problem from a printer
            // switched off.
            for i in doc.printers.indices where doc.printers[i].printState == .offline {
                let id = doc.printers[i].id
                links[id]?.awaitingStateAfterGap = true
                if let link = links[id],
                   Pushall.awaitingState(handshake: link.handshake, hasState: link.snapshot.hasState, asks: link.asks)
                {
                    // CONNACK this session: the code is right and the printer is on, whatever the link last failed with.
                    doc.printers[i].awaitingState = true
                } else if case let .failed(reason) = linkStatus[id], GlanceCopy.codeRejected(reason) {
                    doc.printers[i].codeRejected = true
                }
            }
            let lateBefore = overrun.late
            let runoutBefore = runout
            for i in doc.printers.indices {
                // Unloading adds to the finish time, not the time spent feeding filament.
                doc.printers[i].runout = runout.observe(doc.printers[i], now: now)
                overrun.observe(&doc.printers[i], now: now)
            }
            if overrun.late != lateBefore {
                overrun.save(defaults)
            }
            let rowsBefore = jobLog.rows
            jobLog.observe(printers: doc.printers, now: now)
            if jobLog.rows != rowsBefore {
                saveJobLog()
                historyRows = jobLog.recent(JobLog.cap)
            }
            writePrinterFile(doc, snaps, now: now)
            updateReminders(doc.printers, now: now)
            apply(GlanceContent(result: .doc(doc)), now: now)
            syncOccupancyClock()
            let filamentBefore = filament
            for row in doc.printers {
                if [.finished, .failed, .idle].contains(row.printState) { filament.forget(row.id) }
                guard notifyPrefs.lowFilament else { continue }
                if let notice = filament.consider(row) {
                    post(id: notice.identifier, title: notice.title, subtitle: notice.subtitle, body: notice.body, serial: row.id)
                }
                if row.printState == .printing, let r = row.runout, runout.shouldNotify(serial: row.id, runout: r) {
                    post(
                        id: "runout.\(row.id).\(row.jobId ?? "").\(r.tray ?? "")",
                        title: "\(GlanceContent.noticeName(row)) may run out of filament",
                        subtitle: row.job ?? "",
                        body: GlanceContent.runoutLine(r),
                        serial: row.id
                    )
                }
            }
            if filament != filamentBefore {
                filament.save(defaults)
            }
            if runout != runoutBefore {
                runout.save(defaults)
            }
            return
        }
        parsedRows = [:]
        // The previous launch's file may still say Idle. Declare every printer unavailable until it answers,
        // without sending those rows to History, notices or the trackers.
        let doc = BambuSnapshot.fleetDoc(printers: complete, snapshots: snaps, focusId: settings.focusId, now: now)
        writePrinterFile(doc, snaps, now: now)
        apply(GlanceContent(result: links.values.contains(where: { !$0.failed }) ? .connecting : .feedDown), now: now)
    }

    /// The card can keep its last reading during a reconnect. File readers need the loss immediately.
    private func writePrinterFile(_ doc: PrintDoc, _ snaps: [String: BambuSnapshot], now: Date = Date()) {
        var doc = doc
        let dates = snaps.compactMapValues(\.stateReportedAt)
        for i in doc.printers.indices {
            let id = doc.printers[i].id
            guard snaps[id]?.hasCurrentState(now: now) != true else { continue }
            doc.printers[i].state = "OFFLINE"
            doc.printers[i].stage = nil
            if doc.printers[i].lastSeen == nil { doc.printers[i].lastSeen = dates[id] }
        }
        // Coalesce unchanged reports for up to five minutes of printer time. A tick alone cannot renew them.
        if let last = printerFileInput, last.rows == doc.printers, last.history == jobLog.rows,
           dates.count == last.reportedAt.count, dates.allSatisfy({ id, date in
               guard let previous = last.reportedAt[id] else { return false }
               return (0 ..< 300).contains(date.timeIntervalSince(previous))
           }) { return }
        let file = PrinterFile.make(doc: doc, reports: snaps.mapValues(\.printObj), reportedAt: dates,
                                    history: jobLog.rows, now: now)
        let written = saveFile(PrinterFile.url(besideHistory: jobLogURL)) { try file.save(to: $0) }
        printerFileInput = written ? (doc.printers, jobLog.rows, dates) : nil
    }

    private func post(
        id: String,
        title: String,
        subtitle: String = "",
        body: String,
        serial: String,
        code: String? = nil,
        trigger: UNNotificationTrigger? = nil
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.sound = .default
        // Notification Center stacks each printer's alerts on their own.
        content.threadIdentifier = serial
        var info = [PendingSelection.serialKey: serial]
        if let code, !code.isEmpty {
            content.categoryIdentifier = PrintNotifyAlert.lookUpCategory
            info[PrintNotifyAlert.codeKey] = code
        }
        content.userInfo = info
        notifier.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }

    private func setLink(_ id: String, _ status: LinkStatus) {
        if linkStatus[id] != status {
            linkStatus[id] = status
        }
    }

    /// That printer's last failure reason, else any printer's.
    func disconnectReason(for id: String?) -> String? {
        func reason(_ status: LinkStatus?) -> String? {
            if case let .failed(reason) = status { return reason }
            return nil
        }
        return id.flatMap { reason(linkStatus[$0]) } ?? linkStatus.values.lazy.compactMap(reason).first
    }

    private func apply(_ next: GlanceContent, now: Date = Date()) {
        if content != next {
            deliver(notify.observe(next), now: now)
            content = next
        }
        if case .doc = next.result {
            return
        }
        occupancyTask?.cancel()
        occupancyTask = nil
    }

    /// The minute clock runs while any printer shows elapsed time or an offline printer's last update.
    private var clockNeeded: Bool {
        guard case let .doc(doc) = content.result else { return false }
        return doc.printers.contains { $0.lastSeen != nil || occupancyEndedAt(for: $0) != nil }
    }

    private func syncOccupancyClock() {
        guard clockNeeded else {
            occupancyTask?.cancel()
            occupancyTask = nil
            return
        }
        guard occupancyTask == nil else { return }
        occupancyNow = Date()
        occupancyTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled else { return }
                guard self.clockNeeded else {
                    self.occupancyTask = nil
                    return
                }
                self.occupancyNow = Date()
            }
        }
    }

    func requestNotificationPermission() {
        let requestAuthorization = notifier.requestAuthorization
        Task {
            await requestAuthorization()
            refreshNotificationStatus()
        }
    }

    private func deliver(_ outcome: PrintNotifyOutcome, now: Date) {
        if outcome.requestPermission {
            requestNotificationPermission()
        }
        if !outcome.clears.isEmpty {
            notifier.removeDelivered(outcome.clears)
        }
        if !outcome.unsent.isEmpty {
            notifier.removePending(outcome.unsent)
        }
        for alert in outcome.alerts {
            if alert.kind == .offline, !PrintNotify.offlineAlertAllowed(
                macOnline: macOnline,
                networkChangedAt: networkChangedAt,
                now: now
            ) {
                log("skipped lost connection alert \(alert.serial): this Mac's network")
                continue
            }
            // A previous job's duration must never stand in for an unobserved finish.
            let duration = alert.kind == .finish ? historyRows.first {
                $0.serial == alert.serial && $0.endedAt == now && $0.outcome == JobLog.outcomeOK
            }?.duration : nil
            post(
                id: alert.identifier,
                title: alert.title,
                subtitle: alert.subtitle,
                body: GlanceContent.finishMessage(duration: duration) ?? alert.body,
                serial: alert.serial,
                code: alert.code,
                trigger: finishTrigger(alert, now: now)
            )
        }
    }

    private func finishTrigger(_ alert: PrintNotifyAlert, now: Date) -> UNNotificationTrigger? {
        guard alert.kind == .finish, let comps = notifyPrefs.quietWindow?.finishShowsAt(now) else { return nil }
        return UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
    }

    private func updateReminders(_ rows: [Printer], now: Date) {
        let before = comingOff
        for row in rows {
            if let action = comingOff.consider(printer: row, prefs: notifyPrefs, now: now) {
                deliverComingOff(action, serial: row.id)
            }
        }
        if comingOff != before { comingOff.save(defaults) }
    }

    private func deliverComingOff(_ action: ComingOffAction, serial: String) {
        if !action.cancelIds.isEmpty {
            notifier.removePending(action.cancelIds)
            notifier.removeDelivered(action.cancelIds)
        }
        guard action.immediate || action.interval != nil else { return }
        let trigger: UNNotificationTrigger?
        if action.immediate {
            trigger = nil
        } else if let interval = action.interval {
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, interval), repeats: false)
        } else {
            trigger = nil
        }
        post(
            id: action.identifier,
            title: action.title,
            subtitle: action.subtitle,
            body: action.body,
            serial: serial,
            trigger: trigger
        )
    }
}

/// Menu bar extras stay running, so banners must be presented while the extra is active.
private final class PrintNotifyPresenter: NSObject, UNUserNotificationCenterDelegate {
    weak var model: GlanceModel?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    /// Runs on Apple's queue: read the strings here, then hop to the main actor with only Strings.
    /// A click picks the printer; Look Up opens the code's page.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        let serial = info[PendingSelection.serialKey] as? String ?? ""
        let code = info[PrintNotifyAlert.codeKey] as? String ?? ""
        let model = self.model
        if action == PrintNotifyAlert.lookUpAction, !code.isEmpty {
            Task { @MainActor in model?.lookUpError(code: code, serial: serial) }
        } else if action == UNNotificationDefaultActionIdentifier, !serial.isEmpty {
            Task { @MainActor in model?.notificationClicked(serial: serial) }
        }
        completionHandler()
    }
}
