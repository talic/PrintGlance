import Combine
import Foundation
import Network

// The iPhone app and widget (`iOS/`) compile this file with the Foundation-only files it needs from this
// target. It lives here so `make test` covers it; the Mac app doesn't call it.

/// The iPhone's last look at a printer: the row as the printer reported it, and when.
struct PhoneStatus: Codable, Equatable, Sendable {
    var printer: Printer
    var at: Date
    var unreachable: Bool? = nil
}

/// The printers (up to four, like the Mac) and their last statuses, shared by the iPhone app and widget
/// through their App Group.
struct PhoneStore {
    let defaults: UserDefaults

    static let statusesKey = "pg.phone.statuses"

    /// The App Group that Info.plist names in `PGAppGroup`. Nil where there is none (the Mac app, tests), and
    /// when signing left the entitlement out: then iOS would hand each process its own private defaults.
    static var shared: PhoneStore? {
        guard let group = appGroup,
              FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil,
              let d = UserDefaults(suiteName: group)
        else { return nil }
        return PhoneStore(defaults: d)
    }

    static var appGroup: String? {
        Bundle.main.object(forInfoDictionaryKey: "PGAppGroup") as? String
    }

    var printers: [PrinterSettings] {
        SavedPrinters.load(from: defaults).printers
    }

    /// The statuses of printers no longer in the list go too.
    func save(_ printers: [PrinterSettings]) {
        let list = printers.map(\.trimmed)
        SavedPrinters(printers: list, focusId: nil).save(to: defaults)
        save(statuses.filter { status in list.contains { $0.serial == status.printer.id } })
    }

    var statuses: [PhoneStatus] {
        defaults.data(forKey: Self.statusesKey).flatMap { try? JSONDecoder().decode([PhoneStatus].self, from: $0) } ?? []
    }

    func save(_ statuses: [PhoneStatus]) {
        defaults.set(try? JSONEncoder().encode(statuses), forKey: Self.statusesKey)
    }

    /// Each printer that answered replaces its last status; the rest keep theirs.
    // ponytail: read, change, write. The app and widget saving at the same moment can lose one status until
    // the next look; a file with a lock is the upgrade if that ever shows.
    func record(_ outcomes: [String: PrinterFetch.Outcome], at date: Date) {
        var fresh: [PhoneStatus] = []
        for case let .printer(row) in outcomes.values { fresh.append(PhoneStatus(printer: row, at: date)) }
        let retained = statuses.compactMap { old -> PhoneStatus? in
            guard let outcome = outcomes[old.printer.id] else { return old }
            guard case .failed = outcome else { return nil }
            var cached = old
            cached.unreachable = true
            return cached
        }
        save(retained + fresh)
    }
}

/// One look at a printer: connect, ask for a full report, hang up. The iPhone can't hold a connection
/// open like the Mac, so the app and the widget each ask when they run.
enum PrinterFetch {
    enum Outcome: Equatable, Sendable {
        case printer(Printer)
        /// The client's reason, as `GlanceCopy.feedDownDetail` reads it.
        case failed(String?)
    }

    @MainActor
    static func fetch(
        _ settings: PrinterSettings,
        client: any MQTTSession = MQTT311Client(),
        timeout: Duration = .seconds(8)
    ) async -> Outcome {
        let p = settings.trimmed
        guard p.isComplete else { return .failed(nil) }
        let snapshot = BambuSnapshot(printerID: p.serial, name: p.displayName)
        let outcome = await withCheckedContinuation { (done: CheckedContinuation<Outcome, Never>) in
            let once = Once(done)
            client.onConnect = {
                client.subscribe("device/\(p.serial)/report")
                let ask = { client.publish(topic: Pushall.topic(serial: p.serial), payload: Pushall.payload) }
                ask()
                // A printer that missed that ask sends no state until asked again (an idle A1 or P1 sends it only
                // in a full report), so the timer asks once more half way through the wait.
                once.askAgain = ask
            }
            client.onMessage = { _, data in
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                snapshot.ingest(obj)
                // ponytail: the first report with a state counts as the full one, which `pushall` sends at
                // once. A delta carrying `gcode_state` first would leave fields out until the next look.
                if BambuJSON.stringValue(snapshot.printObj["gcode_state"]) != nil {
                    once.finish(.printer(snapshot.printer()))
                }
            }
            client.onDisconnect = { once.finish(.failed($0)) }
            // Before `connect`, so a client that answers at once still cancels it.
            once.timer = Task { @MainActor in
                try? await Task.sleep(for: timeout / 2)
                if Task.isCancelled { return }
                once.askAgain?()
                try? await Task.sleep(for: timeout / 2)
                if !Task.isCancelled { once.finish(.failed("connect timed out")) }
            }
            client.connect(
                host: p.ip,
                port: 8883,
                clientID: "pg-phone-\(p.serial.suffix(6))-\(String(UInt16.random(in: .min ... .max), radix: 16))",
                username: "bblp",
                password: p.accessCode,
                serial: p.serial
            )
        }
        client.onConnect = nil
        client.onMessage = nil
        client.onDisconnect = nil
        client.disconnect()
        return outcome
    }

