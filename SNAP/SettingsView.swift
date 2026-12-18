// SettingsView.swift
// SNAP: The Settings window (v1.6.0)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// SNAP > Settings… (⌘,). Six panes: General, Appearance, Alerts, History &
// Data, Saved Passwords, and Layout. Standard macOS controls in grouped
// forms, so the window follows the theme's light or dark appearance like
// any other Settings window.
//
// Everything that deletes data asks first, and goes through AppData
// (AppData.swift), which tests can point at their own stores. Saved
// Passwords shows where a password or community string is saved, never the
// secret itself.

import SwiftUI
import AppKit
import UserNotifications

struct SettingsView: View {
    @AppStorage(SettingsPane.key) private var pane: SettingsPane = .general

    var body: some View {
        TabView(selection: $pane) {
            GeneralSettingsPane()
                .settingsTab(.general)
            AppearanceSettingsPane()
                .settingsTab(.appearance)
            AlertsSettingsPane()
                .settingsTab(.alerts)
            HistoryDataSettingsPane()
                .settingsTab(.data)
            SavedPasswordsSettingsPane()
                .settingsTab(.passwords)
            LayoutSettingsPane()
                .settingsTab(.layout)
        }
        .frame(width: 620)
    }
}

private extension View {
    func settingsTab(_ pane: SettingsPane) -> some View {
        tabItem { Label(pane.title, systemImage: pane.symbol) }
            .tag(pane)
    }

    /// A short explanation under a setting.
    func settingsNote() -> some View {
        font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// "1 result", "2 results".
private func counted(_ n: Int, _ one: String, _ many: String) -> String {
    "\(n.formatted()) \(n == 1 ? one : many)"
}

// MARK: - Opening Settings from elsewhere

/// A button that opens Settings on one pane, like Bandwidth Monitor's
/// Alert Settings….
struct OpenSettingsButton: View {
    let title: String
    let pane: SettingsPane
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button(title) {
            SettingsPane.select(pane)
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
        }
    }
}

/// Remembers the main window, so Settings can bring it forward for the
/// Quick Tour instead of opening a second one.
struct MainWindowTracker: NSViewRepresentable {
    @MainActor static weak var window: NSWindow?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { MainWindowTracker.window = view.window }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let w = nsView.window { MainWindowTracker.window = w }
    }

    /// Brings the main window forward. False when it's closed.
    @MainActor static func bringToFront() -> Bool {
        guard let w = window, w.isVisible || w.isMiniaturized else { return false }
        if w.isMiniaturized { w.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        return true
    }
}

// MARK: - General

private struct GeneralSettingsPane: View {
    @ObservedObject private var loginItem = LoginItem.shared
    @ObservedObject private var updates = UpdateChecker.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Section {
                Toggle("Open at Login", isOn: Binding(get: { loginItem.isEnabled },
                                                      set: { loginItem.set($0) }))
                Text("SNAP starts when you log in, so the menu bar monitor and the network change log are always running.")
                    .settingsNote()
            }
            Section {
                Toggle("Check for updates automatically", isOn: Binding(get: { updates.autoCheck },
                                                                         set: { updates.setAutoCheck($0) }))
                Text("Once a day, SNAP asks GitHub whether there's a newer version. It never downloads or installs anything on its own. Each check sends GitHub your IP address and SNAP's version.")
                    .settingsNote()
                HStack {
                    if updates.isChecking {
                        ProgressView().controlSize(.small)
                        Text("Checking…").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Check Now") { updates.checkNow() }
                        .disabled(updates.isChecking)
                }
            }
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Quick Tour")
                        Text("A short look at the Dashboard, the tools, themes, and shortcuts.")
                            .settingsNote()
                    }
                    Spacer()
                    Button("Show Quick Tour") { showQuickTour() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 340)
    }

