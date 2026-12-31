import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct GlanceView: View {
    @ObservedObject var model: GlanceModel
    /// In `CardWindow`, not the menu bar panel. A window becomes key each time it's clicked, so there the card
    /// resets when the window opens (`CardWindow` makes a new view each time), not each time it becomes key.
    var inWindow = false
    @State private var showHistory = false
    /// The printer clicked in the list, for this visit only. Each open starts on the menu bar's printer,
    /// or on a clicked notification's printer.
    @State private var selectedId: String?

    var body: some View {
        Group {
            if showHistory {
                HistoryView(
                    rows: model.historyRows,
                    now: Date(),
                    onExport: { HistoryWindow.export(model) },
                    onClose: { showHistory = false },
                    onClear: { HistoryWindow.clear(model) },
                    onOpen: { showHistory = false; HistoryWindow.show(model: model) }
                )
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    bodyContent
                    if let line = GlanceContent.updateInstallLine(model.updateInstall) {
                        Text(line)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if model.availableUpdate != nil {
                        Button("Update available") {
                            model.installUpdate()
                        }
                        .font(.subheadline)
                        .buttonStyle(.link)
                        .accessibilityLabel(model.canInstallUpdate ? "Install PrintGlance update" : "Download PrintGlance update")
                    } else if let line = GlanceContent.updateCheckLine(model.updateCheck, available: model.availableUpdate) {
                        Text(line)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .frame(width: 272, alignment: .leading)
            }
        }
        .background(PanelOpened {
            if !inWindow { opened() }
        })
        .onAppear {
            if inWindow { opened() }
        }
    }

    /// Each visit starts on the menu bar's printer (or a clicked notification's), with History shut.
    private func opened() {
        selectedId = model.takePendingSelection()
        showHistory = false
        model.refreshNotificationStatus()
        model.forgetUpdateCheck()
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            CardHeader(headline: headline, subtitle: subtitle, state: cardRow?.state, canceled: cardRow.map(GlanceContent.isCanceled) ?? false)
            overflowMenu
        }
    }

    @ViewBuilder
    private var bodyContent: some View {
        if case let .doc(doc) = model.content.result {
            if let row = cardRow {
                PrinterDetail(
                    row: row,
                    endedAt: model.occupancyEndedAt(for: row),
                    startedAt: model.occupancyStartedAt(for: row),
                    now: model.occupancyNow,
                    disconnectReason: model.disconnectReason(for: row.id),
                    onUpdateCode: codeRejected(row.id) ? { openEdit(serial: row.id) } : nil
                )
            } else {
                emptyText
            }
            if doc.printers.count > 1 {
                Divider()
                PrinterList(
                    printers: doc.printers,
                    shownId: cardRow?.id,
                    onSelect: { id in
                        selectedId = id
                        model.focusPrinter(id)
                    },
                    onEdit: openEdit(serial:),
                    onRemove: remove(serial:)
                )
            }
        } else if case .needsSetup = model.content.result {
            Button("Add Printer") { SetupWindow.showIfNeeded(model: model) }
        } else {
            emptyText
            if case .feedDown = model.content.result,
               let serial = model.settings.printers.map(\.serial).first(where: codeRejected) {
                Button("Update Access Code…") { openEdit(serial: serial) }
            }
        }
    }

    private var emptyText: some View {
        Text(emptyDetail)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func codeRejected(_ serial: String) -> Bool {
        guard case let .failed(reason) = model.linkStatus[serial] else { return false }
        return GlanceCopy.codeRejected(reason)
    }

    /// The menu bar's printer, unless one was clicked in the list during this visit.
    private var cardRow: Printer? {
        guard case let .doc(doc) = model.content.result else { return nil }
        return doc.printers.first { $0.id == selectedId } ?? doc.displayRow()
    }

    private var overflowMenu: some View {
        Menu {
            if model.settings.canAdd {
                Button("Add Printer…") { SetupWindow.show(model: model, mode: .add) }
            }
            if let target = editTarget {
                Button("Edit \(target.displayName)…") { openEdit(serial: target.serial) }
            }
            Divider()
            Button("History") { showHistory = true }
                .keyboardShortcut("y")
            Button("Settings…") { PreferencesWindow.show(model: model) }
                .keyboardShortcut(",")
            Divider()
            Button("Check for Updates…") { model.checkForUpdate() }
                .disabled(model.updateCheck == .checking)
            Button("About PrintGlance") {
                NSApp.activate()
                NSApp.orderFrontStandardAboutPanel(nil)
            }
            if let tag = model.availableUpdate {
                Button(GlanceContent.downloadTitle(tag: tag)) { model.openUpdatePage() }
            }
            Divider()
            Button("Quit PrintGlance") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("More options")
        .help("History, settings and updates")
        .menuStyle(.borderlessButton)
        .buttonStyle(.plain)
        // A borderless menu stretches to fill the row, which pulls the icon off the trailing edge.
        .fixedSize()
    }

    /// The card's printer, or the first saved one before any printer has reported.
    private var editTarget: PrinterSettings? {
        cardRow.flatMap { row in model.settings.printers.first { $0.serial == row.id } }
            ?? model.settings.printers.first
    }

    private func openEdit(serial: String) {
        SetupWindow.show(model: model, mode: .edit(serial: serial))
    }

    private func remove(serial: String) {
        let name = model.settings.printers.first { $0.serial == serial }?.displayName ?? "Printer"
        guard SetupWindow.confirmRemove(name: name) else { return }
        model.removePrinter(serial: serial)
    }

    private var headline: String {
        if let row = cardRow {
            return GlanceContent.headline(row)
        }
        switch model.content.result {
        case .feedDown: return "Can't reach printer"
        case .needsSetup: return "Add your printer"
        case .connecting: return "Connecting"
        case .doc: return "No printer"
        }
    }

    private var subtitle: String? {
        guard case let .doc(doc) = model.content.result, let row = cardRow else { return nil }
        return GlanceContent.subtitle(row, namingPrinter: doc.printers.count > 1)
    }

    private var emptyDetail: String {
        switch model.content.result {
        case .feedDown:
            return GlanceCopy.offlineDetail(nil, reason: model.feedDownReason)
        case .needsSetup:
            return ""
        case .connecting:
            return "Connecting to the printer."
        case .doc:
            return "No printer"
        }
    }
}

struct CardHeader: View {
    var headline: String
    var subtitle: String?
    var state: String?
    /// A canceled print still says FAILED; it reads calm, not red.
    var canceled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(headline)
                .help(headline)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let subtitle {
                HStack(spacing: 4) {
                    if !canceled, let state, [.paused, .failed].contains(PrintState(state)) {
                        Image(systemName: PrintState(state) == .paused ? "pause.fill" : "xmark.circle.fill")
                            .foregroundStyle(stateColor(state, otherwise: .primary))
                            .accessibilityHidden(true)
                    }
                    Text(subtitle)
                        .fontWeight(state == "PREPARE" ? .bold : .medium)
                        .help(subtitle)
                }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.85))
                    // A long printer name gives way in the middle, so the state at the end stays.
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Every printer in saved order, so rows don't jump. The card's printer is highlighted.
struct PrinterList: View {
    var printers: [Printer]
    var shownId: String?
    var onSelect: (String) -> Void
    var onEdit: (String) -> Void
    var onRemove: (String) -> Void
    /// The row under the pointer, so rows read as clickable.
    @State private var hoveredId: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(printers.enumerated()), id: \.element.id) { index, p in
                let shown = p.id == shownId
                Button {
                    onSelect(p.id)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: GlanceContent.strip(row: p).systemImage)
                            .foregroundStyle(stateColor(p, otherwise: .secondary))
                            .frame(width: 16)
                        Text(p.name)
                            .help(p.name)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text(GlanceContent.listDetail(p))
                            .monospacedDigit()
                            .foregroundStyle(.primary.opacity(0.8))
                            .lineLimit(1)
                    }
                    .font(.system(size: 12))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            // Hover is half the shown row's fill, so the shown row still stands out.
                            .fill(Color.primary.opacity(shown ? 0.08 : hoveredId == p.id ? 0.04 : 0))
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside {
                        hoveredId = p.id
                    } else if hoveredId == p.id {
                        hoveredId = nil
                    }
                }
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                .help("Show \(p.name) (Command-\(index + 1))")
                .accessibilityLabel(a11y(p))
                .accessibilityAddTraits(shown ? .isSelected : [])
                .contextMenu {
                    Button("Edit…") { onEdit(p.id) }
                    Button("Remove…") { onRemove(p.id) }
                }
            }
        }
        .padding(.horizontal, -6)
    }

    private func a11y(_ row: Printer) -> String {
        var parts = [row.name, GlanceContent.stateWord(row)]
        if let pct = row.percent, row.printState.isTimed {
            parts.append("\(pct) percent")
        }
        if row.printState.isActive, let eta = row.eta, !eta.isEmpty {
            parts.append("finish \(eta)")
        }
        return parts.joined(separator: ", ")
    }
}

