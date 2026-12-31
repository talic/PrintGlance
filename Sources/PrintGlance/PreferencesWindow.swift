import AppKit
import SwiftUI

@MainActor
enum PreferencesWindow {
    private static var window: NSWindow?

    static func show(model: GlanceModel) {
        let panel = window ?? NSWindow(contentViewController: NSHostingController(rootView: PreferencesView(model: model)))
        window = panel
        panel.title = "PrintGlance Settings"
        panel.styleMask = [.titled, .closable, .miniaturizable]
        panel.isReleasedWhenClosed = false
        if !panel.isVisible { panel.center() }
        model.refreshNotificationStatus()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }
}

struct PreferencesView: View {
    @ObservedObject var model: GlanceModel
    @State private var openAtLogin = LoginItem.isEnabled

    enum Page: String, CaseIterable {
        case general = "General"
        case printers = "Printers"
        case notifications = "Notifications"
    }
    @State var page: Page = .general

    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings", selection: $page) {
                ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .padding(.top, 16)
            switch page {
            case .general: general
            case .printers: printers
            case .notifications: notifications
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 440)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            openAtLogin = LoginItem.isEnabled
            model.refreshNotificationStatus()
        }
    }

    private var general: some View {
        Form {
            Section("Menu bar") {
                Picker("Display", selection: $model.menuMode) {
                    ForEach(MenuBarMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                HStack {
                    Text("Preview")
                    Spacer()
                    StripLabel(strip: model.strip)
                }
                Text("Detailed includes the finish time. Progress keeps the percentage. Compact shows the icon. A triangle flags another printer that needs attention.")
                    .foregroundStyle(.primary.opacity(0.78))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle("Open at Login", isOn: $openAtLogin)
                    .onChange(of: openAtLogin) { _, on in
                        guard on != LoginItem.isEnabled else { return }
                        LoginItem.setEnabled(on)
                        openAtLogin = LoginItem.isEnabled
                    }
                if LoginItem.needsApproval {
                    Button("Open Login Items…") { LoginItem.openSettings() }
                }
            }
        }
    }

    private var printers: some View {
        Form {
            Section("Printers") {
                ForEach(model.settings.printers, id: \.serial) { printer in
                    HStack {
                        Text(printer.displayName).lineLimit(1)
                        Spacer()
                        Button("Edit…") { SetupWindow.show(model: model, mode: .edit(serial: printer.serial)) }
                            .accessibilityLabel("Edit \(printer.displayName)")
                    }
                }
                Button("Add Printer…") { SetupWindow.show(model: model, mode: .add) }
                    .disabled(!model.settings.canAdd)
            }
        }
    }

    private var notifications: some View {
        Form {
            if model.notificationsOff {
                Button("Notifications Are Off…") { NSWorkspace.shared.open(GlanceContent.notificationSettingsURL) }
            }
            Toggle("Print Paused", isOn: $model.notifyPrefs.pause)
            Toggle("Print Failed", isOn: $model.notifyPrefs.fail)
            Toggle("Print Finished", isOn: $model.notifyPrefs.finish)
            Picker(
                "Print Finishing Soon",
                selection: $model.notifyPrefs.finishingSoonLead
            ) {
                ForEach(PrintNotifyPrefs.finishingSoonChoices, id: \.self) { lead in
                    Text(GlanceContent.finishingSoonChoice(lead: lead)).tag(lead)
                }
            }
            .pickerStyle(.menu)
            Toggle("Lost Connection", isOn: $model.notifyPrefs.offline)
            Toggle("Low Filament", isOn: $model.notifyPrefs.lowFilament)
            Picker(
                "Quiet Hours",
                selection: $model.notifyPrefs.quietWindow
            ) {
                ForEach(PrintNotifyPrefs.quietHoursChoices, id: \.self) { window in
                    Text(GlanceContent.quietHoursChoice(window)).tag(window)
                }
            }
            .pickerStyle(.menu)
            Text("During quiet hours, completion alerts wait until morning and advance reminders are skipped. Problems still get through.")
                .foregroundStyle(.primary.opacity(0.78))
        }
    }
}