    /// Every printer at once, by serial, so a widget reload takes one timeout at most.
    @MainActor
    static func fetchAll(
        _ printers: [PrinterSettings],
        makeClient: () -> any MQTTSession = { MQTT311Client() },
        timeout: Duration = .seconds(8)
    ) async -> [String: Outcome] {
        let looks = printers.map { printer in
            let client = makeClient()
            return (printer.trimmed.serial, Task { await fetch(printer, client: client, timeout: timeout) })
        }
        var outcomes: [String: Outcome] = [:]
        for (serial, look) in looks { outcomes[serial] = await look.value }
        return outcomes
    }

    /// Resumes the fetch with whichever of report, drop, or timeout comes first.
    @MainActor
    private final class Once {
        private var done: CheckedContinuation<Outcome, Never>?
        var timer: Task<Void, Never>?
        /// Sends `pushall` again; set at CONNACK, and called by the timer half way through the wait.
        var askAgain: (() -> Void)?
        init(_ done: CheckedContinuation<Outcome, Never>) { self.done = done }
        func finish(_ outcome: Outcome) {
            timer?.cancel()
            done?.resume(returning: outcome)
            done = nil
        }
    }
}

/// The iPhone app's one screen and its two sheets: the printers, what each last said, and Add, Edit, Save,
/// Remove, and asking the printers. `PhoneScreen` only lays it out.
@MainActor
final class PhoneModel: ObservableObject {
    enum Sheet: Identifiable, Equatable {
        case add
        /// The saved printer with this serial.
        case edit(String)

        var id: String {
            switch self {
            case .add: "add"
            case let .edit(serial): "edit \(serial)"
            }
        }
    }

    /// Nil when signing left out the App Group; the screen says so and adds nothing.
    let store: PhoneStore?
    @Published private(set) var printers: [PrinterSettings] = []
    @Published private(set) var statuses: [PhoneStatus] = []
    /// Why each printer didn't answer the last look, by serial.
    @Published private(set) var failures: [String: String] = [:]
    @Published var sheet: Sheet?
    /// The Add Printer sheet's entries.
    @Published var form = PrinterSettings.empty
    /// The Edit sheet's entries.
    @Published var draft = PrinterSettings.empty
    /// Nil until the first search ends.
    @Published private(set) var found: [PrinterSettings]?
    @Published private(set) var searching = false
    @Published private(set) var connecting = false
    @Published var alert: PhoneAlert?
    /// An alert inside the open sheet, which covers the screen's.
    @Published var sheetAlert: PhoneAlert?

    private let fetch: @MainActor ([PrinterSettings]) async -> [String: PrinterFetch.Outcome]
    private let scan: @MainActor () async -> [PrinterSettings]
    private let reloadWidget: @MainActor () -> Void
    private let now: @MainActor () -> Date
    private var refreshing = false
    private var connectTask: Task<Void, Never>?
    /// Shown once the sheet has gone, so the two presentations don't collide.
    private var alertAfterSheet: PhoneAlert?
    /// Asked once the Edit sheet has gone, with what was saved.
    private var askAfterSheet: PrinterSettings?