/// One printer's card body. Plain values in, so every state renders without a printer.
struct PrinterDetail: View {
    var row: Printer
    var endedAt: Date?
    /// When the finished print started, for "Took 4h 43m".
    var startedAt: Date? = nil
    var now: Date
    var disconnectReason: String?
    /// Shown under an offline printer whose access code was rejected.
    var onUpdateCode: (() -> Void)? = nil

    var body: some View {
        let timed = row.printState.isTimed
        let state = row.printState

        // Why it paused or failed is what the card was opened for, so it leads.
        if GlanceContent.showsErrors(row) {
            errorBlock
        }

        if let hero = GlanceContent.cardHero(row, occupancyEndedAt: endedAt, now: now) {
            VStack(alignment: .leading, spacing: 2) {
                if state.isActive, GlanceContent.remainingLine(row) != nil {
                    Text("Estimated finish").font(.system(size: 12)).foregroundStyle(.primary.opacity(0.8))
                }
                HStack(alignment: .lastTextBaseline, spacing: 6) {
                    Text(hero)
                        .font(.system(size: state == .starting ? 21 : 30, weight: .semibold))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                    if let under = GlanceContent.remainingLine(row)
                        ?? GlanceContent.tookLine(row, startedAt: startedAt, endedAt: endedAt) {
                        Spacer(minLength: 0)
                        Text(under).font(.system(size: 12)).monospacedDigit().fixedSize()
                    }
                }
            }
        }

        // Starting: the heaters are what moves, so they come before the filament.
        if let heat = GlanceContent.heatLine(row) {
            Text(heat)
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        if let stopped = GlanceContent.stoppedLine(row) {
            Text(stopped)
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }

        if GlanceContent.showsProgress(row) {
            HStack(spacing: 8) {
                if let percent = row.percent {
                    Text("\(percent)%").fontWeight(.semibold)
                    CapsuleBar(percent: percent, tint: stateColor(row.state, otherwise: .primary),
                               runoutAt: GlanceContent.visibleForecast(row)?.percent)
                }
                if let layer = GlanceContent.layerLine(row) {
                    Text(layer).fixedSize()
                }
            }
            .font(.system(size: 12).monospacedDigit())
        }

        if timed, let filament = GlanceContent.activeSpool(row) {
            HStack(spacing: 6) {
                if let hex = row.filamentColor { FilamentDot(hex: hex) }
                Text(filament).lineLimit(1).truncationMode(.middle).help(filament)
            }
            .font(.system(size: 12, weight: .medium).monospacedDigit())
        }

        if let runout = GlanceContent.visibleForecast(row) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).accessibilityHidden(true)
                Text(GlanceContent.runoutLine(runout))
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
        }