    /// Like Help > Quick Tour…, from Settings: the tour opens over the main
    /// window, which comes forward (or opens again if it was closed).
    private func showQuickTour() {
        if !MainWindowTracker.bringToFront() {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: SNAPApp.mainWindowID)
        }
        OnboardingManager.shared.show()
    }
}

// MARK: - Appearance

private struct AppearanceSettingsPane: View {
    private var mgr = ThemeManager.shared
    private let groups = ["Built-in", "Developer", "Themed", "E-ink"]
    private let columns = [GridItem(.adaptive(minimum: 128, maximum: 160), spacing: 14)]

    var body: some View {
        Form {
            ForEach(groups, id: \.self) { group in
                Section(group) {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                        ForEach(Theme.all.filter { $0.group == group }) { theme in
                            ThemeSwatch(theme: theme, selected: theme.id == mgr.current.id) {
                                mgr.select(theme)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            Section {
                Text("You can also choose a theme from the Appearance menu.")
                    .settingsNote()
            }
        }
        .formStyle(.grouped)
        .frame(height: 560)
    }
}

/// A small picture of a theme: its window, sidebar, a card, text, and accents.
private struct ThemeSwatch: View {
    let theme: Theme
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                preview
                    .frame(height: 66)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(selected ? Color.accentColor : theme.border,
                                          lineWidth: selected ? 3 : 1)
                    )
                HStack(spacing: 4) {
                    Text(theme.name)
                        .font(.caption)
                        .lineLimit(1)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(selected ? "\(theme.name) (current theme)" : "Use \(theme.name)")
    }

    private var preview: some View {
        HStack(spacing: 0) {
            theme.bg1.frame(width: 22)
            VStack(alignment: .leading, spacing: 5) {
                Capsule().fill(theme.text1).frame(width: 46, height: 4)
                Capsule().fill(theme.text3).frame(width: 30, height: 3)
                RoundedRectangle(cornerRadius: 3)
                    .fill(theme.bg2)
                    .overlay(
                        HStack(spacing: 4) {
                            Circle().fill(theme.amber)
                            Circle().fill(theme.green)
                            Circle().fill(theme.blue)
                            Circle().fill(theme.red)
                        }
                        .frame(height: 7)
                        .padding(.horizontal, 6),
                        alignment: .leading
                    )
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(theme.border))
                    .frame(height: 22)
            }
            .padding(7)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(theme.bg0)
        }
    }
}

// MARK: - Alerts

private struct AlertsSettingsPane: View {
    @ObservedObject private var manager = AlertManager.shared
    @State private var notificationsBlocked = false
    @State private var confirmClear = false

    var body: some View {
        Form {
            Section {
                Toggle("Turn on alerts", isOn: $manager.notificationsEnabled)
                Text("SNAP shows a notification when a reading crosses one of the limits below. It checks them only while Bandwidth Monitor is running.")
                    .settingsNote()
                if notificationsBlocked {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                        Text("macOS is blocking notifications from SNAP, so you won't see alerts. You can allow them in System Settings.")
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Open Notification Settings") { openNotificationSettings() }
                    }
                }
            }
            Section {
                ForEach($manager.thresholds) { $t in
                    HStack(spacing: 8) {
                        Toggle(t.metric.label, isOn: $t.enabled)
                            .toggleStyle(.checkbox)
                            .frame(width: 150, alignment: .leading)
                        Spacer()
                        Text("at or above").foregroundStyle(.secondary)
                        ThresholdValueField(label: t.metric.label, value: $t.value)
                            .frame(width: 64)
                        Text(t.metric.unit)
                            .foregroundStyle(.secondary)
                            .frame(width: 22, alignment: .leading)
                        Text("for").foregroundStyle(.secondary)
                        Stepper(counted(t.consecutiveSamples, "sample", "samples"),
                                value: $t.consecutiveSamples, in: 1...10)
                            .frame(width: 118, alignment: .leading)
                    }
                    .disabled(!manager.notificationsEnabled)
                }
                HStack {
                    Text("An alert goes off when a reading stays at or above its limit for that many samples in a row. Latency, jitter, packet loss and retransmits are measured about every 3 seconds, DNS latency every 10 seconds.")
                        .settingsNote()
                    Spacer()
                    Button("Restore Defaults") { manager.resetToDefaults() }
                }
            } header: {
                Text("Limits")
            }
            Section {
                if manager.recentEvents.isEmpty {
                    Text("No alerts since SNAP opened.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(manager.recentEvents.prefix(5)) { ev in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(ev.date.formatted(date: .omitted, time: .standard))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(ev.title)
                                Text(ev.body).settingsNote()
                            }
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Clear…") { confirmClear = true }
                    }
                }
            } header: {
                Text("Recent alerts")
            }
        }
        .formStyle(.grouped)
        .frame(height: 560)
        .onChange(of: manager.thresholds) { manager.save() }
        .onChange(of: manager.notificationsEnabled) {
            manager.save()
            if manager.notificationsEnabled { manager.alertsTurnedOn() }
        }
        .task { await refreshNotificationStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshNotificationStatus() }
        }
        .alert(HistoryItem.alertEvents.clearTitle, isPresented: $confirmClear) {
            Button("Clear", role: .destructive) { AppData.live.clear(.alertEvents) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(HistoryItem.alertEvents.clearMessage + " This can't be undone.")
        }
    }