    init(
        store: PhoneStore?,
        fetch: @escaping @MainActor ([PrinterSettings]) async -> [String: PrinterFetch.Outcome] = { await PrinterFetch.fetchAll($0) },
        scan: @escaping @MainActor () async -> [PrinterSettings] = { await PrinterSearch.scan() },
        reloadWidget: @escaping @MainActor () -> Void,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.store = store
        self.fetch = fetch
        self.scan = scan
        self.reloadWidget = reloadWidget
        self.now = now
    }

    // MARK: What the screen shows

    func status(_ printer: PrinterSettings) -> PhoneStatus? {
        statuses.first { $0.printer.id == printer.serial }
    }

    /// A printer's card at `now`, so it counts down between looks.
    func lines(_ printer: PrinterSettings, now: Date) -> PhoneLines {
        GlanceContent.phone(status(printer), printer: printer, now: now)
    }

    var hits: [PhoneHit] {
        GlanceContent.phoneHits(found ?? [], saved: printers, form: form)
    }

    /// Why **Connect** is off: the typed serial is saved already.
    var alreadyAdded: String? {
        GlanceContent.phoneAlreadyAdded(form, saved: printers)
    }

    var canConnect: Bool {
        !connecting && form.trimmed.isComplete && alreadyAdded == nil
    }

    var canSave: Bool {
        draft.trimmed.isComplete
    }

    /// The Edit sheet's printer, by its saved name.
    func editName(_ serial: String) -> String {
        printers.first { $0.serial == serial }?.displayName ?? draft.displayName
    }

    // MARK: Actions

    /// The screen appeared: with no printers, Add Printer opens at once, like the Mac's setup window.
    func appeared() {
        load()
        if printers.isEmpty, store != nil { add() }
    }

    /// The app came to the front: ask every printer. The first search runs under iOS's Local Network question
    /// and finds nothing until it is answered; answering makes the app active again, so look once more while
    /// adding.
    func becameActive() {
        Task { await refresh() }
        if case .add? = sheet, found?.isEmpty == true { Task { await search() } }
    }

    /// Opens the Add Printer sheet and searches, or says four is the limit.
    func add() {
        guard SavedPrinters(printers: printers, focusId: nil).canAdd else {
            alert = GlanceCopy.phoneTooMany()
            return
        }
        form = .empty
        sheet = .add
        Task { await search() }
    }

    func edit(_ printer: PrinterSettings) {
        draft = printer
        sheet = .edit(printer.serial)
    }

    /// A search result tapped in the Add Printer sheet.
    func pick(_ hit: PhoneHit) {
        form = form.picking(PrinterSettings(ip: hit.ip, serial: hit.serial, accessCode: "", name: ""), saved: printers)
    }

    /// Asks the printer in the form, and adds it only once it answers, like the Mac's Add Printer window.
    /// If it doesn't, the sheet stays open with what was typed and says why. The task is for tests.
    @discardableResult
    func connect() -> Task<Void, Never>? {
        guard let store else { return nil }
        let printer = form.trimmed
        guard SavedPrinters(printers: printers, focusId: nil).adding(printer).printers.contains(where: { $0.serial == printer.serial })
        else {
            sheetAlert = GlanceCopy.phoneTooMany()
            return nil
        }
        connecting = true
        let task = Task {
            let outcome = await fetch([printer])[printer.serial] ?? .failed(nil)
            // Cancel or a swipe down while it asked: add nothing.
            guard !Task.isCancelled else { return }
            connecting = false
            guard case .printer = outcome else {
                sheetAlert = GlanceCopy.phoneConnected(outcome, name: printer.displayName)
                return
            }
            store.save(SavedPrinters(printers: store.printers, focusId: nil).adding(printer).printers)
            store.record([printer.serial: outcome], at: now())
            failures[printer.serial] = nil
            load()
            reloadWidget()
            alertAfterSheet = GlanceCopy.phoneConnected(outcome, name: printer.displayName)
            sheet = nil
        }
        connectTask = task
        return task
    }