        if state == .paused, let left = GlanceContent.remainingLine(row) {
            Text("\(left) after resuming")
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }

        if row.printState == .offline {
            let lines = GlanceContent.offlineLines(row, now: now)
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lines, id: \.self) { line in
                        Text(line)
                            .monospacedDigit()
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            Text(GlanceCopy.offlineDetail(row, reason: disconnectReason))
                .font(lines.isEmpty ? .subheadline : .caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let onUpdateCode {
                Button("Update Access Code…", action: onUpdateCode)
            }
        }

        if GlanceContent.showsAMS(row) {
            let groups = GlanceContent.amsGroups(row)
            if !groups.isEmpty {
                InventoryView(row: row, groups: groups)
                    .id(InventoryKey(row: row))
            }
        }
    }

    /// Each code under its reason, with **Look up**.
    @ViewBuilder
    private var errorBlock: some View {
        let lines = GlanceContent.codeLines(row)
        if lines.isEmpty {
            Text("No error reported.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.element.code) { i, line in
                    if let reason = line.reason {
                        Text(reason)
                            .font(.system(size: i == 0 ? 15 : 13, weight: .semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, i == 0 ? 0 : 6)
                    }
                    HStack(spacing: 6) {
                        Text("Error \(line.code)")
                            .monospacedDigit()
                            .foregroundStyle(.primary.opacity(0.8))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button("Look up") { GlanceModel.openLookup(code: line.code, serial: row.id) }
                            .buttonStyle(.link)
                            .accessibilityLabel("Look up error \(line.code)")
                    }
                    .font(.caption)
                }
            }
        }
    }

}