    private func refreshNotificationStatus() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        notificationsBlocked = status == .denied
    }

    private func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? "com.sevagbardakjian.snap"
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// An alert limit. Each edit is kept as you type, so clicking away or
/// closing Settings doesn't lose it (it used to need Return). Text that
/// isn't a number above 0 isn't saved, and the field goes back to the
/// saved limit when you leave it.
private struct ThresholdValueField: View {
    let label: String
    @Binding var value: Double
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $text)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .focused($focused)
            .onAppear { text = Self.format(value) }
            // The limit changes only when you finish: Return, clicking away,
            // or closing Settings. Applying each keystroke made the numbers
            // on the way (2 and 20 on the way to 200) live limits for a
            // moment, and a running monitor could alert on them.
            .onChange(of: focused) { if !focused { commit() } }
            .onSubmit { commit() }
            .onDisappear { if focused { commit() } }
            // Restore Defaults while the field isn't being edited
            .onChange(of: value) { if !focused { text = Self.format(value) } }
            .help("A number above 0")
    }

    /// Saves a valid number above 0; anything else goes back to the saved
    /// limit.
    private func commit() {
        if let v = AlertThreshold.parseValue(text), v != value { value = v }
        text = Self.format(value)
    }

    static func format(_ v: Double) -> String {
        v.formatted(.number.grouping(.never))
    }
}

// MARK: - History & Data

@MainActor
private final class HistoryDataModel: ObservableObject {
    @Published var bandwidthRows: Int?
    @Published var bandwidthBytes: Int64 = 0
    @Published var recentInputs = 0
    @Published var mapDevices: Int?
    @Published var mapDate: Date?
    @Published var retention = BandwidthRetention.current()

    func refresh() {
        if let store = BandwidthHistoryStore.existingShared {
            store.rowCount { [weak self] n in
                self?.bandwidthRows = n
                self?.bandwidthBytes = store.sizeOnDisk
            }
        } else {
            bandwidthRows = 0
            bandwidthBytes = 0
        }
        recentInputs = ToolHistory.shared.totalCount
        let scan = NetworkMapModel.savedScanSummary()
        mapDevices = scan?.devices
        mapDate = scan?.date
        retention = BandwidthRetention.current()
    }

    func setRetention(_ choice: BandwidthRetention) {
        guard choice != BandwidthRetention.current() else { return }
        BandwidthRetention.save(choice)
        // With no database yet, the store applies the choice when it opens.
        BandwidthHistoryStore.existingShared?.applyRetention(choice)
        retention = choice
        refresh()
    }
}

