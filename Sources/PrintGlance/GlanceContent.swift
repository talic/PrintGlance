import Foundation

enum MenuBarMode: String, CaseIterable {
    case detailed = "Detailed"
    case progress = "Progress"
    case compact = "Compact"
}

struct StripPresentation: Equatable, Hashable, Sendable {
    var systemImage: String
    var title: String
    var accessibilityLabel: String
    var attention = false
}

struct AMSGroup: Equatable {
    /// "AMS A". Nil for external spools, and for a lone AMS with no humidity to show.
    var title: String?
    var trays: [AMSTray]
    /// "Dry", "Humid", or "23%".
    var humidity: String? = nil
    /// The AMS is humid, so the card draws `humidity` orange.
    var humid = false

    /// "AMS A · Dry".
    var header: String? { title.map { [$0, humidity].compactMap { $0 }.joined(separator: " · ") } }
}

/// How the update check the user asked for went. The daily check says nothing unless it finds one.
enum UpdateCheck: Equatable, Sendable {
    case checking
    case upToDate
    case failed
}

/// Installing an update after **Update available** is clicked.
enum UpdateInstall: Equatable, Sendable {
    case downloading
    case installing
    case failed
    /// Installed, but this copy couldn't start the new one.
    case installed
}

/// Said once, when macOS hides the menu bar icon for lack of room (`GlanceCopy.hiddenIconNotice`).
struct HiddenIconNotice: Equatable, Sendable {
    /// Each button's title is its raw value.
    enum Action: String, Equatable, Sendable {
        case ok = "OK"
        case useCompactIcon = "Use Compact Icon"
        case openMenuBarSettings = "Open Menu Bar Settings"
    }

    var title: String
    var message: String
    /// The alert's buttons in order. The first is the default.
    var actions: [Action]
}

struct GlanceContent: Equatable, Sendable {
    var result: FeedResult

    var row: Printer? {
        if case let .doc(doc) = result {
            return doc.displayRow()
        }
        return nil
    }

    /// `feedDownReason` is why the links failed before any printer reported: only a rejected code keeps
    /// `wifi.slash` then, since a printer switched off overnight is the usual reason.
    static func strip(
        _ result: FeedResult,
        occupancyEndedAt: Date? = nil,
        now: Date = Date(),
        feedDownReason: String? = nil
    ) -> StripPresentation {
        switch result {
        case .feedDown:
            return StripPresentation(
                systemImage: GlanceCopy.codeRejected(feedDownReason) ? offlineImage : switchedOffImage,
                title: "",
                accessibilityLabel: "Can't reach printer"
            )
        case .needsSetup:
            return StripPresentation(
                systemImage: "printer",
                title: "Set Up",
                accessibilityLabel: "Add your Bambu printer"
            )
        case .connecting:
            return StripPresentation(
                systemImage: "printer",
                title: "…",
                accessibilityLabel: "Connecting to printer"
            )
        case let .doc(doc):
            guard let row = doc.displayRow() else {
                return StripPresentation(
                    systemImage: "printer",
                    title: "",
                    accessibilityLabel: "No printer"
                )
            }
            return strip(row: row, occupancyEndedAt: occupancyEndedAt, now: now)
        }
    }

    /// SF Symbols has no `printer.slash`; a missing name draws nothing in the menu bar.
    static let offlineImage = "wifi.slash"
    /// A printer that is probably switched off: nothing to fix, so no slash.
    static let switchedOffImage = "powersleep"
    /// The menu bar drops "40m ago" after this; the checkmark stays.
    static let finishTitleFor: TimeInterval = 2 * 3600

    static func strip(
        row: Printer,
        occupancyEndedAt: Date? = nil,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> StripPresentation {
        switch row.printState {
        case .starting:
            return StripPresentation(
                systemImage: "printer.fill",
                title: shortStage(row.stage),
                accessibilityLabel: a11y(row)
            )
        case .printing:
            let pct = paddedPercent(row.percent)
            let title: String
            if let eta = row.eta, !eta.isEmpty, let pct {
                title = "\(pct)  \(eta)"
            } else if let pct {
                title = pct
            } else {
                title = ""
            }
            return StripPresentation(
                systemImage: "printer.fill",
                title: title,
                accessibilityLabel: a11y(row)
            )
        case .paused:
            return StripPresentation(
                systemImage: "pause.fill",
                title: paddedPercent(row.percent) ?? "",
                accessibilityLabel: a11y(row)
            )
        case .finished:
            let ago = occupancyEndedAt.map { agoTitle(from: $0, now: now) }
            let fresh = occupancyEndedAt.map { now.timeIntervalSince($0) < finishTitleFor } ?? false
            return StripPresentation(
                systemImage: "checkmark",
                title: fresh ? ago ?? "" : "",
                accessibilityLabel: a11y(row, ago: ago)
            )
        case .failed:
            return StripPresentation(
                systemImage: isCanceled(row) ? "stop.circle" : "xmark",
                title: "",
                accessibilityLabel: a11y(row)
            )
        case .offline:
            let seen = row.lastSeen.map { "last update \(dayTime($0, now: now, calendar: calendar, locale: locale))" }
            return StripPresentation(
                systemImage: offlineKind(row) == .switchedOff ? switchedOffImage : offlineImage,
                title: "",
                accessibilityLabel: [row.name, "offline", seen].compactMap { $0 }.joined(separator: ", ")
            )
        default:
            return StripPresentation(
                systemImage: "printer",
                title: "",
                accessibilityLabel: a11y(row)
            )
        }
    }

    /// What the menu bar shows. The Compact Menu Bar Icon drops the title, so the item is as narrow as its icon;
    /// VoiceOver still reads the whole sentence.
    static func menuBarStrip(_ strip: StripPresentation, compact: Bool) -> StripPresentation {
        guard compact else { return strip }
        return StripPresentation(systemImage: strip.systemImage, title: "", accessibilityLabel: strip.accessibilityLabel)
    }

    /// The menu bar item's tooltip, in either mode: the app's name, then the VoiceOver sentence with "52%" for
    /// "52 percent", so a compact icon (a lone checkmark, say) still says whose it is and what it means.
    static func menuBarToolTip(_ strip: StripPresentation) -> String {
        // Only the sentence's own ", 52 percent" part; the printer's name comes first and stays as typed.
        let words = strip.accessibilityLabel.replacingOccurrences(of: #", (\d+) percent\b"#, with: ", $1%", options: .regularExpression)
        return "PrintGlance: \(words)"
    }

    /// First word of the stage: "Loading filament" becomes "Loading".
    static func shortStage(_ stage: String?) -> String {
        stage?.split(separator: " ").first.map(String.init) ?? "Starting"
    }

    /// Pads with figure spaces (U+2007), which are as wide as a digit, so the title keeps its width.
    static func paddedPercent(_ percent: Int?) -> String? {
        guard let percent else { return nil }
        let s = "\(percent)%"
        return String(repeating: "\u{2007}", count: max(0, 4 - s.count)) + s
    }

    static func humanState(_ state: PrintState) -> String {
        switch state {
        case .printing: "Printing"
        case .starting: "Starting"
        case .paused: "Paused"
        case .finished: "Finished"
        case .failed: "Failed"
        case .idle: "Idle"
        case .offline: "Offline"
        case let .other(raw): raw
        }
    }

    /// The `print_error` a cancel leaves, on the printer or from an app. Bambu reports a cancel as FAILED.
    static let cancelCode = "0300-400C"

    /// A FAILED report that is really a cancel. The row keeps FAILED, so `printers.json` still says what the
    /// printer said; only what this app shows changes.
    static func isCanceled(_ row: Printer) -> Bool {
        row.printState == .failed && errorCodes(row).contains(cancelCode)
    }

    /// A History row that ended in a cancel. `JobLog` saves the cancel code as the row's `failCode`.
    static func isCanceled(_ row: JobLogRow) -> Bool {
        row.outcome == JobLog.outcomeFail && row.failCode == cancelCode
    }

    /// A row's state as one word: Canceled for a canceled print, else `humanState`.
    static func stateWord(_ row: Printer) -> String {
        isCanceled(row) ? "Canceled" : humanState(row.printState)
    }

    /// Why an offline printer is offline, which decides its icon, rank, and words.
    enum OfflineKind: Equatable, Sendable {
        /// It was starting, printing, or paused when last heard from.
        case lost
        /// It answered and refused the access code.
        case codeRejected
        /// It took the connection but hasn't sent its state, even when asked again, so there is nothing to show. Not
        /// switched off.
        case awaitingState
        /// Idle, finished, failed, or canceled when last heard from, or never reached: most likely switched off.
        case switchedOff
    }

    /// Nil while the printer is online.
    static func offlineKind(_ row: Printer) -> OfflineKind? {
        guard row.printState == .offline else { return nil }
        if row.lastPrintState?.isTimed == true { return .lost }
        if row.codeRejected == true { return .codeRejected }
        return row.awaitingState == true ? .awaitingState : .switchedOff
    }

    /// Notifications for this app in System Settings. Undocumented: an unknown `id` opens the Notifications page.
    static let notificationSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "local.PrintGlance")"
    )!