// Re-evaluate the open unit on a printer, job, state, or fault change. Routine telemetry keeps the choice.
private struct InventoryKey: Hashable {
    let id: String
    let job: String?
    let state: String
    let slot: String?

    init(row: Printer) {
        id = row.id
        job = row.jobId
        state = row.state
        slot = GlanceContent.runoutSlot(row)
    }
}

private struct InventoryView: View {
    var row: Printer
    var groups: [AMSGroup]
    @State private var overrides: [String: Bool] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(groups.indices, id: \.self) { index in
                let group = groups[index]
                let unit = group.trays.first?.unit ?? "External"
                let title = GlanceContent.inventoryTitle(group)
                let open = overrides[unit] ?? GlanceContent.inventoryExpanded(group, row: row, count: groups.count)
                Button {
                    if groups.count > 2, !open {
                        for other in groups { overrides[other.trays.first?.unit ?? "External"] = false }
                    }
                    overrides[unit] = !open
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: open ? "chevron.down" : "chevron.right").frame(width: 11)
                        Text(title).fontWeight(.medium)
                        if group.humid { Image(systemName: "humidity.fill").foregroundStyle(.orange) }
                        Spacer()
                    }
                    .frame(minHeight: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                if open {
                    ForEach(group.trays) { tray in
                        let label = tray.label ?? tray.id
                        let active = GlanceContent.slotInUse(tray, row: row)
                        let value = GlanceContent.spoolValue(tray, row: row)
                        let low = GlanceContent.spoolIsLow(tray)
                        HStack(spacing: 6) {
                            Group {
                                if let hex = tray.color { FilamentDot(hex: hex) }
                                else { Color.clear }
                            }.frame(width: 10, height: 10)
                            Text(label).fontWeight(active ? .bold : .medium)
                            if let name = tray.name { Text(name).lineLimit(1).truncationMode(.middle) }
                            if GlanceContent.isEmptySlot(tray), value == nil { Text("Empty") }
                            Spacer(minLength: 0)
                            if active { Text("In use").font(.caption) }
                            if let value {
                                if low || value == "Runout" {
                                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                }
                                Text(value).monospacedDigit().fontWeight(low ? .semibold : .regular)
                            }
                        }
                        .foregroundStyle(.primary.opacity(active ? 1 : 0.82))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(GlanceContent.displayedTray(tray, row: row) + (active ? ", in use" : ""))
                    }
                }
            }
        }
        .font(.system(size: 12))
    }
}

private func stateColor(_ state: String?, otherwise: Color) -> Color {
    switch state.map({ PrintState($0) }) {
    case .paused: .orange
    case .failed: .red
    default: otherwise
    }
}