private struct HistoryDataSettingsPane: View {
    @StateObject private var model = HistoryDataModel()
    @ObservedObject private var speedTests = SpeedTestHistoryStore.shared
    @ObservedObject private var iperf = IperfHistoryStore.shared
    @ObservedObject private var changeLog = NetworkChangeLog.shared
    @ObservedObject private var alerts = AlertManager.shared
    @State private var pendingClear: HistoryItem?
    @State private var confirmClearHistory = false
    @State private var confirmReset = false

    var body: some View {
        Form {
            Section {
                ForEach(HistoryItem.allCases) { item in
                    row(item)
                }
            } header: {
                Text("Saved history")
            }
            Section {
                Picker("Keep bandwidth history for", selection: Binding(get: { model.retention },
                                                                        set: { model.setRetention($0) })) {
                    ForEach(BandwidthRetention.allCases) { r in Text(r.label).tag(r) }
                }
                Text("Choosing a shorter time deletes the older history right away.")
                    .settingsNote()
            }
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Clear History")
                        Text("Deletes all history and logs. Keeps your settings, layouts, favorites, saved servers, Wake-on-LAN devices, and saved passwords.")
                            .settingsNote()
                    }
                    Spacer()
                    Button("Clear History…") { confirmClearHistory = true }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Reset SNAP")
                        Text("Deletes everything SNAP has saved, including settings and saved passwords, then opens SNAP like a new install.")
                            .settingsNote()
                    }
                    Spacer()
                    Button("Reset SNAP…") { confirmReset = true }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 600)
        .onAppear { model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.refresh()
        }
        .alert(pendingClear?.clearTitle ?? "", isPresented: Binding(get: { pendingClear != nil },
                                                                     set: { if !$0 { pendingClear = nil } }),
               presenting: pendingClear) { item in
            Button("Clear", role: .destructive) {
                AppData.live.clear(item)
                model.refresh()
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text(item.clearMessage + " This can't be undone.")
        }
        .alert("Clear all history?", isPresented: $confirmClearHistory) {
            Button("Clear History", role: .destructive) {
                AppData.live.clearHistory()
                model.refresh()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AppDataText.clearHistoryMessage)
        }
        .alert("Reset SNAP?", isPresented: $confirmReset) {
            Button("Reset SNAP", role: .destructive) {
                // The only path to the real reset.
                AppData.live.resetEverything()
                AppReset.relaunch()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AppDataText.resetMessage)
        }
    }

    private func row(_ item: HistoryItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                Text(item.detail).settingsNote()
            }
            Spacer()
            Text(summary(item))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
            Button("Clear…") { pendingClear = item }
                .disabled(isEmpty(item))
        }
    }

    private func count(_ item: HistoryItem) -> Int? {
        switch item {
        case .bandwidth:      return model.bandwidthRows
        case .speedTests:     return speedTests.results.count
        case .iperf:          return iperf.entries.count
        case .changeLog:      return changeLog.entries.count
        case .alertEvents:    return alerts.recentEvents.count
        case .recentInputs:   return model.recentInputs
        case .networkMapScan: return model.mapDevices
        }
    }

    private func isEmpty(_ item: HistoryItem) -> Bool {
        if item == .networkMapScan { return model.mapDevices == nil }
        return (count(item) ?? 0) == 0
    }

    private func summary(_ item: HistoryItem) -> String {
        switch item {
        case .bandwidth:
            guard let n = model.bandwidthRows else { return "Counting…" }
            guard n > 0 else { return "Empty" }
            let size = ByteCountFormatter.string(fromByteCount: model.bandwidthBytes, countStyle: .file)
            return counted(n, "sample", "samples") + "\n" + size
        case .speedTests, .iperf:
            let n = count(item) ?? 0
            return n == 0 ? "Empty" : counted(n, "result", "results")
        case .changeLog:
            let n = count(item) ?? 0
            return n == 0 ? "Empty" : counted(n, "change", "changes")
        case .alertEvents:
            let n = count(item) ?? 0
            return n == 0 ? "None" : counted(n, "alert", "alerts")
        case .recentInputs:
            let n = count(item) ?? 0
            return n == 0 ? "Empty" : counted(n, "entry", "entries")
        case .networkMapScan:
            guard let n = model.mapDevices else { return "None" }
            let devices = counted(n, "device", "devices")
            guard let date = model.mapDate else { return devices }
            return devices + "\n" + date.formatted(date: .abbreviated, time: .omitted)
        }
    }
}

