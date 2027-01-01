import Foundation

enum BambuJSON {
    static func intValue(_ any: Any?) -> Int? {
        switch any {
        case let n as Int:
            return n
        case let n as Int64:
            return Int(n)
        case let n as Double:
            return Int(exactly: n.rounded(.towardZero))
        case let n as NSNumber:
            return n.intValue
        case let s as String:
            return Int(s)
        default:
            return nil
        }
    }

    static func stringValue(_ any: Any?) -> String? {
        if let s = any as? String { return s }
        return nil
    }

    static func dict(_ any: Any?) -> [String: Any]? {
        any as? [String: Any]
    }

    static func array(_ any: Any?) -> [Any]? {
        any as? [Any]
    }
}

enum BambuPrint {
    static let staleAfter: TimeInterval = 120
    static let offlineGrace: TimeInterval = 30

    /// JSON booleans bridge to NSNumber too. A status reading must be a number.
    private static func reading(_ raw: Any?) -> Double? {
        guard let raw, CFGetTypeID(raw as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
        if let number = raw as? NSNumber { return number.doubleValue }
        return (raw as? String).flatMap(Double.init)
    }

    private static let progress = ["mc_percent": 100, "mc_remaining_time": 43_200, "layer_num": 65_535, "stg_cur": 255]

    private static func count(_ raw: Any?, through limit: Int) -> Int? {
        guard let number = reading(raw), let n = Int(exactly: number), (0...limit).contains(n) else { return nil }
        return n
    }

    /// A1 and P1 send only changes after the initial state. Look at the incoming fields alone,
    /// even inside push_status. Filament data and acknowledgements can arrive without a status.
    static func isStatusDelta(_ report: [String: Any]) -> Bool {
        if progress.contains(where: { count(report[$0.key], through: $0.value) != nil }) { return true }
        for key in ["bed_temper", "nozzle_temper", "chamber_temper"] {
            if let degrees = reading(report[key]), (0..<1_000).contains(degrees) { return true }
        }
        // A heater delta may omit the active nozzle and the other half of the device object.
        guard let device = BambuJSON.dict(report["device"]) else { return false }
        func heater(_ raw: Any?) -> Bool {
            guard let n = count(raw, through: Int(UInt32.max)), let temp = packedTemp(n) else { return false }
            return temp.current < 1_000 && temp.target < 1_000
        }
        if heater(device["bed_temp"]) { return true }
        for key in ["bed", "ctc"] {
            let info = BambuJSON.dict(BambuJSON.dict(device[key])?["info"])
            if heater(info?["temp"]) { return true }
        }
        let nozzles = BambuJSON.array(BambuJSON.dict(device["extruder"])?["info"]) ?? []
        return nozzles.contains { heater(BambuJSON.dict($0)?["temp"]) }
    }

    /// The first job after Idle may have no previous identity to compare against. A new name,
    /// task or advancing progress needs a state, even if it arrived before the state delta.
    /// Keep the merge rules separate so a running print can still gain a late name or task ID.
    static func needsNewState(_ previous: [String: Any], _ incoming: [String: Any]) -> Bool {
        if jobChanged(previous, incoming) { return true }
        let state = PrintState(BambuJSON.stringValue(previous["gcode_state"]) ?? "")
        guard [.idle, .finished, .failed].contains(state) else { return false }
        for key in ["task_id", "subtask_id", "subtask_name", "gcode_file"] {
            let value = stringify(incoming[key])
            if !value.isEmpty, value != stringify(previous[key]) { return true }
        }
        return progress.contains { key, limit in
            guard let value = count(incoming[key], through: limit), value > 0 else { return false }
            return value != count(previous[key], through: limit)
        }
    }

    static func merge(_ dst: inout [String: Any], incoming: [String: Any]) {
        guard !incoming.isEmpty else { return }
        // Task, state, progress and time can arrive in separate deltas. A local reprint
        // may even have the same (or no) task ID. Never borrow the previous job's clock.
        let previous = PrintState(BambuJSON.stringValue(dst["gcode_state"]) ?? "")
        let next = PrintState(BambuJSON.stringValue(incoming["gcode_state"]) ?? "")
        let restart = [.finished, .failed, .idle].contains(previous) && next.isTimed
        let changed = jobChanged(dst, incoming)
        // A1 and P1 printers send only what changed, so a cleared value the new print shares
        // with the last one never comes back. Keep the name, and on a restart the layer total.
        if changed {
            dst.removeValue(forKey: "total_layer_num")
            dst.removeValue(forKey: "gcode_file")
        }
        // At 0% (or none) on a restart, the progress is the new print's, sent ahead of its state.
        if changed || (restart && (BambuJSON.intValue(dst["mc_percent"]) ?? 0) > 0) {
            for key in ["layer_num", "mc_percent", "mc_remaining_time", "stg_cur"] {
                dst.removeValue(forKey: key)
            }
        }
        if changed || restart {
            dst.removeValue(forKey: "print_error")
        }
        mergeObjects(&dst, incoming)
    }

    /// Like Bambu Studio's json_diff: nested objects merge key by key, so a report that sends only
    /// `device.extruder` keeps `device.bed`. Arrays and values are replaced whole.
    private static func mergeObjects(_ dst: inout [String: Any], _ incoming: [String: Any]) {
        for (k, v) in incoming {
            if let new = v as? [String: Any], var old = dst[k] as? [String: Any] {
                mergeObjects(&old, new)
                dst[k] = old
            } else {
                dst[k] = v
            }
        }
    }

    private static func jobChanged(_ dst: [String: Any], _ incoming: [String: Any]) -> Bool {
        for key in ["task_id", "subtask_id", "subtask_name"] {
            guard incoming[key] != nil else { continue }
            let old = stringify(dst[key])
            let new = stringify(incoming[key])
            if old.isEmpty || new.isEmpty { continue }
            if old != new { return true }
        }
        return false
    }

    private static func stringify(_ any: Any?) -> String {
        guard let any else { return "" }
        if let s = any as? String { return s }
        return "\(any)"
    }

    static func humanGcodeStem(_ gcodeFile: Any?) -> String? {
        guard let raw = BambuJSON.stringValue(gcodeFile)?.trimmingCharacters(in: .whitespaces),
              !raw.isEmpty else { return nil }
        let s = raw.replacingOccurrences(of: "\\", with: "/")
        let low = s.lowercased()
        if low.hasPrefix("cache/") || low.contains("/cache/") { return nil }
        var stem = s.split(separator: "/").last.map(String.init) ?? s
        // Sliced files are "Benchy.gcode.3mf", so strip every known extension, not just the last.
        while let ext = [".gcode", ".3mf", ".gco"].first(where: { stem.lowercased().hasSuffix($0) }) {
            stem = String(stem.dropLast(ext.count))
        }
        if stem.count < 2 { return nil }
        if matches(patterns.hexName, stem) || matches(patterns.numberName, stem) { return nil }
        return stem
    }

    /// Built once: every row of every pass reads the job label. NSRegularExpression is immutable and safe to
    /// share between threads; older SDKs don't mark it Sendable, hence the wrapper.
    private struct Patterns: @unchecked Sendable {
        let hexName = try! NSRegularExpression(pattern: "^[0-9a-fA-F]{8,}$")
        let numberName = try! NSRegularExpression(pattern: "^\\d{6,}$")
        let processSuffix = try! NSRegularExpression(pattern: #"\s+0?\.\d+\s*mm\b.*"#, options: [.caseInsensitive])
    }

    private static let patterns = Patterns()

    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Cuts a slicer suffix like " 0.16mm layer, 2 walls, 10% infill". Only layer heights (under 1 mm)
    /// count, so a size in the name, like "Spacer 20mm", stays.
    static func stripProcessSuffix(_ name: String) -> String {
        let range = NSRange(name.startIndex..., in: name)
        return patterns.processSuffix.stringByReplacingMatches(in: name, range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespaces)
    }

    static func jobIdentity(_ printObj: [String: Any]) -> String? {
        let task = stringify(printObj["task_id"])
        if !task.isEmpty { return task }
        let sub = stringify(printObj["subtask_id"])
        return sub.isEmpty ? nil : sub
    }

    /// "plate_3": the sliced plate inside a project (`Metadata/plate_3.gcode`, what cloud prints send). It names
    /// the plate, not the print; the slicer's task name (`subtask_name`) does that.
    static func isPlateFile(_ stem: String) -> Bool {
        let low = stem.lowercased()
        guard low.hasPrefix("plate_") else { return false }
        let number = low.dropFirst("plate_".count)
        return !number.isEmpty && number.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// The file's name, else the task name, else a plate's file name.
    static func jobLabel(_ printObj: [String: Any]) -> String? {
        var label: String
        let stem = humanGcodeStem(printObj["gcode_file"])
        if let stem, !isPlateFile(stem) {
            label = stem
        } else if let raw = BambuJSON.stringValue(printObj["subtask_name"])?
            .trimmingCharacters(in: .whitespaces), !raw.isEmpty
        {
            let stripped = stripProcessSuffix(raw)
            label = stripped.isEmpty ? raw : stripped
        } else if let stem {
            label = stem
        } else {
            return nil
        }
        if label.count > 40 {
            label = String(label.prefix(37)) + "..."
        }
        return label.isEmpty ? nil : label
    }

    /// Remaining filament percent. Values below 0 mean no sensor and become nil.
    static func remainPercent(_ raw: Any?) -> Int? {
        guard let r = BambuJSON.intValue(raw), r >= 0 else { return nil }
        return min(100, r)
    }

    static func activeFilament(_ printObj: [String: Any]) -> (type: String?, remain: Int?, tray: Int?, color: String?) {
        let ams = BambuJSON.dict(printObj["ams"]) ?? [:]
        var now = BambuJSON.intValue(ams["tray_now"])
        if now == nil { now = BambuJSON.intValue(ams["tray_tar"]) }
        guard let now, now != 255 else { return (nil, nil, nil, nil) }
        var tray: [String: Any]?
        if now == 254 {
            tray = BambuJSON.dict(printObj["vt_tray"])
        } else {
            tray = findAMSTray(ams, idx: now)
        }
        guard let tray else { return (nil, nil, nil, nil) }
        return (filamentName(tray), remainPercent(tray["remain"]), now, trayColorHex(tray))
    }

    /// Returns Left or Right for the nozzle that is down. Nil on a single-nozzle printer.
    static func activeNozzle(_ printObj: [String: Any]) -> String? {
        switch extruders(printObj)?.active {
        case 0: return "Right"
        case 1: return "Left"
        default: return nil
        }
    }

    /// Dual-nozzle printers: the nozzle that is down (`device.extruder.state` bits 4 to 7, bits 0 to 3
    /// count the nozzles) and each nozzle's `device.extruder.info` entry. Nil with one nozzle.
    private static func extruders(_ printObj: [String: Any]) -> (active: Int, info: [[String: Any]])? {
        let device = BambuJSON.dict(printObj["device"]) ?? [:]
        let extruder = BambuJSON.dict(device["extruder"]) ?? [:]
        guard let packed = BambuJSON.intValue(extruder["state"]) else { return nil }
        let info = (BambuJSON.array(extruder["info"]) ?? []).compactMap(BambuJSON.dict)
        guard packed & 0xF >= 2 || info.count >= 2 else { return nil }
        return ((packed >> 4) & 0xF, info)
    }

    /// Newer printers pack a heater as `target << 16 | current` in whole °C (Bambu Studio, DevUtil.cpp).
    static func packedTemp(_ raw: Any?) -> Temp? {
        guard let v = BambuJSON.intValue(raw), v >= 0 else { return nil }
        return Temp(current: v & 0xFFFF, target: (v >> 16) & 0xFFFF)
    }

    /// Top-level fields are numbers, often 1/32 °C steps on A1 and P1; cut to whole degrees like Bambu Studio.
    private static func temp(_ current: Any?, _ target: Any?) -> Temp? {
        guard let current = BambuJSON.intValue(current) else { return nil }
        return Temp(current: current, target: max(0, BambuJSON.intValue(target) ?? 0))
    }

    /// The nozzle in use. Dual-nozzle printers report each nozzle under `device.extruder.info`, matched by
    /// `id`; their top-level `nozzle_temper` follows either nozzle, so Bambu Studio ignores it there.
    static func nozzleTemp(_ printObj: [String: Any]) -> Temp? {
        if let dual = extruders(printObj) {
            return dual.info.first { BambuJSON.intValue($0["id"]) == dual.active }.flatMap { packedTemp($0["temp"]) }
        }
        return temp(printObj["nozzle_temper"], printObj["nozzle_target_temper"])
    }

    static func bedTemp(_ printObj: [String: Any]) -> Temp? {
        let device = BambuJSON.dict(printObj["device"]) ?? [:]
        let info = BambuJSON.dict(BambuJSON.dict(device["bed"])?["info"])
        return packedTemp(info?["temp"]) ?? packedTemp(device["bed_temp"])
            ?? temp(printObj["bed_temper"], printObj["bed_target_temper"])
    }

    /// `device.ctc` on newer firmware. Printers without a chamber sensor send a placeholder 5 with no target.
    static func chamberTemp(_ printObj: [String: Any]) -> Temp? {
        let device = BambuJSON.dict(printObj["device"]) ?? [:]
        let info = BambuJSON.dict(BambuJSON.dict(device["ctc"])?["info"])
        return packedTemp(info?["temp"]) ?? temp(printObj["chamber_temper"], printObj["ctt"])
    }

    /// MQTT `tray_color` or first `cols` entry, as RRGGBBAA. Nil if missing or fully transparent.
    static func trayColorHex(_ tray: [String: Any]) -> String? {
        if let hex = normalizeFilamentColor(trayString(tray, "tray_color")) { return hex }
        if let cols = BambuJSON.array(tray["cols"]) {
            for item in cols {
                if let hex = normalizeFilamentColor(BambuJSON.stringValue(item)) { return hex }
            }
        }
        return nil
    }

    static func normalizeFilamentColor(_ raw: String?) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        s = s.uppercased()
        guard s.count == 6 || s.count == 8, s.allSatisfy(\.isHexDigit) else { return nil }
        if s.count == 6 { s += "FF" }
        if s.hasSuffix("00") { return nil }
        return s
    }

    /// Product name when the printer sends one; otherwise `tray_type` (`PLA`).
    /// RFID official spools often leave `tray_sub_brands` empty and put the SKU in `tray_info_idx`.
    static func filamentName(_ tray: [String: Any]) -> String? {
        let type = trayString(tray, "tray_type") ?? trayString(tray, "type")
        let sub = trayString(tray, "tray_sub_brands")
        if let sub, sub != type { return dropBambuPrefix(sub) }
        if let idx = trayString(tray, "tray_info_idx"), let name = filamentByIdx[idx] {
            return name
        }
        if let sub { return dropBambuPrefix(sub) }
        return type
    }

    private static func trayString(_ tray: [String: Any], _ key: String) -> String? {
        guard let s = BambuJSON.stringValue(tray[key])?.trimmingCharacters(in: .whitespaces),
              !s.isEmpty else { return nil }
        return s
    }

    private static func dropBambuPrefix(_ name: String) -> String {
        let prefix = "Bambu "
        guard name.hasPrefix(prefix) else { return name }
        let rest = String(name.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? name : rest
    }

    // ponytail: static SKU table; add a row when a new Bambu id shows up as generic PLA.
    private static let filamentByIdx: [String: String] = [
        "GFA00": "PLA Basic",
        "GFA01": "PLA Matte",
        "GFA02": "PLA Metal",
        "GFA03": "PLA Impact",
        "GFA05": "PLA Silk",
        "GFA06": "PLA Silk+",
        "GFA07": "PLA Marble",
        "GFA08": "PLA Sparkle",
        "GFA09": "PLA Tough",
        "GFA10": "PLA Tough+",
        "GFA11": "PLA Aero",
        "GFA12": "PLA Glow",
        "GFA13": "PLA Dynamic",
        "GFA15": "PLA Galaxy",
        "GFA16": "PLA Wood",
        "GFA17": "PLA Translucent",
        "GFA18": "PLA Lite",
        "GFA19": "PLA Pure",
        "GFA50": "PLA-CF",
        "GFB00": "ABS",
        "GFB01": "ASA",
        "GFB02": "ASA-Aero",
        "GFB50": "ABS-GF",
        "GFB51": "ASA-CF",
        "GFB60": "PolyLite ABS",
        "GFB61": "PolyLite ASA",
        "GFB98": "Generic ASA",
        "GFB99": "Generic ABS",
        "GFC00": "PC",
        "GFC01": "PC FR",
        "GFC99": "Generic PC",
        "GFG00": "PETG Basic",
        "GFG01": "PETG Translucent",
        "GFG02": "PETG HF",
        "GFG50": "PETG-CF",
        "GFG60": "PolyLite PETG",
        "GFG96": "Generic PETG HF",
        "GFG97": "Generic PCTG",
        "GFG98": "Generic PETG-CF",
        "GFG99": "Generic PETG",
        "GFL00": "PolyLite PLA",
        "GFL01": "PolyTerra PLA",
        "GFL03": "eSUN PLA+",
        "GFL04": "Overture PLA",
        "GFL05": "Overture Matte PLA",
        "GFL06": "Fiberon PETG-ESD",
        "GFL50": "Fiberon PA6-CF",
        "GFL51": "Fiberon PA6-GF",
        "GFL52": "Fiberon PA12-CF",
        "GFL53": "Fiberon PA612-CF",
        "GFL54": "Fiberon PET-CF",
        "GFL55": "Fiberon PETG-rCF",
        "GFL95": "Generic PLA High Speed",
        "GFL96": "Generic PLA Silk",
        "GFL98": "Generic PLA-CF",
        "GFL99": "Generic PLA",
        "GFN03": "PA-CF",
        "GFN04": "PAHT-CF",
        "GFN05": "PA6-CF",
        "GFN06": "PPA-CF",
        "GFN08": "PA6-GF",
        "GFN96": "Generic PPA-GF",
        "GFN97": "Generic PPA-CF",
        "GFN98": "Generic PA-CF",
        "GFN99": "Generic PA",
        "GFP95": "Generic PP-GF",
        "GFP96": "Generic PP-CF",
        "GFP97": "Generic PP",
        "GFP98": "Generic PE-CF",
        "GFP99": "Generic PE",
        "GFR98": "Generic PHA",
        "GFR99": "Generic EVA",
        "GFS00": "Support W",
        "GFS01": "Support G",
        "GFS02": "Support for PLA",
        "GFS03": "Support for PA/PET",
        "GFS04": "PVA",
        "GFS05": "Support for PLA/PETG",
        "GFS06": "Support for ABS",
        "GFS97": "Generic BVOH",
        "GFS98": "Generic HIPS",
        "GFS99": "Generic PVA",
        "GFT01": "PET-CF",
        "GFT02": "PPS-CF",
        "GFT97": "Generic PPS",
        "GFT98": "Generic PPS-CF",
        "GFU00": "TPU 95A HF",
        "GFU01": "TPU 95A",
        "GFU02": "TPU for AMS",
        "GFU98": "Generic TPU for AMS",
        "GFU99": "Generic TPU",
    ]

    private static func findAMSTray(_ ams: [String: Any], idx: Int) -> [String: Any]? {
        guard let units = BambuJSON.array(ams["ams"]) else { return nil }
        // tray_now is global (AMS1 = 0–3, AMS2 = 4–7). Each unit's tray ids are 0–3.
        if let hit = matchAMSTray(units, unitId: idx / 4, trayId: idx % 4) {
            return hit
        }
        return matchAMSTray(units, unitId: nil, trayId: idx)
    }

    private static func matchAMSTray(_ units: [Any], unitId: Int?, trayId: Int) -> [String: Any]? {
        for (i, unit) in units.enumerated() {
            guard let unit = BambuJSON.dict(unit), let trays = BambuJSON.array(unit["tray"]) else {
                continue
            }
            if let unitId {
                let uid = BambuJSON.intValue(unit["id"]) ?? i
                if uid != unitId { continue }
            }
            for tray in trays {
                guard let tray = BambuJSON.dict(tray) else { continue }
                if BambuJSON.intValue(tray["id"]) == trayId { return tray }
            }
        }
        return nil
    }

    static func etaHM(
        state: PrintState,
        remainingS: Int?,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> String? {
        guard state.isTimed, let remainingS, remainingS > 0 else { return nil }
        let t = now.addingTimeInterval(TimeInterval(remainingS))
        return GlanceContent.dayTime(t, now: now, calendar: calendar, locale: locale)
    }

    static func row(
        id: String,
        name: String,
        printObj: [String: Any],
        online: Bool,
        lastReportAt: Date? = nil,
        now: Date = Date()
    ) -> Printer {
        let raw = (BambuJSON.stringValue(printObj["gcode_state"]) ?? "").uppercased()
        let state: String
        if !online {
            state = "OFFLINE"
        } else if raw.isEmpty {
            state = "OFFLINE"
        } else if isStartSequence(raw: raw, printObj: printObj) {
            state = "PREPARE"
        } else {
            state = raw
        }
        var percent = BambuJSON.intValue(printObj["mc_percent"])
        if let p = percent { percent = min(100, max(0, p)) }
        var remainingS: Int?
        // JSON booleans also bridge to Int. Neither they nor a negative sentinel
        // are a countdown. Keep a genuine zero for the learned unloading time.
        if let rawMinutes = printObj["mc_remaining_time"],
           CFGetTypeID(rawMinutes as CFTypeRef) != CFBooleanGetTypeID(),
           let minutes = BambuJSON.intValue(rawMinutes), minutes >= 0 {
            remainingS = min(minutes, 43_200) * 60
        }
        var layer: Int?
        var layerTotal: Int?
        if printObj["layer_num"] != nil { layer = BambuJSON.intValue(printObj["layer_num"]) }
        if printObj["total_layer_num"] != nil {
            layerTotal = BambuJSON.intValue(printObj["total_layer_num"])
        }
        let fil = activeFilament(printObj)
        let slots = trays(printObj)
        var row = Printer(
            id: id,
            name: name,
            state: state,
            percent: percent,
            remainingS: remainingS,
            job: jobLabel(printObj),
            layer: layer,
            layerTotal: layerTotal,
            eta: etaHM(state: PrintState(state), remainingS: remainingS, now: now),
            filament: fil.type,
            filamentRemain: fil.remain,
            filamentColor: fil.color,
            nozzle: activeNozzle(printObj),
            filamentSlot: fil.tray.flatMap { now in slots.first { $0.id == "\(now)" }?.label },
            jobId: jobIdentity(printObj),
            stage: stageLabel(state: PrintState(state), printObj: printObj),
            trays: slots,
            humidity: amsHumidity(printObj),
            amsUnits: { let u = amsUnits(printObj); return u.isEmpty ? nil : u }(),
            hmsCode: hmsCodes(printObj).first,
            printError: printErrorCode(printObj["print_error"])
        )
        if !online, let lastReportAt {
            row.lastSeen = lastReportAt
            row.lastState = raw.isEmpty ? nil : raw
        }
        if PrintState(state) == .starting {
            row.nozzleTemp = nozzleTemp(printObj)
            row.bedTemp = bedTemp(printObj)
            row.chamberTemp = chamberTemp(printObj)
        }
        return row
    }

    /// Printers heat, level and calibrate under RUNNING with the layer still 0 and `stg_cur` naming
    /// the stage (0 is printing). PREPARE itself only covers getting the file (Bambu Studio's
    /// StatusPanel). Both are Starting here. A stage after layer 0, like a filament change, is printing.
    static func isStartSequence(raw: String, printObj: [String: Any]) -> Bool {
        guard raw == "RUNNING", let stage = BambuJSON.intValue(printObj["stg_cur"]), stage != 0 else { return false }
        return (BambuJSON.intValue(printObj["layer_num"]) ?? 0) == 0
    }

    static func stageLabel(state: PrintState, printObj: [String: Any]) -> String? {
        guard state == .starting else { return nil }
        guard let stg = BambuJSON.intValue(printObj["stg_cur"]) else { return "Starting" }
        switch stg {
        case 2, 7, 15, 49, 54, 63: return "Heating"
        case 1, 9, 40, 47, 48, 57: return "Leveling"
        case 4, 24, 77: return "Loading filament"
        case 22: return "Unloading filament"
        case 3, 8, 12, 18, 19, 25, 37, 39, 51: return "Calibrating"
        case 14: return "Cleaning nozzle"
        case 13: return "Homing"
        default: return "Starting"
        }
    }

    /// Bambu Studio's names (GUI_App.cpp, transition_tridid): unit 0 is A, unit 1 is B;
    /// AMS HT units start at id 128 and are HT-A, HT-B.
    static func unitLabel(_ uid: Int) -> String {
        uid >= 128 ? "HT-\(letter(uid - 128))" : letter(uid)
    }

    private static func letter(_ i: Int) -> String {
        guard (0..<26).contains(i), let u = UnicodeScalar(65 + i) else { return "\(i)" }
        return String(Character(u))
    }

    static func trays(_ printObj: [String: Any]) -> [AMSTray] {
        var out: [AMSTray] = []
        let ams = BambuJSON.dict(printObj["ams"]) ?? [:]
        for (ui, unitAny) in (BambuJSON.array(ams["ams"]) ?? []).enumerated() {
            guard let unit = BambuJSON.dict(unitAny),
                  let trays = BambuJSON.array(unit["tray"]) else { continue }
            let uid = BambuJSON.intValue(unit["id"]) ?? ui
            let unitName = unitLabel(uid)
            for trayAny in trays {
                guard let tray = BambuJSON.dict(trayAny), var t = loadedTray(tray) else { continue }
                let tid = BambuJSON.intValue(tray["id"]) ?? 0
                // An HT unit has one slot and goes by the unit's name.
                let ht = uid >= 128
                t.id = ht ? "\(uid)" : "\(uid &* 4 &+ tid)"
                t.label = ht ? unitName : "\(unitName)\(tid &+ 1)"
                t.unit = unitName
                out.append(t)
            }
        }
        // Dual-nozzle printers send `vir_slot` (255 right, 254 left); others send `vt_tray` (DeviceManager.cpp).
        var externals = (BambuJSON.array(printObj["vir_slot"]) ?? []).compactMap(BambuJSON.dict)
        if externals.isEmpty, let vt = BambuJSON.dict(printObj["vt_tray"]) {
            externals = [vt]
        }
        for tray in externals {
            guard var t = externalTray(tray) else { continue }
            let id = BambuJSON.intValue(tray["id"]) ?? 254
            t.id = "\(id)"
            switch (externals.count, id) {
            case (2..., 254): t.label = "External L"
            case (2..., 255): t.label = "External R"
            default: t.label = "External"
            }
            out.append(t)
        }
        return out
    }

    /// Nil for an empty slot.
    private static func loadedTray(_ tray: [String: Any]) -> AMSTray? {
        let name = filamentName(tray)
        let remain = remainPercent(tray["remain"])
        let color = trayColorHex(tray)
        if name == nil, remain == nil, color == nil { return nil }
        var t = AMSTray(id: "", name: name, remain: remain, color: color)
        t.weight = BambuJSON.intValue(tray["tray_weight"]).flatMap { $0 > 0 ? $0 : nil }
        t.code = trayString(tray, "tray_id_name")
        t.spool = spoolSerial(tray["tray_uuid"])
        return t
    }

    /// Nil for an empty holder: no filament and no color. The printer can't measure an external spool, so it has
    /// no percent. Dual-nozzle printers send 0 for an empty holder, which read as a spool at 0%.
    private static func externalTray(_ tray: [String: Any]) -> AMSTray? {
        guard var t = loadedTray(tray), t.name != nil || t.color != nil else { return nil }
        t.remain = nil
        return t
    }

    /// `tray_uuid` in capitals: hex digits, not all zeros. Nil for a spool without a tag.
    static func spoolSerial(_ raw: Any?) -> String? {
        guard let s = BambuJSON.stringValue(raw)?.trimmingCharacters(in: .whitespaces).uppercased(), s.count >= 8,
              s.allSatisfy(\.isHexDigit), s.contains(where: { $0 != "0" }) else { return nil }
        return s
    }

    /// Bambu Studio shows a percent only for AMS 2 Pro and AMS HT (`info` type 3 and 4, DevFilaSystem.h).
    static func amsUnits(_ printObj: [String: Any]) -> [AMSUnit] {
        let ams = BambuJSON.dict(printObj["ams"]) ?? [:]
        return (BambuJSON.array(ams["ams"]) ?? []).enumerated().compactMap { ui, unitAny in
            guard let unit = BambuJSON.dict(unitAny) else { return nil }
            let uid = BambuJSON.intValue(unit["id"]) ?? ui
            let type = BambuJSON.stringValue(unit["info"]).flatMap { Int($0, radix: 16) }.map { $0 & 0xF }
                ?? (uid >= 128 ? 4 : 1)
            let level = BambuJSON.intValue(unit["humidity"]).flatMap { (1...5).contains($0) ? $0 : nil }
            let raw = BambuJSON.intValue(unit["humidity_raw"]).flatMap { (1...100).contains($0) ? $0 : nil }
            return AMSUnit(
                id: unitLabel(uid),
                humidityLevel: level,
                humidityPercent: [3, 4].contains(type) ? raw : nil
            )
        }
    }

    static func amsHumidity(_ printObj: [String: Any]) -> Int? {
        let ams = BambuJSON.dict(printObj["ams"]) ?? [:]
        guard let units = BambuJSON.array(ams["ams"]) else { return nil }
        for unitAny in units {
            guard let unit = BambuJSON.dict(unitAny),
                  let h = BambuJSON.intValue(unit["humidity"]),
                  (1...5).contains(h) else { continue }
            return h
        }
        return nil
    }

    /// Bambu Studio formats `print_error` as `%08X` with a dash after four digits (DeviceManager.cpp, get_error_code_str).
    static func printErrorCode(_ raw: Any?) -> String? {
        guard let n = BambuJSON.intValue(raw), n > 0 else { return nil }
        var hex = String(format: "%08X", UInt32(truncatingIfNeeded: n))
        hex.insert("-", at: hex.index(hex.startIndex, offsetBy: 4))
        return hex
    }

    /// Every HMS message in the report, in the printer's order, as AAAA-BBBB-CCCC-DDDD. Zero entries are skipped.
    static func hmsCodes(_ printObj: [String: Any]) -> [String] {
        (BambuJSON.array(printObj["hms"]) ?? []).compactMap { item in
            guard let d = BambuJSON.dict(item) else { return nil }
            let attrN = BambuJSON.intValue(d["attr"]) ?? 0
            let codeN = BambuJSON.intValue(d["code"]) ?? 0
            if attrN == 0, codeN == 0 { return nil }
            let attr = UInt32(truncatingIfNeeded: attrN)
            let code = UInt32(truncatingIfNeeded: codeN)
            return String(format: "%04X-%04X-%04X-%04X", attr >> 16, attr & 0xFFFF, code >> 16, code & 0xFFFF)
        }
    }

    /// An HMS message the printer showed this long before a pause or failure was there already, so it doesn't explain it.
    static let standingAfter: TimeInterval = 60

    /// The HMS code that explains a pause or failure: the first one that wasn't already showing `standingAfter` before
    /// the stop. A printer can list the message a report or two before it pauses, so one first seen in that last minute
    /// still counts. `firstSeen` holds when each code was first seen while the printer wasn't paused or failed.
    static func stopHMSCode(_ codes: [String], firstSeen: [String: Date], stoppedAt: Date) -> String? {
        codes.first { code in
            guard let seen = firstSeen[code] else { return true }
            return stoppedAt.timeIntervalSince(seen) < standingAfter
        }
    }
}

final class BambuSnapshot {
    let printerID: String
    var name: String
    private(set) var printObj: [String: Any] = [:]
    private(set) var lastReportAt: Date?
    /// A status can be older than the last packet. Keep the receipt time across a gap,
    /// but require another gcode_state before a delta can speak for the printer again.
    private(set) var stateReportedAt: Date?
    private(set) var hasState = false
    /// Online while `now` is before this. Nil until the first report.
    /// `.distantFuture` means frozen online while the Mac sleeps.
    private var trustedUntil: Date?
    /// When each HMS code in the report was first seen while the printer wasn't paused or failed. Nil until this snapshot
    /// hears the printer in another state, so a printer first seen paused or failed shows every code.
    private var hmsSeen: [String: Date]?
    /// When the printer paused or failed, if this snapshot heard it in another state first.
    private var stoppedAt: Date?

    init(printerID: String, name: String) {
        self.printerID = printerID
        self.name = name
    }

    func ingest(_ payload: [String: Any], now: Date = Date()) {
        guard let incoming = BambuJSON.dict(payload["print"]), !incoming.isEmpty else { return }
        // A command acknowledgement is not part of the status stream.
        guard incoming["command"] == nil || incoming["command"] as? String == "push_status" else { return }
        if let raw = incoming["gcode_state"] {
            let state = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            hasState = !state.isEmpty && PrintState(state) != .offline
            if hasState { stateReportedAt = now }
        } else if !hasCurrentState(now: now) || BambuPrint.needsNewState(printObj, incoming) {
            hasState = false
        } else if BambuPrint.isStatusDelta(incoming) {
            stateReportedAt = now
        }
        BambuPrint.merge(&printObj, incoming: incoming)
        lastReportAt = now
        trustedUntil = now + BambuPrint.staleAfter
        noteHMS(now: now)
    }

    /// Keeps when each HMS message first showed while the printer wasn't paused or failed, so one that was already there
    /// doesn't explain a later pause or failure, even one early in a print. `hms` arrives as the whole list and replaces
    /// the last one, so codes that left it are dropped. A code that came with a stop isn't noted during it, so it counts
    /// as new from the next report after it. The snapshot outlives a reconnect, and so does this.
    private func noteHMS(now: Date) {
        switch PrintState(BambuJSON.stringValue(printObj["gcode_state"]) ?? "") {
        case .paused, .failed:
            if hmsSeen != nil, stoppedAt == nil { stoppedAt = now }
        default:
            // ponytail: a code that cleared and came back while the link was down keeps its old time. Drop `hmsSeen`
            // when a link stays down for minutes if that ever hides the real reason for a stop.
            let seen = hmsSeen ?? [:]
            hmsSeen = Dictionary(BambuPrint.hmsCodes(printObj).map { ($0, seen[$0] ?? now) }) { first, _ in first }
            stoppedAt = nil
        }
    }

    /// Stays online for `offlineGrace` unless a report arrives first. Also ends a sleep freeze.
    func connectionLost(now: Date = Date()) {
        hasState = false
        guard let trustedUntil else { return }
        self.trustedUntil = min(trustedUntil, now + BambuPrint.offlineGrace)
    }

    func willSleep(now: Date = Date()) {
        hasState = false
        if isOnline(now: now) { trustedUntil = .distantFuture }
    }

    func didWake(now: Date = Date()) {
        hasState = false
        if trustedUntil == .distantFuture { trustedUntil = now + BambuPrint.offlineGrace }
    }

    var hasReport: Bool { trustedUntil != nil }

    func hasCurrentState(now: Date) -> Bool {
        guard hasState, let stateReportedAt, isOnline(now: now) else { return false }
        return (0 ..< BambuPrint.staleAfter).contains(now.timeIntervalSince(stateReportedAt))
    }

    func isOnline(now: Date = Date()) -> Bool {
        guard let trustedUntil else { return false }
        return now < trustedUntil
    }

    /// The row. Once the printer was heard in a state other than paused or failed, a paused or failed row's HMS code
    /// skips the messages that were already showing (`BambuPrint.stopHMSCode`), so the card, notices, History, and
    /// `printers.json` don't blame one.
    func printer(now: Date = Date()) -> Printer {
        var row = BambuPrint.row(
            id: printerID,
            name: name.isEmpty ? "Printer" : name,
            printObj: printObj,
            online: isOnline(now: now),
            lastReportAt: lastReportAt,
            now: now
        )
        if let hmsSeen, let stoppedAt {
            row.hmsCode = BambuPrint.stopHMSCode(BambuPrint.hmsCodes(printObj), firstSeen: hmsSeen, stoppedAt: stoppedAt)
        }
        return row
    }

    /// One row per complete saved printer, in saved order. A row in `cached` is used as it is.
    static func fleetDoc(
        printers: [PrinterSettings],
        snapshots: [String: BambuSnapshot],
        focusId: String?,
        now: Date = Date(),
        reusing cached: [String: Printer] = [:]
    ) -> PrintDoc {
        let rows: [Printer] = printers.map { p in
            if let row = cached[p.serial] {
                return row
            }
            if let snap = snapshots[p.serial] {
                return snap.printer(now: now)
            }
            return Printer(
                id: p.serial,
                name: p.displayName,
                state: "OFFLINE",
                percent: nil,
                remainingS: nil,
                job: nil,
                layer: nil,
                layerTotal: nil,
                eta: nil,
                filament: nil,
                filamentRemain: nil
            )
        }
        return PrintDoc(v: 1, updatedAt: nil, focusId: focusId, printers: rows)
    }
}

/// `pushall`, the only message PrintGlance ever sends a printer (read-only, README). It asks for a full report and
/// changes nothing. Printers answer with everything, then send only what changes.
enum Pushall {
    static let payload = Data(#"{"pushing":{"command":"pushall","sequence_id":"0"}}"#.utf8)

    static func topic(serial: String) -> String {
        "device/\(serial)/request"
    }

    /// Seconds from each ask to the next while the printer hasn't sent its state: the first ask is at CONNACK.
    static let retryGaps: [TimeInterval] = [10, 30, 60, 120]
    /// After `retryGaps`, at most this often. Bambu advises against frequent `pushall` on P1 and A1 printers.
    static let retryEvery: TimeInterval = 300

    /// Whether to ask again now. A1 and P1 printers send their state only in a full report, then only what changes,
    /// so an idle printer that missed the first ask would never send it. `asks` counts this session's asks, and
    /// `lastAskAt` is nil without a CONNACK in this session. A printer that has sent its state is never asked again.
    static func asksAgain(hasState: Bool, asks: Int, lastAskAt: Date?, now: Date) -> Bool {
        guard !hasState, asks > 0, let lastAskAt else { return false }
        let gap = asks <= retryGaps.count ? retryGaps[asks - 1] : retryEvery
        return now.timeIntervalSince(lastAskAt) >= gap
    }

    /// Whether the row says the printer took the connection but sent no state (`Printer.awaitingState`): only once it
    /// has been asked again (`asks` above 1, 10 to 15 s after CONNACK). Every connect and wake passes through CONNACK
    /// without a state for a moment, and a healthy printer must look as it always did then.
    static func awaitingState(handshake: Bool, hasState: Bool, asks: Int) -> Bool {
        handshake && !hasState && asks > 1
    }
}
