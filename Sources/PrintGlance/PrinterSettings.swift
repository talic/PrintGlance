import Foundation
import Security

/// Reads a 1.1.7 Keychain item so the first launch can put the code on the printer row.
enum AccessCodeStore {
    static let service = "local.PrintGlance.accessCode"

    static func get(_ serial: String, service: String = service) -> String? {
        guard !serial.isEmpty else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: serial,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ serial: String, _ code: String, service: String = service) {
        guard !serial.isEmpty else { return }
        delete(serial, service: service)
        guard !code.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: serial,
            kSecValueData as String: Data(code.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func delete(_ serial: String, service: String = service) {
        guard !serial.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: serial,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

struct PrinterSettings: Equatable {
    var ip: String
    var serial: String
    var accessCode: String
    var name: String

    var isComplete: Bool {
        !ip.isEmpty && !serial.isEmpty && !accessCode.isEmpty
    }

    var displayName: String {
        name.isEmpty ? "Printer" : name
    }

    static let empty = PrinterSettings(ip: "", serial: "", accessCode: "", name: "")

    /// Bambu serials are upper case, and MQTT topics are case-sensitive, so a serial typed in lower case would
    /// subscribe to a topic the printer never sends on. Serials are saved, compared, and dialed in this form.
    static func normalizedSerial(_ serial: String) -> String {
        serial.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    var trimmed: PrinterSettings {
        PrinterSettings(
            ip: ip.trimmingCharacters(in: .whitespacesAndNewlines),
            serial: Self.normalizedSerial(serial),
            accessCode: accessCode.trimmingCharacters(in: .whitespacesAndNewlines),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// The soft hint under an access code field, on the Mac and the iPhone. Nil while the field is empty or
    /// the trimmed code has 8 characters.
    static func codeHint(_ code: String) -> String? {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        return code.isEmpty || code.count == 8 ? nil : "Access codes are usually 8 characters."
    }
}

struct SavedPrinters: Equatable {
    var printers: [PrinterSettings]
    var focusId: String?

    /// ponytail: cap 4; a farm dashboard is the upgrade if anyone outgrows a handful.
    static let maxCount = 4
    static let empty = SavedPrinters(printers: [], focusId: nil)

    static let printersKey = "printers"
    static let focusKey = "printerFocusId"
    static let legacyIP = "printerIP"
    static let legacySerial = "printerSerial"
    static let legacyCode = "printerAccessCode"
    static let legacyName = "printerName"

    var isComplete: Bool {
        printers.contains { $0.isComplete }
    }

    var canAdd: Bool {
        printers.count < Self.maxCount
    }

    /// Tests use a private service for the 1.1.7 migration so they never read or delete a user's item.
    static func load(from d: UserDefaults = .standard, keychainService: String = AccessCodeStore.service) -> SavedPrinters {
        if d.object(forKey: printersKey) != nil {
            return decode(from: d).hydratingCodes(from: d, service: keychainService)
        }
        let legacy = PrinterSettings(
            ip: d.string(forKey: legacyIP) ?? "",
            serial: d.string(forKey: legacySerial) ?? "",
            accessCode: d.string(forKey: legacyCode) ?? "",
            name: d.string(forKey: legacyName) ?? ""
        ).trimmed
        let hasLegacy = !legacy.ip.isEmpty
            || !legacy.serial.isEmpty
            || !legacy.accessCode.isEmpty
            || !legacy.name.isEmpty
        let saved = SavedPrinters(printers: hasLegacy ? [legacy] : [], focusId: nil)
        if hasLegacy {
            saved.save(to: d)
        }
        return saved.hydratingCodes(from: d, service: keychainService)
    }

    func save(to d: UserDefaults = .standard) {
        let arr: [[String: String]] = printers.map { p in
            [
                "ip": p.ip,
                "serial": p.serial,
                "name": p.name,
                "accessCode": p.accessCode,
            ]
        }
        d.set(arr, forKey: Self.printersKey)
        d.set(focusId, forKey: Self.focusKey)
        if d === UserDefaults.standard {
            d.removeObject(forKey: Self.legacyCode)
        }
    }

    func adding(_ printer: PrinterSettings) -> SavedPrinters {
        let next = printer.trimmed
        var printers = self.printers
        if let i = printers.firstIndex(where: { $0.serial == next.serial }) {
            printers[i] = next
        } else if printers.count < Self.maxCount {
            printers.append(next)
        }
        return SavedPrinters(printers: printers, focusId: focusId)
    }

    func replacing(_ printer: PrinterSettings, serial: String) -> SavedPrinters {
        let next = printer.trimmed
        var printers = self.printers
        guard let i = printers.firstIndex(where: { $0.serial == serial }) else {
            return adding(next)
        }
        printers[i] = next
        // Never two rows with one serial: drop any other row that already had the new serial.
        printers = printers.enumerated()
            .filter { $0.offset == i || $0.element.serial != next.serial }
            .map(\.element)
        let focus = focusId == serial ? next.serial : focusId
        return SavedPrinters(printers: printers, focusId: focus)
    }

    func removing(serial: String) -> SavedPrinters {
        SavedPrinters(
            printers: printers.filter { $0.serial != serial },
            focusId: focusId == serial ? nil : focusId
        )
    }

    func focusing(_ id: String) -> SavedPrinters {
        SavedPrinters(printers: printers, focusId: id)
    }

    /// Returns a copy with only this serial's IP replaced, or nil if that serial is absent or the IP is unchanged.
    func changingIP(serial: String, to ip: String) -> SavedPrinters? {
        let ip = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = PrinterSettings.normalizedSerial(serial)
        guard !key.isEmpty, !ip.isEmpty else { return nil }
        guard let i = printers.firstIndex(where: { $0.serial == key }) else { return nil }
        guard printers[i].ip != ip else { return nil }
        var copy = printers
        copy[i].ip = ip
        return SavedPrinters(printers: copy, focusId: focusId)
    }

    private static func decode(from d: UserDefaults) -> SavedPrinters {
        let raw = d.array(forKey: printersKey) ?? []
        let printers: [PrinterSettings] = raw.compactMap { item in
            guard let dict = item as? [String: Any] else { return nil }
            return PrinterSettings(
                ip: dict["ip"] as? String ?? "",
                serial: dict["serial"] as? String ?? "",
                accessCode: dict["accessCode"] as? String ?? "",
                name: dict["name"] as? String ?? ""
            )
        }
        return SavedPrinters(printers: printers, focusId: d.string(forKey: focusKey))
    }

    /// 1.1.7 stored the MQTT password in Keychain. Copy it back onto the row
    /// once, then delete the Keychain item so ad-hoc zips stop prompting. The item is named by the serial as
    /// it was saved; the loaded list has serials in `normalizedSerial` form.
    private func hydratingCodes(from d: UserDefaults, service: String) -> SavedPrinters {
        var dirty = false
        let printers = self.printers.map { p -> PrinterSettings in
            var p = p
            if p.accessCode.isEmpty, let code = AccessCodeStore.get(p.serial, service: service), !code.isEmpty {
                p.accessCode = code
                AccessCodeStore.delete(p.serial, service: service)
                dirty = true
            }
            p.serial = PrinterSettings.normalizedSerial(p.serial)
            return p
        }
        let next = SavedPrinters(printers: printers, focusId: focusId.map(PrinterSettings.normalizedSerial))
        if dirty {
            next.save(to: d)
        }
        return next
    }
}