// MARK: - Saved Passwords

@MainActor
private final class SavedPasswordsModel: ObservableObject {
    @Published var uniFiHost: String?
    @Published var uniFiUser: String?
    @Published var uniFiRemember = false
    @Published var pinnedHosts: [String] = []
    @Published var snmpAccounts: [String] = []
    @Published var boardAccount: String?

    var hasUniFiLogin: Bool { uniFiHost != nil || uniFiUser != nil || uniFiRemember }
    var hasSNMP: Bool { !snmpAccounts.isEmpty || boardAccount != nil }

    func refresh() {
        let d = UserDefaults.standard
        uniFiHost = d.string(forKey: UniFiSettings.hostKey).flatMap { $0.isEmpty ? nil : $0 }
        uniFiUser = d.string(forKey: UniFiSettings.userKey).flatMap { $0.isEmpty ? nil : $0 }
        uniFiRemember = d.bool(forKey: UniFiSettings.rememberKey)
        pinnedHosts = UniFiCertPins.pinnedHosts().keys.sorted()
        snmpAccounts = SNMPCommunityStore.savedAccounts
        boardAccount = SNMPCommunityStore.boardCopyAccount
    }

    func forgetUniFiLogin() {
        AppData.live.forgetUniFiLogin()
        NotificationCenter.default.post(name: UniFiSettings.loginForgotten, object: nil)
        refresh()
    }

    func forgetPinnedCertificates() {
        UniFiCertPins.forgetAll()
        refresh()
    }

    func forgetSNMP(_ account: String) {
        if let (host, port) = SNMPCommunityStore.split(account: account) {
            SNMPCommunityStore.forget(host: host, port: port)
        }
        refresh()
    }

    /// The Status Board's copy. Unpinning also stops the SNMP Watch tile,
    /// which can't watch without it.
    func forgetBoardCopy() {
        if SNMPBoardWatch.shared.target != nil {
            SNMPBoardWatch.shared.unpin()
        } else {
            SNMPCommunityStore.forgetForBoard()
        }
        refresh()
    }

    func forgetAllSNMP() {
        SNMPCommunityStore.forgetAll()
        if SNMPBoardWatch.shared.target != nil { SNMPBoardWatch.shared.unpin() }
        refresh()
    }
}

private struct SavedPasswordsSettingsPane: View {
    @StateObject private var model = SavedPasswordsModel()
    @State private var confirmUniFi = false
    @State private var confirmPins = false
    @State private var confirmAllSNMP = false

