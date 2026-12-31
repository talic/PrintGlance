import Foundation

/// Nine hours from `startHour` on this Mac's clock: the finished notice waits for the end, and
/// finishing soon is skipped inside.
struct QuietHours: Hashable, Sendable {
    /// 0–23. One of `starts`.
    var startHour: Int

    static let hours = 9
    /// The Notifications menu's choices: 9 PM, 10 PM, 11 PM, and midnight.
    static let starts = [21, 22, 23, 0]
    static let `default` = QuietHours(startHour: 22)

    /// 7 for a 10 PM start.
    var endHour: Int { (startHour + Self.hours) % 24 }

    func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        let hour = calendar.component(.hour, from: date)
        if startHour < endHour { return hour >= startHour && hour < endHour }
        return hour >= startHour || hour < endHour
    }

    /// Next `endHour`:00 local on or after `date`. If `date` is before `endHour`, that morning.
    func nextMorning(from date: Date, calendar: Calendar = .current) -> Date {
        var comps = calendar.dateComponents([.year, .month, .day], from: date)
        comps.hour = endHour
        comps.minute = 0
        comps.second = 0
        let morning = calendar.date(from: comps) ?? date
        if calendar.component(.hour, from: date) < endHour {
            return morning
        }
        return calendar.date(byAdding: .day, value: 1, to: morning) ?? morning
    }

    /// When a Finished notice due at `now` shows: nil for now, or the window's end while inside it.
    func finishShowsAt(_ now: Date, calendar: Calendar = .current) -> DateComponents? {
        guard contains(now, calendar: calendar) else { return nil }
        return calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: nextMorning(from: now, calendar: calendar))
    }
}

enum ComingOffPhase: String, Equatable {
    case scheduled
    case done       // Delivered or skipped when due.
    case ended      // The next print may reuse this ID.
    case quiet      // Forecast inside Quiet Hours, still subject to change.
    case shortPrint // Started within the lead time.
}

struct ComingOffAction: Equatable {
    var identifier: String
    var cancelIds: [String]
    var interval: TimeInterval?
    var immediate: Bool
    var title: String
    /// The job, under the title. Empty when the printer gave no job name.
    var subtitle: String = ""
    var body: String

    static func cancelOnly(_ id: String) -> ComingOffAction {
        ComingOffAction(
            identifier: id,
            cancelIds: [id],
            interval: nil,
            immediate: false,
            title: "",
            body: ""
        )
    }
}

/// Once-per-job "Print finishing soon" banner, `PrintNotifyPrefs.comingOffLead` minutes before the end.
/// Not a `PrintNotify` state edge.
///
/// The notice is scheduled ahead, at the time the printer's time left points to. That time left doesn't
/// always keep pace with the clock: after a speed change the printer's minutes can last longer or
/// shorter than a minute. So each report is weighed against when the notice fires:
/// - Still to come: it moves when the time left points more than `jumpS` away from it. Once the time
///   left reaches the lead time, it comes at once in place of the one on its way, and says what's left.
/// - Gone out: it isn't sent again for drift, a pause, or a lost connection. It is scheduled again only
///   if the print now says the notice is more than `againS` away.
struct ComingOff: Equatable {
    static let jumpS = 120
    /// A notice that went out is scheduled again only when it would now fire further ahead than this:
    /// the print was held up for a long time that the app didn't see (this Mac asleep, the app quit),
    /// or its time left jumped far up. Minutes that run slow don't get it this far.
    static let againS = 600
    static let listKey = "pg.comingoff.phase"
    static let fireAtKey = "pg.comingoff.fireAt"
    /// Held the delay from scheduling, which a steady print outran by a minute a minute. Dropped on
    /// save; a notice saved then has no fire time, so it reschedules once.
    static let oldFireInKey = "pg.comingoff.remain"

    var phase: [String: ComingOffPhase] = [:]
    /// When the scheduled notice fires, in whole seconds since 1970. It moves when the remaining
    /// time jumps or the lead time changes. A time that has passed means the notice went out.
    var scheduledFireAt: [String: Int] = [:]

    static func notificationId(serial: String, jobId: String) -> String {
        "pg.comingoff.\(serial).\(jobId)"
    }

