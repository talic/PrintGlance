import Foundation

struct PrintDoc: Codable, Equatable, Sendable {
    var v: Int
    var updatedAt: String?
    var focusId: String?
    var printers: [Printer]

    static func == (lhs: PrintDoc, rhs: PrintDoc) -> Bool {
        lhs.v == rhs.v && lhs.focusId == rhs.focusId && lhs.printers == rhs.printers
    }

    /// The printer that needs you: Paused, then Printing or Starting (finishing soonest), then lost mid-print,
    /// then Failed, then Finished or Canceled, then the rest (a rejected code and a printer that sends no state
    /// among them), then offline and probably switched off.
    /// Focus breaks ties, then saved order.
    func displayRow() -> Printer? {
        ranked().first
    }

    /// Every printer in `displayRow` order.
    func ranked() -> [Printer] {
        func key(_ i: Int, _ p: Printer) -> (Int, Int, Int, Int) {
            let tier: Int
            switch p.printState {
            case .paused: tier = 0
            case .printing, .starting: tier = 1
            case .failed: tier = GlanceContent.isCanceled(p) ? 4 : 3
            case .finished: tier = 4
            case .offline:
                switch GlanceContent.offlineKind(p) {
                case .lost: tier = 2
                case .switchedOff: tier = 6
                default: tier = 5
                }
            default: tier = 5
            }
            let soonest = tier == 1 ? p.positiveTimeLeft ?? .max : 0
            return (tier, p.id == focusId ? 0 : 1, soonest, i)
        }
        return printers.enumerated().sorted { key($0.offset, $0.element) < key($1.offset, $1.element) }.map(\.element)
    }
}

/// `Printer.state` as a type. The row keeps the printer's word (`gcode_state`, or OFFLINE), which is the feed's
/// and `printers.json`'s format; code decides on this.
enum PrintState: Equatable, Sendable, ExpressibleByStringLiteral {
    case starting, printing, paused, finished, failed, idle, offline
    /// A state PrintGlance has no word for, such as SLICING, passed through as the printer sent it.
    case other(String)

    init(_ raw: String) {
        switch raw.uppercased() {
        case "PREPARE": self = .starting
        case "RUNNING": self = .printing
        case "PAUSE": self = .paused
        case "FINISH": self = .finished
        case "FAILED": self = .failed
        case "IDLE": self = .idle
        case "OFFLINE": self = .offline
        default: self = .other(raw)
        }
    }

    init(stringLiteral raw: String) {
        self.init(raw)
    }

    /// The printer's word for it, as `Printer.state` holds it.
    var raw: String {
        switch self {
        case .starting: "PREPARE"
        case .printing: "RUNNING"
        case .paused: "PAUSE"
        case .finished: "FINISH"
        case .failed: "FAILED"
        case .idle: "IDLE"
        case .offline: "OFFLINE"
        case let .other(raw): raw
        }
    }

    /// Starting or printing: the nozzle is busy with a print.
    var isActive: Bool { self == .starting || self == .printing }
    /// Starting, printing, or paused: a print with time left.
    var isTimed: Bool { isActive || self == .paused }
    /// Paused or failed: the printer says why with codes.
    var isStopped: Bool { self == .paused || self == .failed }
}

struct AMSTray: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var name: String?
    /// Percent left, when the AMS reports it. Nil for an external spool, which the printer can't measure.
    var remain: Int?
    var color: String?
    /// The printer's name for the slot: A1…D4, HT-A, External, External L/R.
    var label: String? = nil
    /// `AMSUnit.id` of the unit holding this tray. Nil for an external spool.
    var unit: String? = nil
    /// Grams on a full spool, from its tag. Nil when the printer sends none.
    var weight: Int? = nil
    /// Bambu's product code from the spool's tag (`tray_id_name`): "A01-W3" is PLA Matte Bone White, as printed on
    /// its box. Nil for a spool without a tag.
    var code: String? = nil
    /// The serial number from the spool's tag (`tray_uuid`), the same on both of its tags and different on every
    /// spool. Nil for a spool without a tag, which the printer sends as zeros.
    var spool: String? = nil
}

struct AMSUnit: Codable, Equatable, Sendable {
    /// A, B, … or HT-A for an AMS HT.
    var id: String
    /// 1 (wet) to 5 (dry).
    var humidityLevel: Int? = nil
    /// Percent, from AMS 2 Pro and AMS HT.
    var humidityPercent: Int? = nil
}

/// A heater in whole °C, cut off like Bambu Studio shows it. Target 0 means it isn't heating.
struct Temp: Codable, Equatable, Sendable {
    var current: Int
    var target: Int
}

struct Printer: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var state: String
    var percent: Int?
    var remainingS: Int?
    /// Zero is also sent while the printer is still working out a new estimate.
    var positiveTimeLeft: Int? { remainingS.flatMap { $0 > 0 ? $0 : nil } }
    var job: String?
    var layer: Int?
    var layerTotal: Int?
    var eta: String?
    var filament: String?
    var filamentRemain: Int?
    /// AMS `tray_color` as RRGGBBAA. Nil when the printer sends none.
    var filamentColor: String? = nil
    /// Dual-nozzle printers: Left or Right. Nil when the printer has one nozzle or does not send it.
    var nozzle: String? = nil
    /// The active spool's slot: A1…D4, HT-A, External. Nil when no slot is in use or it isn't in `trays`.
    var filamentSlot: String? = nil
    /// MQTT `task_id`, or `subtask_id` when `task_id` is missing. Not the display job label.
    var jobId: String? = nil
    /// PREPARE stage word. Nil when not preparing or the printer sent none.
    var stage: String? = nil
    var trays: [AMSTray]? = nil
    /// First AMS unit's humidity index 1–5. Kept for the feed format; the card reads `amsUnits`.
    var humidity: Int? = nil
    var amsUnits: [AMSUnit]? = nil
    /// First HMS code as AAAA-BBBB-CCCC-DDDD. Paused or failed, once PrintGlance heard the printer in another state
    /// first, the first one that wasn't already showing a minute before the stop, else nil (`BambuSnapshot.printer`).
    var hmsCode: String? = nil
    /// Non-zero `print_error` as AAAA-BBBB, the form Bambu Studio shows.
    var printError: String? = nil
    /// Offline only: when the last report arrived. Nil while online so rows stay equal between messages.
    var lastSeen: Date? = nil
    /// Offline only: `gcode_state` from the last report.
    var lastState: String? = nil
    /// Starting only, so rows stay equal between reports while printing. The nozzle in use.
    var nozzleTemp: Temp? = nil
    var bedTemp: Temp? = nil
    var chamberTemp: Temp? = nil
    /// Printing or paused: where a spool should run out before the end.
    var runout: Runout? = nil
    /// Offline only: the printer answered and refused the access code. `GlanceModel` sets it from the link,
    /// so the card, list, and menu bar can tell it from a printer that is switched off.
    var codeRejected: Bool? = nil
    /// Offline only: the printer took the connection in this session (CONNACK) but hasn't sent its state, even when
    /// asked again (`Pushall.awaitingState`). `GlanceModel` sets it from the link, so the card doesn't call a printer
    /// it is talking to switched off.
    var awaitingState: Bool? = nil

    var printState: PrintState { PrintState(state) }
    /// Offline only: what the printer was doing when it was last heard.
    var lastPrintState: PrintState? { lastState.map { PrintState($0) } }
}

enum FeedResult: Equatable, Sendable {
    case doc(PrintDoc)
    case feedDown
    case needsSetup
    case connecting
}