    /// Saves at once, so a printer that's off can still be renamed, then asks it once the sheet has gone.
    func save(_ serial: String) {
        guard let store else { return }
        let printer = draft.trimmed
        store.save(SavedPrinters(printers: printers, focusId: nil).replacing(printer, serial: serial).printers)
        load()
        askAfterSheet = printer
        sheet = nil
    }

    /// Its saved status goes too. Closes its Edit sheet.
    func remove(_ serial: String) {
        store?.save(printers.filter { $0.serial != serial })
        failures[serial] = nil
        load()
        reloadWidget()
        if sheet == .edit(serial) { sheet = nil }
    }

    /// Cancel, a swipe down, or a finished Connect or Save: the sheet's `onDismiss`.
    func sheetClosed() {
        connectTask?.cancel()
        connectTask = nil
        connecting = false
        if let next = alertAfterSheet {
            alertAfterSheet = nil
            alert = next
        }
        if let printer = askAfterSheet {
            askAfterSheet = nil
            Task {
                let outcomes = await ask([printer])
                if let outcome = outcomes[printer.serial], let saved = GlanceCopy.phoneSaved(outcome, name: printer.displayName) {
                    alert = saved
                }
            }
        }
    }

    /// One printer found that isn't saved yet, and no IP or serial typed: fill them in.
    func search() async {
        guard !searching else { return }
        searching = true
        let hits = await scan()
        found = hits
        searching = false
        form = form.autoPicking(from: hits, saved: printers)
    }

    /// Pull to refresh and coming to the front: every printer at once.
    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        await ask(printers)
    }

    private func load() {
        printers = store?.printers ?? []
        statuses = store?.statuses ?? []
    }

    /// Asks these saved printers at once and keeps what they said, or why they didn't answer.
    @discardableResult
    private func ask(_ targets: [PrinterSettings]) async -> [String: PrinterFetch.Outcome] {
        guard let store, !targets.isEmpty else { return [:] }
        let outcomes = await fetch(targets)
        store.record(outcomes, at: now())
        statuses = store.statuses
        for (serial, outcome) in outcomes {
            if case let .failed(reason) = outcome {
                failures[serial] = GlanceCopy.phoneFetchFailed(reason: reason)
            } else {
                failures[serial] = nil
            }
        }
        reloadWidget()
        return outcomes
    }
}

/// Finds printers on the iPhone's Wi-Fi. iOS allows the Mac's SSDP multicast only with Apple's approval,
/// so this tries the MQTT port on each neighbor and reads the serial from the printer's certificate, whose
/// common name is the serial. It never logs in and sends nothing; the access code is still typed.
enum PrinterSearch {
    /// Printers that answered, by IP, with only `ip` and `serial` set. Every probe runs at once, so a search
    /// takes about `timeout`.
    static func scan(timeout: TimeInterval = 3) async -> [PrinterSettings] {
        guard let wifi = wifi() else { return [] }
        return await withTaskGroup(of: PrinterSettings?.self) { group in
            for host in neighbors(ip: wifi.ip, netmask: wifi.netmask) {
                group.addTask {
                    serial(fromCommonName: await commonName(host: host, timeout: timeout))
                        .map { PrinterSettings(ip: host, serial: $0, accessCode: "", name: "") }
                }
            }
            var found: [PrinterSettings] = []
            for await hit in group {
                if let hit { found.append(hit) }
            }
            return found.sorted { (ipv4($0.ip) ?? 0) < (ipv4($1.ip) ?? 0) }
        }
    }

    /// Every other host in the iPhone's subnet.
    static func neighbors(ip: String, netmask: String) -> [String] {
        guard let address = ipv4(ip), let given = ipv4(netmask) else { return [] }
        // ponytail: at most the /24 around the iPhone, not a /16's 65,000 hosts. Bigger home networks
        // keep typing the IP address.
        let mask = max(given, 0xFFFF_FF00)
        let network = address & mask
        let broadcast = network | ~mask
        guard broadcast > network + 1 else { return [] }
        return (network + 1 ..< broadcast).filter { $0 != address }.map(dotted)
    }