/// `stateColor` for a row, which can tell a cancel (grey) from a failure (red).
private func stateColor(_ row: Printer, otherwise: Color) -> Color {
    GlanceContent.isCanceled(row) ? .secondary : stateColor(row.state, otherwise: otherwise)
}

private extension Color {
    init?(filamentHex: String) {
        guard filamentHex.count == 8, let v = UInt32(filamentHex, radix: 16) else { return nil }
        self.init(
            .sRGB,
            red: Double((v >> 24) & 0xFF) / 255,
            green: Double((v >> 16) & 0xFF) / 255,
            blue: Double((v >> 8) & 0xFF) / 255,
            opacity: Double(v & 0xFF) / 255
        )
    }
}

private struct FilamentDot: View {
    var hex: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let c = Color(filamentHex: hex) {
            Circle()
                .fill(c)
                .frame(width: 8, height: 8)
                .overlay {
                    Circle().strokeBorder(
                        Color.primary.opacity(GlanceContent.dotOutline(hex: hex, dark: scheme == .dark)),
                        lineWidth: 1
                    )
                }
                .accessibilityHidden(true)
        }
    }
}

@MainActor
private enum HistoryWindow {
    private static var window: NSWindow?

    static func show(model: GlanceModel) {
        let panel = window ?? NSWindow(contentViewController: NSHostingController(rootView: HistoryPanel(model: model)))
        window = panel
        panel.title = "Print History"
        panel.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        panel.isReleasedWhenClosed = false
        if !panel.isVisible { panel.center() }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    private struct HistoryPanel: View {
        @ObservedObject var model: GlanceModel
        var body: some View {
            HistoryView(rows: model.historyRows, now: Date(), onExport: { HistoryWindow.export(model) },
                        onClose: { HistoryWindow.window?.close() }, onClear: { HistoryWindow.clear(model) },
                        standalone: true)
                .frame(minWidth: 460, idealWidth: 570, minHeight: 340, idealHeight: 540)
        }
    }

    static func export(_ model: GlanceModel) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "printglance-history.csv"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            model.exportHistory(to: url)
        }
    }

    static func clear(_ model: GlanceModel) {
        let ended = model.historyRows.filter { !$0.isOpen }.count
        let message = GlanceContent.clearHistoryMessage(cleared: ended, running: model.historyRows.count - ended)
        guard SetupWindow.confirm("Clear history?", message, button: "Clear") else { return }
        model.clearHistory()
    }

}

struct HistoryView: View {
    var rows: [JobLogRow]
    var now: Date
    var onExport: () -> Void
    var onClose: () -> Void
    var onClear: () -> Void = {}
    var onOpen: (() -> Void)? = nil
    var standalone = false
    @State private var printer: String?
    @State private var outcome: String?
    @State private var expanded: String?

