import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct GlanceView: View {
    @ObservedObject var model: GlanceModel
    /// In `CardWindow`, not the menu bar panel. A window becomes key each time it's clicked, so there the card
    /// resets when the window opens (`CardWindow` makes a new view each time), not each time it becomes key.
    var inWindow = false
    @State private var openAtLogin = LoginItem.isEnabled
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
                    onExport: exportHistory,
                    onClose: { showHistory = false },
                    onClear: clearHistory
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
                        .foregroundStyle(.secondary)
                        .buttonStyle(.plain)
                        .accessibilityLabel(model.canInstallUpdate ? "Install PrintGlance update" : "Download PrintGlance update")
                    } else if let line = GlanceContent.updateCheckLine(model.updateCheck, available: model.availableUpdate) {
                        Text(line)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .frame(width: 248, alignment: .leading)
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
        openAtLogin = LoginItem.isEnabled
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
            Menu("Notifications") {
                if model.notificationsOff {
                    Button("Notifications Are Off…") { NSWorkspace.shared.open(GlanceContent.notificationSettingsURL) }
                    Divider()
                }
                Toggle("Print Paused", isOn: $model.notifyPrefs.pause)
                Toggle("Print Failed", isOn: $model.notifyPrefs.fail)
                Toggle("Print Finished", isOn: $model.notifyPrefs.finish)
                Picker(
                    GlanceContent.finishingSoonTitle(lead: model.notifyPrefs.finishingSoonLead),
                    selection: $model.notifyPrefs.finishingSoonLead
                ) {
                    ForEach(PrintNotifyPrefs.finishingSoonChoices, id: \.self) { lead in
                        Text(GlanceContent.finishingSoonChoice(lead: lead)).tag(lead)
                    }
                }
                .pickerStyle(.menu)
                Toggle("Lost Connection", isOn: $model.notifyPrefs.offline)
                Toggle("Low Filament", isOn: $model.notifyPrefs.lowFilament)
                Divider()
                Picker(
                    GlanceContent.quietHoursTitle(model.notifyPrefs.quietWindow),
                    selection: $model.notifyPrefs.quietWindow
                ) {
                    ForEach(PrintNotifyPrefs.quietHoursChoices, id: \.self) { window in
                        Text(GlanceContent.quietHoursChoice(window)).tag(window)
                    }
                }
                .pickerStyle(.menu)
            }
            Toggle("Open at Login", isOn: $openAtLogin)
            Toggle(GlanceCopy.compactIconToggle, isOn: $model.compactMenuBar)
            Divider()
            Button("PrintGlance \(AppUpdate.bundledVersion)") { model.checkForUpdate() }
                .disabled(model.updateCheck == .checking)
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
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
        .buttonStyle(.plain)
        // A borderless menu stretches to fill the row, which pulls the icon off the trailing edge.
        .fixedSize()
        .onChange(of: openAtLogin) { _, on in
            guard on != LoginItem.isEnabled else { return }
            LoginItem.setEnabled(on)
            openAtLogin = LoginItem.isEnabled
        }
    }

    private func exportHistory() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "printglance-history.csv"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            model.exportHistory(to: url)
        }
    }

    private func clearHistory() {
        let ended = model.historyRows.filter { !$0.isOpen }.count
        let message = GlanceContent.clearHistoryMessage(cleared: ended, running: model.historyRows.count - ended)
        guard SetupWindow.confirm("Clear history?", message, button: "Clear") else { return }
        model.clearHistory()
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
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            if let subtitle {
                HStack(spacing: 4) {
                    if !canceled, let state, [.paused, .failed].contains(PrintState(state)) {
                        Image(systemName: PrintState(state) == .paused ? "pause.fill" : "xmark.circle.fill")
                            .foregroundStyle(stateColor(state, otherwise: .primary))
                            .accessibilityHidden(true)
                    }
                    Text(subtitle)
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
            ForEach(printers, id: \.id) { p in
                let shown = p.id == shownId
                Button {
                    onSelect(p.id)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: GlanceContent.strip(row: p).systemImage)
                            .foregroundStyle(stateColor(p, otherwise: .secondary))
                            .frame(width: 16)
                        Text(p.name)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text(GlanceContent.listDetail(p))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .font(.subheadline)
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
                Text(hero)
                    .font(.system(size: 28, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if let under = GlanceContent.remainingLine(row)
                    ?? GlanceContent.tookLine(row, startedAt: startedAt, endedAt: endedAt) {
                    Text(under)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }

        // Starting: the heaters are what moves, so they come before the filament.
        if let heat = GlanceContent.heatLine(row) {
            Text(heat)
                .font(.caption)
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

        if GlanceContent.showsProgress(row), let percent = row.percent {
            HStack(spacing: 8) {
                CapsuleBar(percent: percent, tint: stateColor(row.state, otherwise: .primary), runoutAt: GlanceContent.visibleForecast(row)?.percent)
                Text("\(percent)%")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 36, alignment: .trailing)
            }
        }

        if timed {
            metaRow(row)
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
            Text(left)
                .font(.subheadline)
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
            amsBlock(row)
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
                            .foregroundStyle(.secondary)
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

    @ViewBuilder
    private func amsBlock(_ row: Printer) -> some View {
        let groups = GlanceContent.amsGroups(row)
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(groups.indices, id: \.self) { i in
                    VStack(alignment: .leading, spacing: 2) {
                        if groups[i].title != nil {
                            amsHeader(groups[i])
                                .fontWeight(.medium)
                                .monospacedDigit()
                        }
                        ForEach(groups[i].trays) { tray in
                            let empty = GlanceContent.isEmptySlot(tray)
                            HStack(spacing: 6) {
                                if empty {
                                    // No dot, which a white spool's outlined dot would look like; the
                                    // space keeps the slot's name in line with the others.
                                    Color.clear.frame(width: 8, height: 8)
                                } else if let hex = tray.color {
                                    FilamentDot(hex: hex)
                                }
                                Text(GlanceContent.displayedTray(tray, row: row))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .foregroundStyle(empty ? AnyShapeStyle(Color.primary.opacity(0.72)) : AnyShapeStyle(Color.primary.opacity(0.85)))
                            }
                        }
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    /// "AMS A · Humid", with a humid AMS's humidity in orange.
    private func amsHeader(_ group: AMSGroup) -> Text {
        guard group.humid, let title = group.title, let humidity = group.humidity else {
            return Text(group.header ?? "")
        }
        return Text("\(title) · \(Text(humidity).bold())")
    }

    @ViewBuilder
    private func metaRow(_ row: Printer) -> some View {
        let layer = GlanceContent.showsProgress(row) ? GlanceContent.layerLine(row) : nil
        let fil = GlanceContent.filamentLine(row)
        if layer != nil || fil != nil {
            HStack(alignment: .firstTextBaseline) {
                if let layer {
                    Text(layer).monospacedDigit()
                    Spacer(minLength: 8)
                }
                if let fil {
                    HStack(spacing: 4) {
                        if let hex = row.filamentColor {
                            FilamentDot(hex: hex)
                        }
                        Text(fil)
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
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

struct HistoryView: View {
    var rows: [JobLogRow]
    var now: Date
    var onExport: () -> Void
    var onClose: () -> Void
    var onClear: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 4) {
                Button(action: onClose) {
                    Image(systemName: "chevron.left")
                        .frame(width: 16, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
                Text("History")
                    .font(.headline)
                Spacer()
                Button("Export CSV", action: onExport)
                    .disabled(rows.isEmpty)
            }
            if rows.isEmpty {
                Text("No prints on this Mac yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(rows) { row in
                            historyRow(row)
                        }
                    }
                }
                .frame(maxHeight: 360)
                // Only ended prints are cleared, so a lone print in progress offers nothing to clear.
                if rows.contains(where: { !$0.isOpen }) {
                    Button("Clear History…", action: onClear)
                }
            }
        }
        .padding(14)
        .frame(width: 248, alignment: .leading)
        .onExitCommand(perform: onClose)
    }

    private func historyRow(_ row: JobLogRow) -> some View {
        let manyPrinters = Set(rows.map(\.serial)).count > 1
        let caption = GlanceContent.historyCaptionParts(row, showPrinter: manyPrinters, now: now)
        let outcome = Text(caption.outcome)
        return VStack(alignment: .leading, spacing: 1) {
            Text(GlanceContent.historyTitle(row))
                .font(.subheadline)
                .lineLimit(1)
                .truncationMode(.tail)
            // Only the outcome word is tinted.
            Text("\(Text(caption.lead))\(GlanceContent.historyFailed(row) ? outcome.foregroundStyle(.red) : outcome)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(GlanceContent.historyNotes(row), id: \.self) { note in
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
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
        .frame(height: 4)
        .transaction { $0.animation = nil }
    }
}

struct StripLabel: View {
    var strip: StripPresentation

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: strip.systemImage)
            if !strip.title.isEmpty {
                Text(strip.title).monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(strip.accessibilityLabel)
    }
}