    /// A Bambu serial such as 01P00A123456789. Anything else on the MQTT port, like a home MQTT broker,
    /// has a host name in its certificate instead.
    static func serial(fromCommonName name: String?) -> String? {
        guard let name, (8 ... 20).contains(name.count),
              name.allSatisfy({ $0.isASCII && ($0.isNumber || $0.isUppercase) })
        else { return nil }
        return name
    }

    /// Opens TLS to one host and returns its certificate's common name. Nil when nothing answers in time.
    static func commonName(host: String, port: UInt16 = 8883, timeout: TimeInterval = 3) async -> String? {
        await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
            let probe = Probe(done)
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(
                tls.securityProtocolOptions,
                { _, trust, complete in
                    probe.name = MQTT311Client.leafCommonName(sec_trust_copy_ref(trust).takeRetainedValue())
                    complete(true)
                },
                probe.queue
            )
            let conn = NWConnection(
                host: NWEndpoint.Host(host),
                port: NWEndpoint.Port(rawValue: port) ?? 8883,
                using: NWParameters(tls: tls)
            )
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready, .failed, .cancelled: probe.finish(conn)
                default: break // .waiting covers a refused port and the Local Network prompt; the timeout ends it
                }
            }
            conn.start(queue: probe.queue)
            probe.queue.asyncAfter(deadline: .now() + timeout) { probe.finish(conn) }
        }
    }

    /// The iPhone's Wi-Fi address and mask (`en0`).
    private static func wifi() -> (ip: String, netmask: String)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = entry.pointee
            guard String(cString: ifa.ifa_name) == "en0", let addr = ifa.ifa_addr, let mask = ifa.ifa_netmask,
                  addr.pointee.sa_family == UInt8(AF_INET)
            else { continue }
            return (dotted(inet(addr)), dotted(inet(mask)))
        }
        return nil
    }

    private static func inet(_ sa: UnsafeMutablePointer<sockaddr>) -> UInt32 {
        sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
    }

    static func ipv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard parts.count == 4 else { return nil }
        return parts.reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func dotted(_ n: UInt32) -> String {
        [24, 16, 8, 0].map { String((n >> UInt32($0)) & 0xFF) }.joined(separator: ".")
    }

    /// One probe's state, touched only on its queue.
    private final class Probe: @unchecked Sendable {
        let queue = DispatchQueue(label: "local.PrintGlance.search")
        var name: String?
        private var done: CheckedContinuation<String?, Never>?
        init(_ done: CheckedContinuation<String?, Never>) { self.done = done }
        func finish(_ conn: NWConnection) {
            conn.stateUpdateHandler = nil
            conn.cancel()
            done?.resume(returning: name)
            done = nil
        }
    }
}

/// What the iPhone widget and app show. Every string comes from here.
struct PhoneLines: Equatable, Sendable {
    /// The printer's serial; empty before one is added.
    var id = ""
    var title: String
    /// Printing, the stage while starting, Paused, …, after the printer's name when a job is the title.
    var state: String
    /// The finish time, or time left while paused.
    var hero: String? = nil
    /// "1h 24m left" under a finish time, or why a print stopped.
    var detail: String? = nil
    /// The bar, while a print is under way.
    var percent: Int? = nil
    /// Layer and filament, where there is room.
    var extra: [String] = []
    /// "Updated 14:02": the widget only knows what the printer said then.
    var footer: String? = nil
    /// One line for the Lock Screen: "52% · 16:25".
    var short: String
    /// The menu bar's symbol for this state.
    var systemImage: String = "printer"
    /// The color of the state's symbol and the bar. The state's words stay gray: orange text on white is
    /// too faint to read. Nil keeps them plain.
    var tint: PhoneTint? = nil
    var warning: String? = nil
    var outdated = false
}

/// A card that needs you: the Mac card's orange for Paused and red for Failed.
enum PhoneTint: Equatable, Sendable {
    case paused
    case failed
}