    static func load(_ d: UserDefaults) -> ComingOff {
        var out = ComingOff()
        // A malformed entry must not reschedule other printers' notices or repeat a delivered one.
        out.phase = (d.dictionary(forKey: listKey) ?? [:]).compactMapValues {
            ($0 as? String).flatMap(ComingOffPhase.init(rawValue:))
        }
        for (key, value) in d.dictionary(forKey: fireAtKey) ?? [:] where out.phase[key] == .scheduled {
            if let seconds = value as? Int, seconds > 0, seconds <= Self.seconds(.distantFuture) {
                out.scheduledFireAt[key] = seconds
            }
        }
        return out
    }

    func save(_ d: UserDefaults) {
        var raw: [String: String] = [:]
        for (k, v) in phase {
            raw[k] = v.rawValue
        }
        d.set(raw, forKey: Self.listKey)
        d.removeObject(forKey: Self.oldFireInKey)
        d.set(scheduledFireAt, forKey: Self.fireAtKey)
    }

    /// Finishing soon was turned off: the notices on their way, to cancel. Turned on again, a print still
    /// running gets its notice scheduled anew.
    mutating func cancelScheduled() -> [String] {
        var ids: [String] = []
        for (key, p) in phase where p == .scheduled {
            guard let bar = key.firstIndex(of: "|") else { continue }
            ids.append(Self.notificationId(serial: String(key[..<bar]), jobId: String(key[key.index(after: bar)...])))
            phase[key] = nil
            scheduledFireAt[key] = nil
        }
        return ids.sorted()
    }

    /// A removed printer: its scheduled notices, to cancel.
    mutating func forget(serial: String) -> [String] {
        var ids: [String] = []
        for key in Array(phase.keys) where key.hasPrefix("\(serial)|") {
            if phase[key] == .scheduled {
                ids.append(Self.notificationId(serial: serial, jobId: String(key.dropFirst(serial.count + 1))))
            }
            phase[key] = nil
            scheduledFireAt[key] = nil
        }
        return ids
    }