    var body: some View {
        let printers = GlanceContent.historyPrinters(rows)
        let days = GlanceContent.historyDays(rows, printer: printer, outcome: outcome, now: now)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if !standalone {
                    Button(action: onClose) {
                        Image(systemName: "chevron.left").frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                    .help("Back to printer (Esc)")
                }
                Text("History").font(.headline)
                Spacer()
                if let onOpen {
                    Button(action: onOpen) { Image(systemName: "arrow.up.right.square") }
                        .accessibilityLabel("Open History in Window")
                        .help("Open History in Window")
                }
                Button("Export CSV", action: onExport)
                    .disabled(rows.isEmpty)
                    .help("Export all prints, including hidden rows")
            }
            if rows.isEmpty {
                Text("No prints on this Mac yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    if printers.count > 1 {
                        Picker("Printer", selection: $printer) {
                            Text("All printers").tag(nil as String?)
                            ForEach(printers, id: \.serial) { p in Text(p.name).tag(Optional(p.serial)) }
                        }
                        .labelsHidden()
                    }
                    Picker("Outcome", selection: $outcome) {
                        Text("All outcomes").tag(nil as String?)
                        ForEach(["Printing", "Finished", "Failed", "Canceled"], id: \.self) { word in
                            Text(word).tag(Optional(word))
                        }
                    }
                    .labelsHidden()
                    if printer != nil || outcome != nil {
                        Button("Reset") { printer = nil; outcome = nil }
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if days.isEmpty { Text("No matching prints.").foregroundStyle(.secondary) }
                        ForEach(days) { day in
                            Text(day.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(day.rows) { row in
                                historyRow(row, manyPrinters: printers.count > 1)
                                Divider()
                            }
                        }
                    }
                }
                .frame(maxHeight: standalone ? .infinity : 340)
                if rows.contains(where: { !$0.isOpen }) {
                    HStack {
                        Button("Clear History…", role: .destructive, action: onClear)
                            .buttonStyle(.borderless)
                        Spacer()
                        if printer != nil || outcome != nil {
                            Text("Filters don’t affect export or clear.").font(.caption)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: standalone ? nil : 428, alignment: .leading)
        .frame(maxWidth: standalone ? .infinity : nil, maxHeight: standalone ? .infinity : nil, alignment: .topLeading)
        .onExitCommand(perform: onClose)
        .onChange(of: printers.map(\.serial)) { _, ids in
            if let printer, !ids.contains(printer) { self.printer = nil }
            if ids.isEmpty { outcome = nil }
        }
    }

    private func historyRow(_ row: JobLogRow, manyPrinters: Bool) -> some View {
        let title = GlanceContent.historyTitle(row)
        let caption = GlanceContent.historyCaptionParts(row, showPrinter: manyPrinters, now: now)
        let notes = GlanceContent.historyNotes(row)
        let open = expanded == row.id
        return VStack(alignment: .leading, spacing: 5) {
            Button { expanded = open ? nil : row.id } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption).frame(width: 12).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).fontWeight(.medium).lineLimit(open ? nil : 1).truncationMode(.middle)
                        Text(GlanceContent.historySummary(row, showPrinter: manyPrinters)).monospacedDigit().foregroundStyle(.primary.opacity(0.78))
                        ForEach(notes, id: \.self) { note in Text(note).lineLimit(open ? nil : 2) }
                    }
                    Spacer(minLength: 6)
                    Text(caption.outcome).fontWeight(.medium)
                        .foregroundStyle(GlanceContent.historyFailed(row) ? Color.red : Color.primary)
                        .fixedSize()
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(([title + ", " + caption.lead + caption.outcome] + notes).joined(separator: ". "))
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityHint("Show or hide print details.")
            if open {
                ForEach(GlanceContent.historyDetails(row), id: \.self) { line in
                    Text(line).textSelection(.enabled).padding(.leading, 20)
                }
            }
        }
        .font(.subheadline)
    }
}

struct CapsuleBar: View {
    var percent: Int
    var tint: Color
    /// Progress where a spool should run out: a notch there, and the track past it shaded.
    var runoutAt: Int? = nil

    var body: some View {
        GeometryReader { g in
            let x = { (p: Int) in g.size.width * CGFloat(min(max(p, 0), 100)) / 100 }
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                if let runoutAt {
                    Rectangle()
                        .fill(Color.orange.opacity(0.3))
                        .frame(width: g.size.width - x(runoutAt))
                        .offset(x: x(runoutAt))
                }
                Capsule()
                    .fill(tint)
                    .frame(width: max(0, x(percent)))
            }
            .clipShape(Capsule())
            .overlay(alignment: .leading) {
                if let runoutAt {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.orange)
                        .frame(width: 2, height: 10)
                        .offset(x: x(runoutAt) - 1)
                }
            }
        }
        .frame(height: 5)
        .transaction { $0.animation = nil }
    }
}

struct StripLabel: View {
    var strip: StripPresentation

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: strip.systemImage)
            if strip.attention { Image(systemName: "exclamationmark.triangle.fill").font(.caption) }
            if !strip.title.isEmpty {
                Text(strip.title).monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(strip.accessibilityLabel)
    }
}