    /// System Settings > Menu Bar, where macOS 26 and later lists the apps allowed in the menu bar. Checked on
    /// macOS 27.2: this pane's window is titled "Menu Bar". Earlier versions call the same pane Control Center.
    static let menuBarSettingsURL = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")!

    /// The Quiet Hours submenu: "Quiet Hours (10 PM–7 AM)", or "Quiet Hours (Off)".
    static func quietHoursTitle(_ window: QuietHours?, locale: Locale = .autoupdatingCurrent) -> String {
        "Quiet Hours (\(quietHoursChoice(window, locale: locale)))"
    }

    /// One Quiet Hours choice: "Off", "10 PM–7 AM", "Midnight–9 AM", or "22:00–07:00" where the Mac uses a 24-hour clock.
    static func quietHoursChoice(_ window: QuietHours?, locale: Locale = .autoupdatingCurrent) -> String {
        guard let window else { return "Off" }
        let pattern = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale) ?? "HH"
        let unquoted = pattern.replacingOccurrences(of: "'[^']*'", with: "", options: .regularExpression)
        let twelve = unquoted.contains("h") || unquoted.contains("K")
        func hour(_ h: Int) -> String {
            guard twelve else { return String(format: "%02d:00", h) }
            return h == 0 ? "Midnight" : "\(h % 12 == 0 ? 12 : h % 12) \(h < 12 ? "AM" : "PM")"
        }
        return "\(hour(window.startHour))–\(hour(window.endHour))"
    }

    /// The Print Finishing Soon submenu: "Print Finishing Soon (10 Min Before)", or "Print Finishing Soon (Off)".
    static func finishingSoonTitle(lead: Int?) -> String {
        "Print Finishing Soon (\(lead.map { "\($0) Min Before" } ?? "Off"))"
    }

    static func menuPresentation(_ strip: StripPresentation, result: FeedResult, mode: MenuBarMode) -> StripPresentation {
        var display = menuBarStrip(strip, compact: mode == .compact)
        guard case let .doc(doc) = result, let main = doc.displayRow() else { return display }
        if mode == .progress, main.printState == .printing {
            display.title = paddedPercent(main.percent) ?? ""
        }
        let others = doc.printers.filter { row in
            guard row.id != main.id else { return false }
            switch row.printState {
            case .paused: return true
            case .failed: return !isCanceled(row)
            case .offline: return offlineKind(row) != .switchedOff
            default: return visibleForecast(row) != nil
            }
        }
        if !others.isEmpty {
            display.attention = true
            let names = others.map { "\($0.name), \(stateWord($0))" }.joined(separator: ". ")
            display.accessibilityLabel += ". Needs attention: \(names)"
        }
        return display
    }

    static func inventoryTitle(_ group: AMSGroup) -> String {
        let title = group.title ?? group.trays.first?.unit.map { "AMS \($0)" } ?? "External"
        guard let value = group.humidity else { return title }
        return title + (value.hasSuffix("%") ? " · Humidity \(value)" : " · \(value)")
    }

    static func inventoryExpanded(_ group: AMSGroup, row: Printer, count: Int) -> Bool {
        if row.printState.isActive { return false }
        if let slot = runoutSlot(row) { return group.trays.contains { $0.label == slot } }
        return count <= 2 || group.trays.first?.unit == row.trays?.first?.unit
    }

    static func activeSpool(_ row: Printer) -> String? {
        guard let details = filamentLine(row) else { return nil }
        return [row.filamentSlot, details].compactMap { $0 }.joined(separator: " · ")
    }

    static func spoolValue(_ tray: AMSTray, row: Printer) -> String? {
        if runoutSlot(row) == (tray.label ?? tray.id) { return "Runout" }
        return tray.remain.map { "\($0)%" }
    }

    static func slotInUse(_ tray: AMSTray, row: Printer) -> Bool {
        let slot = tray.label ?? tray.id
        return row.printState.isTimed && row.filamentSlot == slot && runoutSlot(row) != slot
    }

    static func slotDescription(_ tray: AMSTray, row: Printer) -> String {
        let value = spoolValue(tray, row: row)
        let material = tray.name ?? (isEmptySlot(tray) && value == nil ? "Empty" : nil)
        let flag = value != "Runout" && spoolIsLow(tray) ? "Low" : nil
        return [tray.label ?? tray.id, material, slotInUse(tray, row: row) ? "In use" : nil, flag, value]
            .compactMap { $0 }.joined(separator: " · ")
    }

    static func spoolIsLow(_ tray: AMSTray) -> Bool {
        guard let remain = tray.remain else { return false }
        return remain < FilamentAlert.thresholdPercent
    }

    /// One Print Finishing Soon choice: "Off" or "10 Minutes Before".
    static func finishingSoonChoice(lead: Int?) -> String {
        lead.map { "\($0) Minutes Before" } ?? "Off"
    }

    /// A printer list row's right side: "52% · 4:25 PM" while printing, else the state word.
    static func listDetail(_ row: Printer) -> String {
        if let slot = runoutSlot(row) { return stateWord(row) + " · " + slot }
        if row.printState == .offline {
            if row.codeRejected == true { return "Code rejected" }
            if offlineKind(row) == .lost { return "Connection lost" }
            if offlineKind(row) == .awaitingState { return "Awaiting status" }
        }
        guard row.printState == .printing, let pct = row.percent else { return stateWord(row) }
        guard let eta = row.eta, !eta.isEmpty else { return "\(pct)%" }
        return "\(pct)% · \(eta)"
    }

    /// Read the same progress as the menu bar, plus the list's runout slot or connection problem.
    static func listAccessibilityLabel(_ row: Printer) -> String {
        let label = a11y(row)
        if let slot = runoutSlot(row) { return "\(label), \(slot) is out of filament" }
        if row.printState == .offline {
            let reason = listDetail(row)
            if reason != stateWord(row) { return "\(label), \(reason.lowercased())" }
        }
        return label
    }

    /// The job name while there is a job to talk about (offline: the last known state); otherwise the printer name.
    static func headline(_ row: Printer) -> String {
        let st = row.printState == .offline ? row.lastPrintState : row.printState
        guard let st, st.isTimed || st == .finished || st == .failed,
              let job = row.job, !job.isEmpty
        else { return row.name }
        return job
    }

    /// The card's headline before there is a printer row to show.
    static func placeholderHeadline(_ result: FeedResult) -> String {
        switch result {
        case .feedDown: "Can't reach printer"
        case .needsSetup: "Add your printer"
        case .connecting: "Connecting"
        case .doc: "No printer"
        }
    }

    /// Setup offers Add Printer instead of a detail line. An empty document needs only its headline.
    static func placeholderDetail(_ result: FeedResult, feedDownReason: String?) -> String? {
        switch result {
        case .feedDown: GlanceCopy.offlineDetail(nil, reason: feedDownReason)
        case .connecting: "Connecting to the printer."
        case .needsSetup, .doc: nil
        }
    }

    /// What we last knew about an offline printer, newest fact first.
    static func offlineLines(
        _ row: Printer,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> [String] {
        guard row.printState == .offline, let seen = row.lastSeen else { return [] }
        func at(_ date: Date) -> String { dayTime(date, now: now, calendar: calendar, locale: locale) }
        var lines = ["Last update \(at(seen))"]
        switch row.lastPrintState {
        case .printing, .starting:
            let was = ["Was printing", row.percent.map { "\($0)%" }, layerLine(row)]
            lines.append(was.compactMap { $0 }.joined(separator: " · "))
            if let s = row.remainingS, s > 0 {
                let due = seen + TimeInterval(s)
                lines.append(due > now ? "Expected to finish \(at(due))" : "Was due to finish \(at(due))")
            }
        case .paused:
            lines.append(row.percent.map { "Was paused at \($0)%" } ?? "Was paused")
        default:
            break
        }
        return lines
    }

    /// Paused and failed only: `print_error` can stay set after the problem is gone.
    static func errorCodes(_ row: Printer) -> [String] {
        guard row.printState.isStopped else { return [] }
        var codes: [String] = []
        for code in [row.hmsCode, row.printError] {
            if let code, !code.isEmpty, !codes.contains(code) { codes.append(code) }
        }
        return codes
    }

    /// The plain reason for the first code that has one.
    static func errorReason(_ row: Printer) -> String? {
        errorCodes(row).lazy.compactMap(errorReason(code:)).first
    }

    /// The code a notification or History names: the one `errorReason` explains, else the first.
    static func leadErrorCode(_ row: Printer) -> String? {
        let codes = errorCodes(row)
        return codes.first { errorReason(code: $0) != nil } ?? codes.first
    }

    /// A code's plain reason, else a line saying Bambu doesn't describe it, else "Error <code>".
    static func errorLine(code: String) -> String {
        errorReason(code: code) ?? undescribed(code: code) ?? "Error \(code)"
    }

    /// A paused or failed notice's body: the lead code's line. With no code, a pause was most likely made by someone on
    /// the printer or in an app; the printer sends no code then.
    static func stopNoticeBody(_ row: Printer) -> String {
        if let code = leadErrorCode(row) { return errorLine(code: code) }
        guard row.printState == .paused else { return "The printer didn't say why." }
        return "The printer reported no problem. It was probably paused on the printer or in an app."
    }

    /// One code in the card's error block, under its reason.
    struct CodeLine: Equatable, Sendable {
        /// Nil when the code has no reason, or the same one as the line above.
        var reason: String?
        var code: String
    }

    /// The card's error block: each code under its plain reason, codes with a reason first, so the card
    /// leads with the reason the notification gave. A reason the line above already gave isn't repeated,
    /// and a code without one stands alone as "Error <code>".
    static func codeLines(_ row: Printer) -> [CodeLine] {
        // The subtitle already says Canceled; its code has nothing to look up.
        let canceled = isCanceled(row)
        let codes = errorCodes(row).filter { !(canceled && $0 == cancelCode) }
        let explained = codes.filter { errorReason(code: $0) != nil }
        var lines: [CodeLine] = []
        var above: String?
        for code in explained + codes.filter({ !explained.contains($0) }) {
            let reason = errorReason(code: code) ?? undescribed(code: code)
            lines.append(CodeLine(reason: reason == above ? nil : reason, code: code))
            above = reason
        }
        return lines
    }

    /// A short reason in our words for a common code, else Bambu's own description from `bambuWords`. Nil for
    /// any other code, which keeps "Error <code>". AMS codes carry the unit in the first group's low byte and, for
    /// feed and filament parts, the slot in the second group's second digit (Bambu Studio's DevHMS.cpp); the
    /// table holds unit A, slot 1. Bambu's lists have a row for every unit and slot, so they get the code as sent.
    static func errorReason(code: String) -> String? {
        let parts = code.split(separator: "-")
        var groups = parts.compactMap { UInt16($0, radix: 16) }
        guard groups.count == parts.count, groups.count == 2 || groups.count == 4 else { return nil }
        let module = Int(groups[0] >> 8)
        let unit = Int(groups[0] & 0xFF) & (module == 0x18 ? 0x7F : 0xFF)
        var place: String?
        if [0x07, 0x12, 0x18].contains(module), unit < 8 {
            // AMS HT units are ids 128 and up in reports, so they get P0's HT-A labels.
            place = "AMS \(BambuPrint.unitLabel(module == 0x18 ? 128 + unit : unit))"
            groups[0] = UInt16(module << 8)
            if groups.count == 4, [1, 2, 6, 7].contains(groups[1] >> 12) {
                if module != 0x18 { place? += ", slot \((groups[1] >> 8 & 0xF) + 1)" }
                groups[1] &= 0xF0FF
            }
        }
        let key = groups.map { String(format: "%04X", $0) }.joined(separator: "-")
        if let ours = reasons[key] { return ours.replacingOccurrences(of: "{where}", with: place ?? "the AMS") }
        return bambuWords.text(for: code).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Bambu's own descriptions, for the codes the table below doesn't cover. Empty until the Mac app has read
    /// the lists Bambu Studio keeps on the Mac (`BambuCodeList`); the iPhone and the tests leave it empty, so
    /// there an unknown code stays "Error <code>".
    static let bambuWords = BambuWords()

    /// For a code Bambu lists without a description (about one in fifty): which part of the printer sent it,
    /// and where to look. Nil for any other code.
    static func undescribed(code: String) -> String? {
        guard bambuWords.text(for: code) == "", errorReason(code: code) == nil else { return nil }
        let part: String
        switch code.uppercased().prefix(2) {
        case "07", "12", "18", "2A": part = "The AMS"
        case "0C": part = "The camera"
        case "08", "1A": part = "The toolhead"
        case "29": part = "The air filter"
        default: return "The printer sent a message Bambu doesn't describe. Its screen may say more."
        }
        return "\(part) sent a message Bambu doesn't describe. The printer's screen may say more."
    }

    // ponytail: about 30 common pause and failure reasons, cross-checked with Bambu's per-model code
    // dictionaries, in shorter words than Bambu's. Every other code gets Bambu's own description where Bambu
    // Studio is installed (`bambuWords`); add a row when a common code needs plainer words, or for the iPhone.
    // Each row is the HMS and print_error forms.
    private static let reasons: [String: String] = {
        let heater = { (part: String, last: Int) in (1...last).map { "0300-\(part)-0001-000\($0)" } }
        let rows: [([String], String)] = [
            (["0700-2000-0002-0001", "1200-2000-0002-0001", "1800-2000-0002-0001", "0700-8011", "1200-8011", "1800-8011"],
             "Filament ran out in {where}."),
            (["07FF-2000-0002-0001", "07FE-2000-0002-0001", "12FF-2000-0002-0001", "07FF-8011", "07FE-8011", "12FF-8011"],
             "The external spool ran out of filament."),
            (["0300-8004"], "Filament ran out."),
            (["0700-7000-0002-0004", "0700-8004"], "Couldn't pull the filament back into {where}."),
            (["0700-7000-0002-0005", "0700-8005"], "Couldn't feed filament out of {where}."),
            (["0700-7000-0002-0002", "0700-8006"], "Filament from {where} didn't reach the toolhead."),
            (["0700-7000-0002-0003", "0700-8007"], "Filament reached the nozzle but didn't come out. The nozzle may be clogged."),
            (["0700-0100-0002-0002", "0700-8010"], "The feed motor in {where} is overloaded. A spool may be tangled or stuck."),
            (["0700-7000-0002-0006", "0700-8013"], "Flushing out the old filament took too long."),
            (["0700-2000-0002-0004"], "Filament from {where} may have snapped in the toolhead."),
            (["0700-6000-0002-0001"], "The spool in {where} may be tangled."),
            (["0700-8001", "07FF-8001", "07FE-8001", "1200-8001"], "The filament wasn't cut. Check that the cutter moves freely."),
            (["0700-4500-0002-0003", "0700-8002", "07FF-8002", "0300-800B"], "The filament cutter is stuck."),
            (["0300-4008"], "A filament change failed, so the print stopped."),
            (["0300-1A00-0002-0002", "0300-8016", "0300-4006"], "The nozzle may be clogged."),
            (["0300-1A00-0002-0001", "0300-8014"], "Filament may be wrapped around the nozzle, or the plate isn't sitting flat."),
            (["0C00-0300-0003-000D", "0300-800D", "0300-801A"], "Extrusion may have stopped. Check the filament and the nozzle."),
            (["0300-0900-0002-0002", "0300-801C"], "The extruder is meeting resistance. The nozzle may be clogged."),
            (["0C00-0300-0003-0007", "0300-8002", "0C00-8001"], "First-layer inspection found possible defects."),
            (["0C00-0300-0003-0008", "0300-8003", "0C00-8042"], "The camera spotted what looks like spaghetti."),
            (["0C00-0300-0003-0006", "0300-800A", "0C00-8005"], "Purged filament is piling up at the chute."),
            (["0C00-0300-0002-000C", "0300-8006", "0C00-8009", "0500-8062"], "The build plate is missing or out of place."),
            (["0300-8011", "0500-8051"], "The build plate isn't the one the file was sliced for."),
            (["0500-0400-0003-0008", "0300-9600-0001-0001", "0300-800F", "0300-8042"], "The door was opened."),
            (["0300-9700-0001-0001", "0300-404B"], "The door or top lid was opened."),
            (["0300-1200-0002-0001", "0300-8005"], "The toolhead's front cover came off."),
            (heater("0200", 7) + heater("1E00", 7) + ["0300-8008"], "The nozzle heater or its sensor has a fault."),
            (heater("0100", 8) + ["0300-8009"], "The heatbed heater or its sensor has a fault."),
            (["0300-9000-0001-0002", "0300-9300-0001-0001", "0300-9400-0002-0003", "0300-8018"], "The chamber couldn't heat properly."),
            (["0300-806E"], "The nozzle overheated. Turn the printer off and have it checked."),
            (["0300-806F"], "The heatbed overheated. Turn the printer off and have it checked."),
            (["0300-400C"], "The print was canceled."),
            (["0300-8001"], "The print was paused on the printer or in an app."),
            (["0300-8013"], "The print file asked to pause here."),
        ]
        var out: [String: String] = [:]
        for (codes, text) in rows {
            for code in codes { out[code] = text }
        }
        return out
    }()

    /// Bambu's page for a code. HMS codes have one (Bambu Studio's get_hms_wiki_url);
    /// `print_error` codes only appear in a table, so the caller also copies the code.
    static func errorLookup(code: String, serial: String) -> (url: URL, copiesCode: Bool) {
        let hex = code.replacingOccurrences(of: "-", with: "")
        if hex.count == 16 {
            // `d` routes to the right model's page; the serial's first three characters name the model.
            var c = URLComponents(string: "https://e.bambulab.com/index.php")!
            c.queryItems = [
                URLQueryItem(name: "e", value: hex),
                URLQueryItem(name: "d", value: String(serial.prefix(3))),
                URLQueryItem(name: "s", value: "device_hms"),
                URLQueryItem(name: "lang", value: "en"),
            ]
            return (c.url!, false)
        }
        // A text fragment scrolls to the row in browsers that support it; "-" must be escaped there.
        let fragment = code.replacingOccurrences(of: "-", with: "%2D")
        return (URL(string: "https://wiki.bambulab.com/en/hms/error-code#:~:text=\(fragment)")!, true)
    }

    /// AMS humidity index runs 1 (wet) to 5 (dry): Bambu Studio's legend (AmsMappingPopup.cpp) and
    /// its percent mapping (AMSItem.cpp: under 20% is 5, under 40% is 4, under 60% is 3).
    static func humidityText(_ unit: AMSUnit) -> String? {
        if let p = unit.humidityPercent { return "\(p)%" }
        switch unit.humidityLevel {
        case 4, 5: return "Dry"
        case 3: return "OK"
        case 1, 2: return "Humid"
        default: return nil
        }
    }

    /// Humid enough to warn: index 1 or 2, or 60% and up, where Bambu Studio's mapping gives 2 or 1.
    /// A unit that reports a percent is judged by it, since that is what the card shows.
    static func isHumid(_ unit: AMSUnit) -> Bool {
        if let p = unit.humidityPercent { return p >= 60 }
        return [1, 2].contains(unit.humidityLevel)
    }

    /// Trays under "AMS A · Dry" headers when there is more than one unit or a humidity to show.
    /// External spools come last, without a header.
    static func amsGroups(_ row: Printer) -> [AMSGroup] {
        let trays = row.trays ?? []
        let units = row.amsUnits ?? []
        var ids: [String] = []
        for case let id? in trays.map(\.unit) where !ids.contains(id) {
            ids.append(id)
        }
        let headed = ids.count > 1 || units.contains { humidityText($0) != nil }
        var groups = ids.map { id in
            let unit = units.first { $0.id == id }
            return AMSGroup(
                title: headed ? "AMS \(id)" : nil,
                trays: slots(trays.filter { $0.unit == id }, unit: id),
                humidity: headed ? unit.flatMap(humidityText) : nil,
                humid: unit.map(isHumid) ?? false
            )
        }
        let loose = trays.filter { $0.unit == nil }
        if !loose.isEmpty {
            groups.append(AMSGroup(title: nil, trays: loose))
        }
        return groups
    }

    /// A unit's trays in slot order, with an empty tray (`isEmptySlot`) for each slot the printer left
    /// out. Only AMS, AMS lite, and AMS 2 Pro, which have four slots and one-letter names
    /// (`BambuPrint.unitLabel`); an AMS HT has one slot, so it never has a gap.
    private static func slots(_ trays: [AMSTray], unit id: String) -> [AMSTray] {
        guard id.count == 1, id.first?.isLetter == true else { return trays }
        let labels = (1...4).map { "\(id)\($0)" }
        let filled = labels.map { label in
            trays.first { $0.label == label } ?? AMSTray(id: label, name: nil, remain: nil, color: nil, label: label, unit: id)
        }
        return filled + trays.filter { !labels.contains($0.label ?? "") }
    }

    /// A slot `amsGroups` filled in because the printer reported nothing in it. `BambuPrint.trays`
    /// never makes a tray without a filament, percent, or color.
    static func isEmptySlot(_ tray: AMSTray) -> Bool {
        tray.name == nil && tray.remain == nil && tray.color == nil
    }

    struct HistoryDay: Identifiable {
        let id: Date
        let title: String
        let rows: [JobLogRow]
    }

    static func historyPrinters(_ rows: [JobLogRow]) -> [JobLogRow] {
        var seen = Set<String>()
        return rows.filter { seen.insert($0.serial).inserted }
    }

    static func historyDays(_ rows: [JobLogRow], printer: String?, outcome: String?, now: Date,
                            calendar: Calendar = .current) -> [HistoryDay] {
        let filtered = rows.filter {
            (printer == nil || printer == $0.serial) && (outcome == nil || historyOutcome($0) == outcome)
        }
        let groups = Dictionary(grouping: filtered) { calendar.startOfDay(for: $0.startAt) }
        return groups.keys.sorted(by: >).map { day in
            let title: String
            if calendar.isDate(day, inSameDayAs: now) { title = "Today" }
            else if calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)) == day {
                title = "Yesterday"
            } else {
                var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
                style.calendar = calendar
                style.timeZone = calendar.timeZone
                title = day.formatted(style)
            }
            return HistoryDay(id: day, title: title, rows: groups[day] ?? [])
        }
    }

    static func historySummary(_ row: JobLogRow, showPrinter: Bool) -> String {
        let time = dayTime(row.startAt, now: row.startAt)
        return [
            showPrinter && historyTitle(row) != row.name ? row.name : nil,
            row.seenStartAt == nil ? "First seen \(time)" : time,
            row.duration.map { formatRemain(Int($0)) }
        ].compactMap { $0 }.joined(separator: " · ")
    }

    static func historyDetails(_ row: JobLogRow) -> [String] {
        var result = [(row.seenStartAt == nil ? "First seen " : "Started ") +
            row.startAt.formatted(date: .abbreviated, time: .shortened)]
        if let end = row.endedAt { result.append("Ended " + end.formatted(date: .abbreviated, time: .shortened)) }
        if let material = row.filament, !material.isEmpty { result.append("Filament · \(material)") }
        for (index, code) in (row.pauses ?? []).enumerated() {
            result.append("Pause \(index + 1) · " + (code.isEmpty ? "No error reported." : errorLine(code: code)))
        }
        if historyFailed(row), let code = row.failCode, !code.isEmpty { result.append("Error \(code)") }
        return result
    }

    /// A History row's title: the job, else the printer's name.
    static func historyTitle(_ row: JobLogRow) -> String {
        if let job = row.job, !job.isEmpty { return job }
        return row.name
    }

    /// Printing, Finished, Failed, or Canceled.
    static func historyOutcome(_ row: JobLogRow) -> String {
        guard let outcome = row.outcome else { return "Printing" }
        if isCanceled(row) { return "Canceled" }
        return outcome == JobLog.outcomeFail ? "Failed" : "Finished"
    }

    /// Only a real failure tints its outcome word red; a cancel was someone's choice.
    static func historyFailed(_ row: JobLogRow) -> Bool {
        row.outcome == JobLog.outcomeFail && !isCanceled(row)
    }

    /// "X2D · 14:02 yesterday · 4h 43m · Finished". The printer name only when the log has several printers
    /// and the title isn't already the printer's name.
    static func historyCaption(
        _ row: JobLogRow,
        showPrinter: Bool,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        let parts = historyCaptionParts(row, showPrinter: showPrinter, now: now, calendar: calendar, locale: locale)
        return parts.lead + parts.outcome
    }

    /// `historyCaption` as everything up to the outcome word ("14:02 yesterday · 4h 43m · ") and the word,
    /// so the view tints only the word.
    static func historyCaptionParts(
        _ row: JobLogRow,
        showPrinter: Bool,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> (lead: String, outcome: String) {
        let lead = [
            showPrinter && historyTitle(row) != row.name ? row.name : nil,
            dayTime(row.startAt, now: now, calendar: calendar, locale: locale),
            row.duration.map { formatRemain(Int($0)) },
        ].compactMap { $0 }.joined(separator: " · ")
        return (lead + " · ", historyOutcome(row))
    }

    /// Lines under a History row's caption: why it failed, then how often it paused and the last pause's reason.
    /// A cancel needs no reason: the caption already says Canceled.
    static func historyNotes(_ row: JobLogRow) -> [String] {
        var notes: [String] = []
        if row.outcome == JobLog.outcomeFail, let code = row.failCode, !code.isEmpty, code != cancelCode {
            notes.append(errorLine(code: code))
        }
        if let pauses = row.pauses, let last = pauses.last {
            let n = pauses.count
            let times = n == 1 ? "Paused once" : n == 2 ? "Paused twice" : "Paused \(n) times"
            if last.isEmpty {
                notes.append("\(times).")
            } else if n == 1 {
                notes.append("Paused: \(errorLine(code: last))")
            } else {
                notes.append("\(times). Last: \(errorLine(code: last))")
            }
        }
        return notes
    }

    /// The Clear History alert's text, for `cleared` ended prints and `running` ones that stay.
    static func clearHistoryMessage(cleared: Int, running: Int) -> String {
        let what = cleared == 1 ? "the print" : "the \(cleared) prints"
        var text = "PrintGlance forgets \(what) saved on this Mac. You can't undo this."
        if running > 0 {
            text += running == 1 ? " The print in progress stays." : " The prints in progress stay."
        }
        return text
    }

    static func trayLine(_ tray: AMSTray) -> String {
        let label = tray.label ?? tray.id
        if isEmptySlot(tray) { return "\(label) · Empty" }
        let name = tray.name.map { "\(label) · \($0)" } ?? label
        return tray.remain.map { "\(name)  \($0)%" } ?? name
    }

    /// The reasons and codes block: always while paused or failed, saying "No error reported." when there's
    /// no code, but for a canceled print only when another code came with the cancel.
    static func showsErrors(_ row: Printer) -> Bool {
        switch row.printState {
        case .paused: return true
        case .failed: return !isCanceled(row) || !codeLines(row).isEmpty
        default: return false
        }
    }

    /// Trays matter when you are at the printer: before a print, after one, or on a paused runout.
    static func showsAMS(_ row: Printer) -> Bool {
        [.printing, .starting, .idle, .finished, .failed, .paused].contains(row.printState)
    }

    static func subtitle(_ row: Printer) -> String {
        if row.printState == .starting, let stage = row.stage, !stage.isEmpty {
            return stage
        }
        return stateWord(row)
    }

    /// The card's subtitle. With several printers and the job as the headline, it names the printer
    /// first ("X2D · Printing"), so the card says which printer it shows. One printer needs no name.
    static func subtitle(_ row: Printer, namingPrinter: Bool) -> String {
        let state = subtitle(row)
        guard namingPrinter, headline(row) != row.name else { return state }
        return "\(row.name) · \(state)"
    }

    /// The line under the card after the version in the menu is clicked. Nil when there is nothing to say,
    /// or when an update is known: then the card offers **Update available** instead.
    static func updateCheckLine(_ check: UpdateCheck?, available: String?) -> String? {
        guard available == nil, let check else { return nil }
        switch check {
        case .checking: return "Checking for updates…"
        case .upToDate: return "PrintGlance is up to date"
        case .failed: return "Can't check for updates"
        }
    }

    /// The line under the card while an update installs. Nil before **Update available** is clicked.
    static func updateInstallLine(_ install: UpdateInstall?) -> String? {
        switch install {
        case nil: return nil
        case .downloading: return "Downloading update…"
        case .installing: return "Installing update…"
        case .failed: return "Can't install the update"
        case .installed: return "Quit and reopen to finish updating"
        }
    }

    /// Release tags look like `v1.2.0`; the menu shows `Download PrintGlance 1.2.0`.
    static func downloadTitle(tag: String) -> String {
        let version = tag.first == "v" || tag.first == "V" ? String(tag.dropFirst()) : tag
        return "Download PrintGlance \(version)"
    }

    static func formatRemain(_ seconds: Int) -> String {
        if seconds < 0 { return "--" }
        let d = seconds / 86_400
        let h = (seconds % 86_400) / 3600
        let m = (seconds % 3600) / 60
        if d > 0 {
            return "\(d)d \(h)h"
        }
        if h > 0 {
            return String(format: "%dh %02dm", h, m)
        }
        return "\(m)m"
    }

    /// "16:25", "16:25 tomorrow", "16:25 yesterday", "16:25 Mon" within 6 days, else "Sep 12".
    /// The hour cycle follows `locale`; day and month words stay English like the rest of the app.
    static func dayTime(
        _ date: Date,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: now),
            to: calendar.startOfDay(for: date)
        ).day ?? 0
        if abs(days) > 6 {
            return english(date, DateFormats.shared.pattern("MMMd", locale), calendar)
        }
        let time = english(date, DateFormats.shared.pattern("jmm", locale), calendar)
        switch days {
        case 0: return time
        case 1: return "\(time) tomorrow"
        case -1: return "\(time) yesterday"
        default: return "\(time) \(english(date, "EEE", calendar))"
        }
    }

    /// Formats with the locale's pattern but English words (AM/PM, Mon, Sep).
    private static func english(_ date: Date, _ pattern: String?, _ calendar: Calendar) -> String {
        DateFormats.shared.string(date, pattern: pattern ?? "HH:mm", calendar: calendar)
    }


    static func agoTitle(from ended: Date, now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(ended)))
        return "\(formatRemain(s)) ago"
    }

    /// The big line. Nil when it would only repeat the subtitle. A finished print says "40m ago" for as
    /// long as the menu bar does, then the time it finished ("14:02 yesterday"), which stays useful.
    /// The iPhone's paused card leads with this; the Mac's leads with the reason (`cardHero`).
    static func hero(
        _ row: Printer,
        occupancyEndedAt: Date? = nil,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> String? {
        switch row.printState {
        case .printing, .starting:
            if let eta = row.eta, !eta.isEmpty { return eta }
            return row.remainingS.flatMap { $0 > 0 ? formatRemain($0) : nil }
        case .paused:
            // The finish time slides later while paused; time left holds still.
            return row.remainingS.flatMap { $0 > 0 ? "\(formatRemain($0)) left" : nil }
        case .finished:
            guard let ended = occupancyEndedAt else { return nil }
            return now.timeIntervalSince(ended) < finishTitleFor
                ? agoTitle(from: ended, now: now)
                : dayTime(ended, now: now, calendar: calendar, locale: locale)
        default:
            return nil
        }
    }

    /// The Mac card's big line: `hero`, except while paused. Time left doesn't change then, and the
    /// reason is why you opened the card, so the reason leads and time left sits under the bar.
    static func cardHero(
        _ row: Printer,
        occupancyEndedAt: Date? = nil,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> String? {
        guard row.printState != .paused else { return nil }
        return hero(row, occupancyEndedAt: occupancyEndedAt, now: now, calendar: calendar, locale: locale)
    }

    /// "1h 24m left": under a finish-time hero while Starting or Printing, and under the bar while Paused.
    static func remainingLine(_ row: Printer) -> String? {
        guard let s = row.remainingS, s > 0 else { return nil }
        switch row.printState {
        case .printing, .starting:
            guard let eta = row.eta, !eta.isEmpty else { return nil }
            return "\(formatRemain(s)) left"
        case .paused:
            return "\(formatRemain(s)) left"
        default:
            return nil
        }
    }

    /// "Took 4h 43m" under a finished print's hero, when PrintGlance saw the print start and end.
    /// The start is History's: when PrintGlance first saw the job.
    static func finishMessage(duration: TimeInterval?) -> String? {
        guard let duration, duration >= 60 else { return nil }
        return "Took \(formatRemain(Int(duration)))."
    }

    static func tookLine(_ row: Printer, startedAt: Date?, endedAt: Date?) -> String? {
        guard row.printState == .finished, let startedAt, let endedAt else { return nil }
        let seconds = Int(endedAt.timeIntervalSince(startedAt))
        return seconds >= 60 ? "Took \(formatRemain(seconds))" : nil
    }

    /// "Stopped at 52% · Layer 18 / 29" on a failed or canceled print that got going.
    static func stoppedLine(_ row: Printer) -> String? {
        guard row.printState == .failed, let percent = row.percent, percent > 0 else { return nil }
        let layer = (row.layer ?? 0) > 0 ? layerLine(row) : nil
        return ["Stopped at \(percent)%", layer].compactMap { $0 }.joined(separator: " · ")
    }

    /// The bar and the layer line: Printing and Paused. Starting has neither yet, only 0% and layer 0.
    static func showsProgress(_ row: Printer) -> Bool {
        [.printing, .paused].contains(row.printState)
    }

    /// "Nozzle 186 / 220° · Bed 48 / 60°" while starting. A heater without a target shows only its
    /// temperature; the chamber shows only while it heats.
    static func heatLine(_ row: Printer) -> String? {
        guard row.printState == .starting else { return nil }
        func reading(_ name: String, _ temp: Temp?) -> String? {
            guard let temp else { return nil }
            return temp.target > 0 ? "\(name) \(temp.current) / \(temp.target)°" : "\(name) \(temp.current)°"
        }
        let chamber = row.chamberTemp.flatMap { $0.target > 0 ? reading("Chamber", $0) : nil }
        let parts = [reading("Nozzle", row.nozzleTemp), reading("Bed", row.bedTemp), chamber].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func layerLine(_ row: Printer) -> String? {
        guard let layer = row.layer else { return nil }
        if let total = row.layerTotal, total > 0 {
            return "Layer \(layer) / \(total)"
        }
        return "Layer \(layer)"
    }

    /// Only a slot-specific HMS message identifies a tray. A generic runout never implies A1.
    static func runoutSlot(_ row: Printer) -> String? {
        guard showsErrors(row), let code = row.hmsCode else { return nil }
        let groups = code.split(separator: "-").compactMap { UInt16($0, radix: 16) }
        guard groups.count == 4, groups[2] == 2, groups[3] == 1, groups[1] & 0xF0FF == 0x2000 else { return nil }
        let module = groups[0] >> 8
        let unit = Int(groups[0] & (module == 0x18 ? 0x7F : 0xFF))
        let slot = Int(groups[1] >> 8 & 0xF)
        guard unit < 8, slot < 4, [0x07, 0x12, 0x18].contains(module) else { return nil }
        if module == 0x18 { return BambuPrint.unitLabel(128 + unit) }
        return "\(BambuPrint.unitLabel(unit))\(slot + 1)"
    }

    static func displayedTray(_ tray: AMSTray, row: Printer) -> String {
        let label = tray.label ?? tray.id
        return runoutSlot(row) == label ? "\(label) · Runout" : trayLine(tray)
    }

    static func visibleForecast(_ row: Printer) -> Runout? {
        guard row.printState.isTimed, runoutSlot(row) == nil else { return nil }
        return row.runout
    }

    static func filamentLine(_ row: Printer) -> String? {
        if let slot = runoutSlot(row), row.filamentSlot == nil || row.filamentSlot == slot { return nil }
        var text: String?
        if let fil = row.filament, !fil.isEmpty {
            if let remain = row.filamentRemain {
                text = "\(fil)  \(remain)%"
            } else {
                text = fil
            }
        }
        if let nozzle = row.nozzle, !nozzle.isEmpty {
            if let text {
                return "\(text) · \(nozzle)"
            }
            return nozzle
        }
        return text
    }

    /// "PLA Matte in A2 may run out around 15:45." under the bar, and the runout notice body.
    static func runoutLine(_ r: Runout) -> String {
        let what = [r.name ?? "Filament", r.tray.map { "in \($0)" }].compactMap { $0 }.joined(separator: " ")
        var line: String
        if r.soon {
            line = "\(what) may run out soon."
        } else if let at = r.at {
            line = "\(what) may run out around \(at)."
        } else {
            line = "\(what) may run out at about \(r.percent)%."
        }
        if let backup = r.backup {
            line += " Matching filament in \(backup)."
        }
        return line
    }

    /// How strongly to outline a filament color dot (`RRGGBBAA`), as an opacity of the text color.
    /// Firm where the dot is close to the panel behind it (black in dark mode, white or pale in light
    /// mode, see-through in either), so it doesn't disappear; faint elsewhere, so colors don't look heavy.
    static func dotOutline(hex: String, dark: Bool) -> Double {
        guard hex.count == 8, let v = UInt32(hex, radix: 16) else { return 0 }
        func linear(_ byte: UInt32) -> Double {
            let c = Double(byte & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        // Relative luminance (WCAG) of the panel, and of the dot over it.
        let panel = dark ? 0.02 : 0.85
        let alpha = Double(v & 0xFF) / 255
        let color = 0.2126 * linear(v >> 24) + 0.7152 * linear(v >> 16) + 0.0722 * linear(v >> 8)
        let dot = color * alpha + panel * (1 - alpha)
        let contrast = (max(dot, panel) + 0.05) / (min(dot, panel) + 0.05)
        guard contrast < 2 else { return 0.15 }
        return dark ? 0.55 : 0.25
    }

    private static func a11y(_ row: Printer, ago: String? = nil) -> String {
        let st = row.printState
        let timed = st.isTimed
        var parts = [row.name, [stateWord(row).lowercased(), ago].compactMap { $0 }.joined(separator: " ")]
        if let p = row.percent, timed || st == .failed {
            parts.append("\(p) percent")
        }
        if st.isActive, let eta = row.eta, !eta.isEmpty {
            parts.append("finish \(eta)")
        }
        if timed, let layer = layerLine(row) {
            parts.append(layer.lowercased())
        }
        if timed, let nozzle = row.nozzle, !nozzle.isEmpty {
            parts.append("\(nozzle.lowercased()) nozzle")
        }
        return parts.joined(separator: ", ")
    }
}

/// Every row's finish time is formatted on every pass, and a `DateFormatter` and a template lookup are slow
/// to make: one of each per pattern, locale, and time zone, kept. A changed time zone or 12/24-hour setting is
/// a new key. The lock guards the dictionaries and the formatter in use; the widget formats off the main thread.
private final class DateFormats: @unchecked Sendable {
    static let shared = DateFormats()
    private let lock = NSLock()
    private var patterns: [String: String] = [:]
    private var formatters: [String: DateFormatter] = [:]

    /// The locale's pattern for a template, such as "HH:mm" for "jmm" in en_GB.
    func pattern(_ template: String, _ locale: Locale) -> String? {
        let key = "\(template)|\(locale.identifier)|\(locale.hourCycle)"
        lock.lock()
        defer { lock.unlock() }
        if let hit = patterns[key] { return hit }
        let made = DateFormatter.dateFormat(fromTemplate: template, options: 0, locale: locale)
        patterns[key] = made
        return made
    }

    /// English words (AM/PM, Mon, Sep) in the calendar's time zone.
    func string(_ date: Date, pattern: String, calendar: Calendar) -> String {
        let key = "\(pattern)|\(calendar.identifier)|\(calendar.timeZone.identifier)"
        lock.lock()
        defer { lock.unlock() }
        let f = formatters[key] ?? {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            f.dateFormat = pattern
            formatters[key] = f
            return f
        }()
        return f.string(from: date)
    }
}

enum GlanceCopy {
    static func feedDownDetail(reason: String?) -> String {
        let r = reason ?? ""
        // Status reads need no LAN Only or Developer Mode (Bambu's third-party integration page),
        // so a refusal means the wrong host or a printer that is still booting.
        if r.contains("ECONNREFUSED") {
            return "The printer refused the connection. It may still be starting up, or another device may have its IP address now. Check the IP address on the printer's LAN or Network page."
        }
        if codeRejected(reason) {
            return "The access code was rejected. Check the access code on the printer's LAN or Network page."
        }
        if let other = wrongSerial(reason) {
            return "The printer at this IP address has serial \(other). Check the serial number and the IP address on the printer's LAN or Network page."
        }
        return "Can't reach the printer. Check Wi-Fi and the IP address."
    }

    /// Under an offline printer's card, or under "Can't reach printer" (nil row) before any printer reported.
    /// A printer that was idle or done when last heard from, or never answered, is most likely switched off,
    /// so that reads calm. A print that was running and a rejected code keep `feedDownDetail`. A printer that took
    /// the connection but sent no state is on, so it gets `awaitingStateDetail` whatever the link last failed with.
    static func offlineDetail(_ row: Printer?, reason: String?) -> String {
        if let row, GlanceContent.offlineKind(row) == .awaitingState { return awaitingStateDetail }
        let switchedOff = row.map { GlanceContent.offlineKind($0) == .switchedOff } ?? true
        guard switchedOff, !codeRejected(reason) else { return feedDownDetail(reason: reason) }
        // A refusal means something answers at that IP: a printer still booting, or another device.
        if reason?.contains("ECONNREFUSED") == true {
            return "It may be switched off or still starting up. If it's on, check the IP address on the printer's LAN or Network page."
        }
        return "It may be switched off. If it's on, check Wi-Fi and the IP address."
    }

    /// A printer that took the connection but hasn't said what it is doing. PrintGlance keeps asking (`Pushall`).
    static let awaitingStateDetail = "Connected, but the printer hasn't sent its status. Try restarting the printer."

    /// The serial the printer at that address named, when it isn't the one saved.
    static func wrongSerial(_ reason: String?) -> String? {
        let prefix = MQTT311Client.wrongSerialReason + " "
        guard let reason, reason.hasPrefix(prefix) else { return nil }
        return String(reason.dropFirst(prefix.count))
    }

    /// The printer answered and refused the access code.
    static func codeRejected(_ reason: String?) -> Bool {
        reason?.hasPrefix("MQTT CONNACK") == true
    }

    /// Before any printer reports, the menu bar and the panel speak for every printer at once. A rejected
    /// access code wins, since it needs the user and the panel offers Update Access Code… for it; one
    /// printer switched off must not show the moon over another that refuses its code.
    static func feedDownReason(focused: String?, all: [String]) -> String? {
        all.first(where: codeRejected) ?? focused ?? all.first
    }

    /// Under the welcome step's "PrintGlance is in your menu bar." macOS hides icons that don't fit, left first.
    static let keepIconInView = "To keep the icon in view, hold Command and drag it to the right."

    /// The notice for a menu bar icon macOS hid. `compactOn`: the compact icon is already on, so there is nothing
    /// to offer. `menuBarSettings`: macOS 26 or later, whose System Settings > Menu Bar can turn an app's icon off.
    static func hiddenIconNotice(compactOn: Bool, menuBarSettings: Bool) -> HiddenIconNotice {
        var order = "To change the order of menu bar icons, hold Command and drag them. Icons further right stay visible longest."
        if menuBarSettings {
            order += " Also make sure PrintGlance is allowed in System Settings > Menu Bar."
        }
        var paragraphs = ["macOS hid the PrintGlance icon because there's no room for it.", order]
        var actions: [HiddenIconNotice.Action] = [.ok]
        if !compactOn {
            paragraphs.append("The compact icon leaves out the percent and finish time, so it takes less room.")
            actions.append(.useCompactIcon)
        }
        if menuBarSettings {
            actions.append(.openMenuBarSettings)
        }
        paragraphs.append("While the icon is hidden, open PrintGlance from Spotlight or Finder to see the print card.")
        return HiddenIconNotice(title: "The menu bar is full", message: paragraphs.joined(separator: "\n\n"), actions: actions)
    }
}

/// Bambu's descriptions of printer codes, keyed by the code's hex digits in capitals without dashes, as Bambu's
/// lists have them. Set once, off the main thread, when the Mac app starts; read from anywhere.
final class BambuWords: @unchecked Sendable {
    private let lock = NSLock()
    private var words: [String: String] = [:]

    func set(_ words: [String: String]) {
        lock.lock()
        defer { lock.unlock() }
        self.words = words
    }

    /// Bambu's description of a code in either form (0700-8010, 0500-0400-0003-0008); "" when Bambu lists the
    /// code without one; nil when it isn't listed, or the lists haven't been read.
    func text(for code: String) -> String? {
        let key = String(code.uppercased().filter(\.isHexDigit))
        lock.lock()
        defer { lock.unlock() }
        return words[key]
    }
}