extension GlanceContent {
    /// Every saved printer's card, the one that needs you first, ranked like the Mac's menu bar. A printer
    /// never reached counts as offline. With no printers, one card says to add one.
    static func phoneCards(
        _ printers: [PrinterSettings],
        statuses: [PhoneStatus],
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> [PhoneLines] {
        guard !printers.isEmpty else { return [phone(nil, printer: nil, now: now)] }
        func status(_ p: PrinterSettings) -> PhoneStatus? { statuses.first { $0.printer.id == p.trimmed.serial } }
        let rows = printers.map { p in
            status(p)?.printer ?? Printer(
                id: p.trimmed.serial, name: p.displayName, state: "OFFLINE", percent: nil, remainingS: nil,
                job: nil, layer: nil, layerTotal: nil, eta: nil, filament: nil, filamentRemain: nil
            )
        }
        return PrintDoc(v: 1, printers: rows).ranked().compactMap { row in
            printers.first { $0.trimmed.serial == row.id }.map {
                phone(status($0), printer: $0, now: now, calendar: calendar, locale: locale)
            }
        }
    }

    /// One printer's card. The iPhone has no live link, so times count from the moment the printer
    /// answered (`status.at`). Nil `printer` is the card that asks to add one.
    static func phone(
        _ status: PhoneStatus?,
        printer: PrinterSettings?,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> PhoneLines {
        guard let printer else {
            return PhoneLines(title: "Add your printer", state: "", detail: "Open PrintGlance to set it up.", short: "Add your printer")
        }
        guard let status else {
            return PhoneLines(
                id: printer.trimmed.serial,
                title: printer.displayName,
                state: "Can't reach printer",
                detail: "PrintGlance updates when this iPhone is on the printer's Wi-Fi.",
                short: "Can't reach printer",
                systemImage: offlineImage
            )
        }
        func at(_ date: Date) -> String { dayTime(date, now: now, calendar: calendar, locale: locale) }
        let row = status.printer
        let st = row.printState
        let title = headline(row)
        let age = max(0, Int(now.timeIntervalSince(status.at) / 60))
        let previousState = (title == row.name ? "" : "\(row.name) · ") + "Last known · \(stateWord(row))"
        let stale = status.unreachable == true || age >= (st.isTimed ? 20 : 65)
        let stamp = age > 0 && age < 60 ? "\(age)m ago" : at(status.at)
        var lines = PhoneLines(
            id: row.id,
            title: title,
            // With a job in the title, name the printer, so two printers' cards tell apart.
            state: title == row.name ? subtitle(row) : "\(row.name) · \(subtitle(row))",
            footer: (stale ? "Last seen " : "Updated ") + stamp,
            short: stateWord(row),
            systemImage: strip(row: row).systemImage,
            tint: phoneTint(row)
        )
        lines.outdated = stale
        if stale {
            lines.state = previousState
            lines.short = "Last seen \(at(status.at))"
            lines.systemImage = offlineImage
        }
        switch st {
        case .printing, .starting:
            if let s = row.remainingS, s > 0 {
                let end = status.at + TimeInterval(s)
                // Whole minutes, rounded up, so a moment after the printer said 84 minutes it still says 1h 24m.
                let left = Int((end.timeIntervalSince(now) / 60).rounded(.up)) * 60
                if left > 0 {
                    lines.hero = stale ? nil : at(end)
                    lines.detail = stale ? "Estimated finish \(at(end))" : "\(formatRemain(left)) left"
                } else {
                    lines.detail = "Finish unconfirmed"
                    lines.short = "Finish unconfirmed"
                    lines.outdated = true
                    lines.footer = "Last seen " + stamp
                    lines.state = previousState
                    lines.systemImage = offlineImage
                }
            }
        case .paused:
            lines.detail = errorReason(row)
            lines.warning = runoutSlot(row).map { "\($0) is out of filament" } ?? lines.detail ?? "No error reported."
        case .failed:
            // Canceled: the state line already says so; say how far it got instead.
            lines.detail = isCanceled(row) ? stoppedLine(row) : errorReason(row)
        default:
            break
        }
        if st == .failed, !isCanceled(row) {
            lines.warning = lines.detail?.split(separator: ".").first.map(String.init) ?? "Check the printer"
        }
        if st.isTimed {
            lines.percent = row.percent
            lines.extra = [layerLine(row), filamentLine(row)].compactMap { $0 }
            let pct = row.percent.map { "\($0)%" }
            let parts: [String?] = switch st {
            case .starting: [shortStage(row.stage), lines.hero]
            case .paused: ["Paused", pct]
            default: [pct, lines.hero]
            }
            if st == .paused, let remaining = remainingLine(row) { lines.extra.append(remaining + " after resuming") }
            if !lines.outdated {
                lines.short = parts.compactMap { $0 }.joined(separator: " · ")
            }
        }
        return lines
    }

    /// Orange while paused and red once failed, like the Mac card. A canceled print stays plain: nothing
    /// went wrong.
    static func phoneTint(_ row: Printer) -> PhoneTint? {
        switch row.printState {
        case .paused: return .paused
        case .failed: return isCanceled(row) ? nil : .failed
        default: return nil
        }
    }

    /// The search results in the Add Printer sheet, in the order found. A printer already saved shows its
    /// name and "Added", and can't be picked again, like the Mac's setup list. A new one shows its serial,
    /// which the printer's own screen shows too.
    static func phoneHits(_ found: [PrinterSettings], saved: [PrinterSettings], form: PrinterSettings) -> [PhoneHit] {
        found.map { hit in
            let own = hit.saved(in: saved)
            return PhoneHit(
                serial: hit.serial,
                ip: hit.ip,
                title: own?.displayName ?? hit.serial,
                added: own != nil,
                picked: own == nil && hit.serial == form.trimmed.serial
            )
        }
    }

    /// Why **Connect** is off in the Add Printer sheet: the typed serial is a printer already saved, which
    /// its card's Edit sheet changes instead.
    static func phoneAlreadyAdded(_ form: PrinterSettings, saved: [PrinterSettings]) -> String? {
        form.saved(in: saved) == nil ? nil : "You already added this printer. To change it, tap Cancel, tap its card, then tap Edit."
    }

    /// When the widget redraws: each minute while any finish time counts down, for up to two hours.
    static func phoneEntryDates(_ statuses: [PhoneStatus], now: Date) -> [Date] {
        let minutes = statuses.map { status -> Int in
            guard status.printer.printState.isActive,
                  let s = status.printer.remainingS, s > 0
            else { return 0 }
            let left = status.at.timeIntervalSince(now) + TimeInterval(s)
            return min(120, max(0, Int(left / 60) + 1))
        }.max() ?? 0
        var dates = Set((0 ... minutes).map { now + TimeInterval($0 * 60) })
        for status in statuses {
            let threshold = status.at + (status.printer.printState.isTimed ? 20 : 65) * 60
            if threshold > now { dates.insert(threshold) }
            if status.printer.printState.isActive, let remaining = status.printer.remainingS, remaining > 0 {
                let end = status.at + TimeInterval(remaining)
                // A refresh need not land on the original report's minute boundary.
                if end > now { dates.insert(end) }
            }
        }
        return dates.sorted()
    }

    /// When the widget asks the printers again: every 15 minutes while any prints (or just after the first
    /// finish time, if sooner), else hourly. iOS decides when it really does.
    static func phoneNextFetch(_ statuses: [PhoneStatus], now: Date) -> Date {
        statuses.map { status -> Date in
            guard status.printer.printState.isTimed else { return now + 3600 }
            let soon = now + 15 * 60
            guard status.printer.printState != .paused, let s = status.printer.remainingS, s > 0 else { return soon }
            let end = status.at + TimeInterval(s) + 60
            return end > now ? min(soon, end) : soon
        }.min() ?? now + 3600
    }

    /// A status younger than this is fresh: the widget redraws it without asking the printer.
    static let phoneFresh: TimeInterval = 60

    /// The printers the widget asks when iOS reloads it: each one without a fresh status. The app reloads the
    /// widget right after its own look, and asking again seconds later would take a second of the few
    /// connections a Bambu printer allows. Empty when every status is fresh, so the widget only redraws. A
    /// reload the widget scheduled itself comes at least a minute after a look (`phoneNextFetch`), so it asks.
    static func phoneNeedsFetch(statuses: [PhoneStatus], printers: [PrinterSettings], now: Date) -> [PrinterSettings] {
        printers.filter { printer in
            guard let at = statuses.first(where: { $0.printer.id == printer.trimmed.serial })?.at else { return true }
            // A status from the future (the clock moved back) isn't fresh either.
            return !(0 ..< phoneFresh).contains(now.timeIntervalSince(at))
        }
    }
}

extension PrinterSettings {
    /// The iPhone form after tapping a printer the search found: its IP and serial, and a code and name only
    /// if they belong to it. Keeping another printer's code would send it to this one, which rejects it.
    func picking(_ hit: PrinterSettings, saved: [PrinterSettings]) -> PrinterSettings {
        let own = trimmed.serial == hit.serial ? self : saved.first { $0.serial == hit.serial }
        return PrinterSettings(ip: hit.ip, serial: hit.serial, accessCode: own?.accessCode ?? "", name: own?.name ?? "")
    }

    /// After a search: when exactly one printer found isn't saved yet and no IP or serial is typed, its IP and
    /// serial fill the form by themselves. A code or name typed while searching stays: it's for this printer.
    func autoPicking(from found: [PrinterSettings], saved: [PrinterSettings]) -> PrinterSettings {
        let new = found.filter { $0.saved(in: saved) == nil }
        guard new.count == 1, let hit = new.first, trimmed.ip.isEmpty, trimmed.serial.isEmpty else { return self }
        var next = self
        next.ip = hit.ip
        next.serial = hit.serial
        return next
    }

    /// The saved printer with this serial. Serials match ignoring case and spaces, like the Mac's setup list.
    func saved(in list: [PrinterSettings]) -> PrinterSettings? {
        let serial = trimmed.serial
        guard !serial.isEmpty else { return nil }
        return list.first { $0.trimmed.serial.caseInsensitiveCompare(serial) == .orderedSame }
    }
}

/// A printer the iPhone's search found, as the Add Printer sheet lists it.
struct PhoneHit: Equatable, Sendable {
    var serial: String
    var ip: String
    /// The saved name of a printer already added; else its serial.
    var title: String
    /// Saved already: "Added", and not picked again.
    var added: Bool
    /// In the form now: a checkmark.
    var picked: Bool
}

/// An alert in the iPhone app.
struct PhoneAlert: Equatable, Sendable {
    var title: String
    var message: String
}

extension GlanceCopy {
    /// After **Connect**: it worked, or why not.
    static func phoneConnected(_ outcome: PrinterFetch.Outcome, name: String) -> PhoneAlert {
        switch outcome {
        case .printer:
            return PhoneAlert(
                title: "Connected to \(name)",
                message: "Its card shows on this screen. To see it on your Home Screen, add the PrintGlance widget."
            )
        case let .failed(reason):
            return PhoneAlert(title: "Can't connect to \(name)", message: phoneFetchFailed(reason: reason))
        }
    }

    /// After **Save** in the Edit sheet: nothing when the printer answers, since its card shows it; else why not.
    static func phoneSaved(_ outcome: PrinterFetch.Outcome, name: String) -> PhoneAlert? {
        guard case .failed = outcome else { return nil }
        return phoneConnected(outcome, name: name)
    }

    /// **+** with four printers saved already, the Mac's limit too.
    static func phoneTooMany() -> PhoneAlert {
        PhoneAlert(
            title: "Can't add another printer",
            message: "PrintGlance watches up to four printers. To add another, tap a printer, tap Edit, then tap Remove Printer."
        )
    }

    /// **Remove Printer** in the Edit sheet asks first, in the Mac's words.
    static func phoneRemove(name: String) -> PhoneAlert {
        PhoneAlert(
            title: "Remove \(name)?",
            message: "PrintGlance stops watching this printer. To watch it again, add it and enter its access code."
        )
    }

    /// The iPhone also needs Local Network access, which iOS asks for once and Settings can turn off.
    static func phoneFetchFailed(reason: String?) -> String {
        guard !codeRejected(reason), reason?.contains("ECONNREFUSED") != true, wrongSerial(reason) == nil else {
            return feedDownDetail(reason: reason)
        }
        return "Can't reach the printer. Check that this iPhone is on the printer's Wi-Fi, and check the IP address. PrintGlance also needs Local Network access in Settings."
    }
}