    mutating func consider(
        printer: Printer,
        prefs: PrintNotifyPrefs,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ComingOffAction? {
        let serial = printer.id
        let jobId = printer.jobId ?? ""
        let key = "\(serial)|\(jobId)"
        let id = Self.notificationId(serial: serial, jobId: jobId)
        let state = printer.printState

        var cancelIds: [String] = []
        for existing in Array(phase.keys) where existing.hasPrefix("\(serial)|") && existing != key {
            // Another printer can report first on relaunch. A placeholder Offline
            // row can withdraw a pending timer but must not forget a delivered one.
            let previous = String(existing.dropFirst(serial.count + 1))
            let pending = phase[existing] == .scheduled && !wentOut(existing, now: now)
            if state == .offline && !pending { continue }
            if pending {
                cancelIds.append(Self.notificationId(serial: serial, jobId: previous))
            } else if previous.isEmpty && state.isTimed && phase[key] == nil {
                // An ID arriving late belongs to the print we were already watching.
                phase[key] = wentOut(existing, now: now) ? .done : phase[existing]
            }
            phase[existing] = nil
            scheduledFireAt[existing] = nil
        }

        let action: ComingOffAction?
        switch state {
        case .printing:
            action = running(
                printer: printer,
                key: key,
                id: id,
                prefs: prefs,
                now: now,
                calendar: calendar
            )
        case .finished, .idle, .failed:
            action = complete(key: key, id: id)
        case .starting:
            action = pauseOrOffline(key: key, id: id, now: now)
            if prefs.comingOff, phase[key] == nil || phase[key] == .ended,
               let seconds = printer.positiveTimeLeft, seconds <= prefs.comingOffLead * 60 {
                phase[key] = .shortPrint
            }
        default:
            action = pauseOrOffline(key: key, id: id, now: now)
        }

        if cancelIds.isEmpty {
            return action
        }
        if var action {
            action.cancelIds = Array(Set(action.cancelIds + cancelIds))
            return action
        }
        return ComingOffAction(
            identifier: cancelIds[0],
            cancelIds: cancelIds,
            interval: nil,
            immediate: false,
            title: "",
            body: ""
        )
    }

    private mutating func running(
        printer: Printer,
        key: String,
        id: String,
        prefs: PrintNotifyPrefs,
        now: Date,
        calendar: Calendar
    ) -> ComingOffAction? {
        if phase[key] == .ended { phase[key] = nil }
        guard prefs.comingOff, let remainingS = printer.positiveTimeLeft else {
            return pauseOrOffline(key: key, id: id, now: now)
        }
        let fireInS = max(0, remainingS - prefs.comingOffLead * 60)
        let sent = phase[key] == .done || wentOut(key, now: now)
        if sent && fireInS <= Self.againS {
            phase[key] = .done
            scheduledFireAt[key] = nil
            return nil
        }

        // RUNNING can precede the first layer. A print that begins inside the
        // selected lead time gets a useful reminder halfway through instead.
        let underway = printer.percent.map { $0 > 1 } ?? ((printer.layer ?? 0) > 1)
        if !underway || printer.layer == 0 {
            let cancel = pauseOrOffline(key: key, id: id, now: now)
            if !sent && fireInS == 0 { phase[key] = .shortPrint }
            return cancel
        }
        if phase[key] == .shortPrint, fireInS == 0 {
            if let percent = printer.percent {
                if percent < 50 { return nil }
            } else if let layer = printer.layer, let total = printer.layerTotal, total > 0, layer < total - layer {
                return nil
            }
        }

        if let quiet = prefs.quietWindow, quiet.contains(now.addingTimeInterval(TimeInterval(fireInS)), calendar: calendar) {
            // A forecast can move out of Quiet Hours. Only skip for good once due.
            let wasQuiet = phase[key] == .quiet
            phase[key] = fireInS == 0 ? .done : .quiet
            scheduledFireAt[key] = nil
            return wasQuiet ? nil : ComingOffAction.cancelOnly(id)
        }

        let title = "\(GlanceContent.noticeName(printer)) finishing soon"
        let subtitle = printer.job ?? ""
        // Already inside the lead time: say what is actually left.
        let minutes = fireInS > 0 ? prefs.comingOffLead : (remainingS + 59) / 60
        let body = "About \(minutes) \(minutes == 1 ? "minute" : "minutes") left."

        // Compared as a date: the delay shrinks with the clock, the fire time doesn't. The printer
        // counts in whole minutes, so a steady print wobbles by under one. Every lead time is at
        // least 5 minutes from the next, so changing it moves the date past `jumpS` too.
        let fireAt = Self.seconds(now) + fireInS
        let pending = phase[key] == .scheduled ? scheduledFireAt[key] : nil

        if fireInS == 0 {
            phase[key] = .done
            scheduledFireAt[key] = nil
            // It hasn't come. One on its way would come late and say too much is left (the time
            // left dropped, or the printer's minutes ran fast), so this one comes now in its place.
            return ComingOffAction(
                identifier: id,
                cancelIds: [id],
                interval: nil,
                immediate: true,
                title: title,
                subtitle: subtitle,
                body: body
            )
        }

        if let pending, abs(pending - fireAt) <= Self.jumpS {
            return nil
        }
        phase[key] = .scheduled
        scheduledFireAt[key] = fireAt
        return ComingOffAction(
            identifier: id,
            cancelIds: [id],
            interval: TimeInterval(fireInS),
            immediate: false,
            title: title,
            subtitle: subtitle,
            body: body
        )
    }

    /// A notice still to come is canceled until printing resumes. One that went out stays: there is
    /// nothing to cancel, and forgetting it would send it again on resume.
    private mutating func pauseOrOffline(key: String, id: String, now: Date) -> ComingOffAction? {
        guard phase[key] == .scheduled, !wentOut(key, now: now) else { return nil }
        phase[key] = nil
        scheduledFireAt[key] = nil
        return ComingOffAction.cancelOnly(id)
    }

    /// The notice scheduled for this job has fired. False for one saved without a fire time.
    private func wentOut(_ key: String, now: Date) -> Bool {
        guard phase[key] == .scheduled, let fireAt = scheduledFireAt[key] else { return false }
        return fireAt <= Self.seconds(now)
    }

    /// Whole seconds since 1970, like `scheduledFireAt`.
    private static func seconds(_ date: Date) -> Int {
        Int(date.timeIntervalSince1970.rounded())
    }

    /// An observed end is distinct from a delivered reminder. A reprint can
    /// reuse the ID, and a printer can name its next job while still Finished.
    private mutating func complete(key: String, id: String) -> ComingOffAction? {
        guard let had = phase[key] else { return nil }
        phase[key] = .ended
        scheduledFireAt[key] = nil
        return had == .scheduled ? ComingOffAction.cancelOnly(id) : nil
    }
}
