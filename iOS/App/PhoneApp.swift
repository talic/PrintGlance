import SwiftUI
import WidgetKit

@main
struct PrintGlancePhone: App {
    var body: some Scene {
        WindowGroup { PhoneScreen() }
    }
}

/// The list shows printers in saved order. A card opens details, where Edit opens the settings sheet.
/// Add Printer starts a search that can trigger the Local Network prompt. The widget can't show it.
/// `PhoneModel` handles the printer actions.
struct PhoneScreen: View {
    @StateObject private var model = PhoneModel(store: .shared, reloadWidget: { WidgetCenter.shared.reloadAllTimelines() })
    @State private var confirmingRemove = false
    @State private var revealCode = false
    @State private var pendingRemoval: String?
    @State private var path: [String] = []
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                if model.store == nil {
                    Section {
                        Text("The widget can't read what this app saves. In Xcode, give both targets the App Group \(PhoneStore.appGroup ?? "in PGAppGroup"), then build again.")
                    }
                }
                if model.printers.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("No Printers", systemImage: "printer")
                        } description: {
                            Text("Add your printer to see its progress here and in the widget.")
                        } actions: {
                            Button("Add Printer") { model.add() }
                                .buttonStyle(.borderedProminent)
                                .disabled(model.store == nil)
                        }
                    }
                } else {
                    Section {
                        ForEach(model.printers, id: \.serial) { printer in
                            NavigationLink(value: printer.serial) { card(printer) }
                                .tint(.primary)
                                .accessibilityHint("View print details, filament and printer settings.")
                                .swipeActions(allowsFullSwipe: false) {
                                    Button("Remove", role: .destructive) { pendingRemoval = printer.serial }
                                }
                        }
                    } header: {
                        Text("Your printers")
                    } footer: {
                        Text("Tap a printer for details. Pull down to refresh.")
                    }
                }
                Section {
                    DisclosureGroup("Add a widget") {
                        Text("Touch and hold the Home Screen or Lock Screen, tap Edit, then Add Widget, and choose PrintGlance. It shows the printer that needs you. The medium size shows two. Stay on the printers' Wi-Fi for updates. The widget asks to refresh about every 15 minutes during a print and hourly otherwise. iOS decides when it refreshes.")
                    }
                }
            }
            .confirmationDialog("Remove this printer?", isPresented: Binding(
                get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
            ), presenting: pendingRemoval) { serial in
                Button("Remove Printer", role: .destructive) { model.remove(serial) }
                Button("Cancel", role: .cancel) {}
            } message: { serial in
                Text(GlanceCopy.phoneRemove(name: model.editName(serial)).message)
            }
            .navigationTitle("PrintGlance")
            .navigationDestination(for: String.self) { serial in
                if let printer = model.printers.first(where: { $0.serial == serial }) {
                    details(printer)
                }
            }
            .onChange(of: model.printers.map(\.serial)) { _, ids in
                path.removeAll { !ids.contains($0) }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { model.add() } label: { Label("Add Printer", systemImage: "plus") }
                        .disabled(model.store == nil)
                }
            }
            .refreshable { await model.refresh() }
            .alert(model.alert?.title ?? "", isPresented: shown($model.alert)) {
                Button("OK") {}
            } message: {
                Text(model.alert?.message ?? "")
            }
        }
        .sheet(item: $model.sheet, onDismiss: { revealCode = false; model.sheetClosed() }) { sheet in
            switch sheet {
            case .add: addSheet
            case let .edit(serial): editSheet(serial)
            }
        }
        .onAppear { model.appeared() }
        .onChange(of: phase) {
            if phase == .active { model.becameActive() }
        }
    }

    // MARK: Screens

    /// Redrawn each minute, so the time left counts down between looks.
    private func card(_ printer: PrinterSettings) -> some View {
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: 6) {
                PhoneCard(lines: model.lines(printer, now: context.date), showsExtra: true)
                if let failure = model.failures[printer.serial] {
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func details(_ printer: PrinterSettings) -> some View {
        List {
            Section { card(printer) }
            if let status = model.status(printer) {
                let row = status.printer
                let issues = GlanceContent.showsErrors(row) ? GlanceContent.codeLines(row) : []
                if !issues.isEmpty {
                    Section("Reported errors") {
                        ForEach(issues, id: \.code) { issue in
                            VStack(alignment: .leading, spacing: 5) {
                                if let reason = issue.reason { Text(reason).fontWeight(.medium) }
                                Text("Error \(issue.code)").font(.footnote.monospacedDigit()).textSelection(.enabled)
                            }
                        }
                    }
                }
                Section("Last reading") {
                    if let job = row.job, !job.isEmpty { Text(job).textSelection(.enabled) }
                    Text(status.at.formatted(date: .abbreviated, time: .standard)).foregroundStyle(.secondary)
                    if let temperatures = GlanceContent.heatLine(row) { Text(temperatures) }
                    if let spool = GlanceContent.activeSpool(row), row.printState.isTimed { Text(spool) }
                    if let forecast = GlanceContent.visibleForecast(row) { Text(GlanceContent.runoutLine(forecast)) }
                }
                let groups = GlanceContent.amsGroups(row)
                ForEach(groups.indices, id: \.self) { index in
                    let group = groups[index]
                    Section {
                        DisclosureGroup(GlanceContent.inventoryTitle(group)) {
                            ForEach(group.trays) { tray in
                                Text(GlanceContent.slotDescription(tray, row: row))
                                    .monospacedDigit()
                            }
                        }
                    }
                }
            }
        }
        .refreshable { await model.refresh() }
        .navigationTitle(printer.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) { Button("Edit") { model.edit(printer) } }
        }
    }

    /// The printer (picked from the search or typed), then its access code, then a name, like the Mac.
    private var addSheet: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        if model.searching {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Searching…")
                            }
                        } else if model.found?.isEmpty == true {
                            Text("No printers found on this Wi-Fi.")
                        }
                        ForEach(model.hits, id: \.serial) { hit in
                            hitRow(hit)
                        }
                        Button(model.found == nil ? "Search for Printers" : "Search Again") { Task { await model.search() } }
                            .disabled(model.searching)
                    } header: {
                        Text("Printers on this Wi-Fi")
                    } footer: {
                        Text("A printer you haven't added shows its serial number. On the printer screen, open Settings and look on the LAN or Network page or in device info. It's also on the sticker on the printer.")
                    }
                    Section {
                        field("IP address", $model.form.ip)
                            .keyboardType(.numbersAndPunctuation)
                        field("Serial number", Binding(get: { model.form.serial }, set: { value in
                            if !model.form.serial.isEmpty, PrinterSettings.normalizedSerial(value) != PrinterSettings.normalizedSerial(model.form.serial) {
                                model.form.accessCode = ""
                            }
                            model.form.serial = value
                        }))
                            .textInputAutocapitalization(.characters)
                    } header: {
                        Text("Printer")
                    } footer: {
                        if let added = model.alreadyAdded {
                            Text(added)
                        }
                    }
                    codeSection($model.form.accessCode)
                    Section {
                        field("Name", $model.form.name, prompt: "Optional")
                    }
                }
                .disabled(model.connecting)
            }
            .navigationTitle("Add Printer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.sheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.connecting ? "Connecting…" : "Connect") { model.connect() }
                        .disabled(!model.canConnect)
                }
            }
            .alert(model.sheetAlert?.title ?? "", isPresented: shown($model.sheetAlert)) {
                Button("OK") {}
            } message: {
                Text(model.sheetAlert?.message ?? "")
            }
        }
    }

    private func hitRow(_ hit: PhoneHit) -> some View {
        Button {
            model.pick(hit)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(hit.title)
                    Text(hit.ip)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if hit.added {
                    Text("Added")
                        .foregroundStyle(.secondary)
                } else if hit.picked {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
        }
        .tint(.primary)
        .disabled(hit.added)
        .accessibilityAddTraits(hit.picked ? .isSelected : [])
    }

    /// The serial stays as it is: it's what the printer answers to.
    @ViewBuilder
    private func editSheet(_ serial: String) -> some View {
        let name = model.editName(serial)
        let removal = GlanceCopy.phoneRemove(name: name)
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Serial number", value: serial)
                    field("IP address", $model.draft.ip)
                        .keyboardType(.numbersAndPunctuation)
                }
                codeSection($model.draft.accessCode)
                Section {
                    field("Name", $model.draft.name, prompt: "Optional")
                }
                Section {
                    Button("Remove Printer", role: .destructive) { confirmingRemove = true }
                }
            }
            .navigationTitle("Edit \(name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.sheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { model.save(serial) }
                        .disabled(!model.canSave)
                }
            }
            .confirmationDialog(removal.title, isPresented: $confirmingRemove, titleVisibility: .visible) {
                Button("Remove Printer", role: .destructive) { model.remove(serial) }
            } message: {
                Text(removal.message)
            }
        }
    }

    /// Monospaced and as typed, like the Mac: people copy it off the printer's screen.
    private func codeSection(_ code: Binding<String>) -> some View {
        Section {
            LabeledContent("Access code") {
                Group {
                    if revealCode { TextField("Access code", text: code) }
                    else { SecureField("Access code", text: code) }
                }
                    .multilineTextAlignment(.trailing)
                    .font(.body.monospaced())
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    revealCode.toggle()
                } label: {
                    Image(systemName: revealCode ? "eye.slash" : "eye").frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(revealCode ? "Hide access code" : "Show access code")
            }
            .onChange(of: model.form.serial) { revealCode = false }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let hint = PrinterSettings.codeHint(code.wrappedValue) {
                    Text(hint)
                }
                Text("On the printer screen, open Settings, then the LAN or Network page.")
            }
        }
    }

    private func field(_ title: String, _ text: Binding<String>, prompt: String? = nil) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text(prompt ?? ""))
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
        }
    }

    /// Shows an alert while there is one, and clears it when it closes.
    private func shown(_ alert: Binding<PhoneAlert?>) -> Binding<Bool> {
        Binding(get: { alert.wrappedValue != nil }, set: { if !$0 { alert.wrappedValue = nil } })
    }
}