    var body: some View {
        Form {
            Section {
                if model.hasUniFiLogin {
                    LabeledContent("Controller", value: model.uniFiHost ?? "None")
                    LabeledContent("Username", value: model.uniFiUser ?? "None")
                    LabeledContent("Password", value: model.uniFiRemember ? "Saved in your Keychain" : "Not saved")
                    HStack {
                        Spacer()
                        Button("Forget…") { confirmUniFi = true }
                    }
                } else {
                    Text("No saved login.").foregroundStyle(.secondary)
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Trusted certificates")
                        Text(model.pinnedHosts.isEmpty
                             ? "None yet. SNAP asks the first time a controller shows a certificate macOS doesn't trust."
                             : model.pinnedHosts.joined(separator: ", "))
                            .settingsNote()
                    }
                    Spacer()
                    Text(model.pinnedHosts.count.formatted())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button("Forget…") { confirmPins = true }
                        .disabled(model.pinnedHosts.isEmpty)
                }
            } header: {
                Text("UniFi controller")
            }
            Section {
                if !model.hasSNMP {
                    Text("No community strings saved.").foregroundStyle(.secondary)
                }
                ForEach(model.snmpAccounts, id: \.self) { account in
                    HStack {
                        Text(account)
                        Spacer()
                        Button("Forget") { model.forgetSNMP(account) }
                    }
                }
                if let board = model.boardAccount {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(board)
                            Text("The Status Board's SNMP Watch tile. Forgetting it stops the tile.")
                                .settingsNote()
                        }
                        Spacer()
                        Button("Forget") { model.forgetBoardCopy() }
                    }
                }
                HStack {
                    Text("Saved when you tick Remember in the SNMP tool, or pin a device to the Status Board.")
                        .settingsNote()
                    Spacer()
                    Button("Forget All…") { confirmAllSNMP = true }
                        .disabled(!model.hasSNMP)
                }
            } header: {
                Text("SNMP community strings")
            }
            Section {
                Text("Passwords and community strings are kept in your login Keychain. SNAP never shows them here.")
                    .settingsNote()
            }
        }
        .formStyle(.grouped)
        .frame(height: 500)
        .onAppear { model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.refresh()
        }
        .alert("Forget the saved UniFi login?", isPresented: $confirmUniFi) {
            Button("Forget", role: .destructive) { model.forgetUniFiLogin() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the controller address, the username, and any UniFi password saved in your Keychain. Trusted certificates stay. This can't be undone.")
        }
        .alert("Forget trusted certificates?", isPresented: $confirmPins) {
            Button("Forget", role: .destructive) { model.forgetPinnedCertificates() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This forgets the certificates you trusted for \(counted(model.pinnedHosts.count, "controller", "controllers")). The next time you connect, SNAP shows the certificate and asks you to trust it again.")
        }
        .alert("Forget all SNMP community strings?", isPresented: $confirmAllSNMP) {
            Button("Forget All", role: .destructive) { model.forgetAllSNMP() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every community string SNAP saved in your Keychain, including the Status Board's, and stops the SNMP Watch tile. This can't be undone.")
        }
    }
}

// MARK: - Layout

private struct LayoutSettingsPane: View {
    @State private var confirmDashboard = false
    @State private var confirmBoard = false

    private var dashboardDefaults: String {
        DashboardLayout.defaultLayout.compactMap { DashCardSpec.spec(for: $0)?.title }
            .joined(separator: ", ")
    }

    private var boardDefaults: String {
        StatusBoardLayout.defaultLayout.map(\.title).joined(separator: ", ")
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Dashboard")
                        Text("Puts back the cards SNAP starts with.").settingsNote()
                    }
                    Spacer()
                    Button("Reset Dashboard…") { confirmDashboard = true }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Status Board")
                        Text("Puts back the one board SNAP starts with.").settingsNote()
                    }
                    Spacer()
                    Button("Reset Status Board…") { confirmBoard = true }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 220)
        .alert("Reset the Dashboard?", isPresented: $confirmDashboard) {
            Button("Reset Dashboard", role: .destructive) { DashboardLayout.shared.reset() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The Dashboard goes back to these cards: \(dashboardDefaults). Cards you added are removed.")
        }
        .alert("Reset the Status Board?", isPresented: $confirmBoard) {
            Button("Reset Status Board", role: .destructive) { StatusBoardLayout.shared.reset() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The Status Board goes back to one board, Home, with these tiles: \(boardDefaults). Your other boards and the tiles you added are removed, and rotation turns off.")
        }
    }
}
