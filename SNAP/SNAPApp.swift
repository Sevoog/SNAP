// SNAPApp.swift
// SNAP — Advanced Network Analysis Platform for macOS
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import SwiftUI
import AppKit
import CoreLocation
import UserNotifications

// Single source of truth for the version shown anywhere in the UI —
// reads MARKETING_VERSION via Info.plist, so a bump in the project
// settings propagates everywhere (the menu bar and session reports
// once shipped a stale hardcoded "v1.2.4").
enum AppInfo {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"

    /// True when SNAP is the host app for its unit tests. Launch prompts
    /// (What's new, the update question) must not run then: they'd block the
    /// test run and write to the real app's preferences.
    static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
}

@main
struct SNAPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @ObservedObject private var updates = UpdateChecker.shared

    /// The main window's scene, so Settings can open it again for the Quick Tour.
    static let mainWindowID = "main"

    init() {
        // Before anything reads a preference. The test host leaves the real
        // preferences alone; PreferenceMigrationTests use their own suite.
        if !AppInfo.isRunningTests { PreferenceMigration.run() }
    }

    var body: some Scene {
        WindowGroup(id: Self.mainWindowID) {
            ContentView()
                .frame(minWidth: 900, idealWidth: 1100, minHeight: 620, idealHeight: 720)
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About SNAP") {
                    appDelegate.showAbout()
                }
                // The "update available" sheet shows in the main window.
                MainWindowCommand("Check for Updates…") { _ in
                    updates.checkNow()
                }
                .disabled(updates.isChecking)
                // Settings… (⌘,) comes from the Settings scene below. Open at
                // Login and automatic update checks are in its General pane.
            }
            // SNAP has one main window. File > New Window (⌘N) is replaced,
            // because a second window ran a second copy of the Dashboard's
            // polling and showed every dialog twice.
            CommandGroup(replacing: .newItem) {
                MainWindowCommand("Save Session Report…",
                                  shortcut: KeyboardShortcut("r", modifiers: [.command, .shift])) { wasOpen in
                    // An open window handles the request. A window opened
                    // just now isn't listening yet, and the save panel
                    // doesn't need it.
                    if wasOpen {
                        NotificationCenter.default.post(name: .exportSessionReport, object: nil)
                    } else {
                        SessionReporter.writeReport()
                    }
                }
            }
            CommandGroup(before: .windowList) {
                Button("Network Change Log") {
                    NetworkChangeLogWindow.shared.open()
                }
                Divider()
            }
            CommandGroup(replacing: .help) {
                Button("SNAP Help") {
                    if let url = URL(string: "https://github.com/Sevoog/SNAP") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .keyboardShortcut("?", modifiers: .command)
            }
            CommandGroup(after: .help) {
                MainWindowCommand("Quick Tour…") { _ in
                    OnboardingManager.shared.show()
                }
                Divider()
                Button("Report a Bug…") {
                    if let url = IssueReport.url(template: "bug_report.yml") { NSWorkspace.shared.open(url) }
                }
                Button("Suggest a Feature…") {
                    if let url = IssueReport.url(template: "feature_request.yml") { NSWorkspace.shared.open(url) }
                }
            }
            CommandMenu("Appearance") {
                let grouped = Dictionary(grouping: Theme.all, by: \.group)
                ForEach(["Built-in", "Developer", "Themed", "E-ink"], id: \.self) { group in
                    if let themes = grouped[group] {
                        Section(group) {
                            ForEach(themes) { theme in
                                Button(theme.name) {
                                    ThemeManager.shared.select(theme)
                                }
                            }
                        }
                    }
                }
            }
        }

        Settings {
            SettingsView()
        }

        MenuBarExtra {
            MenuBarView()
        } label: {
            MenuBarLabel()
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - App Delegate
class AppDelegate: NSObject, NSApplicationDelegate, CLLocationManagerDelegate {
    // Strong reference required — CLLocationManager deallocates if stored as local var
    private var locationManager: CLLocationManager?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // No window tabs: "Show Tab Bar" and the tab bar's + button would
        // open a second main window.
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // Show alert banners even while SNAP is the frontmost app
        UNUserNotificationCenter.current().delegate = AlertNotificationPresenter.shared
        ThemeManager.shared.applyAppearance()  // light/dark AppKit chrome to match the theme
        requestLocationPermission()
        _ = MenuBarMonitor.shared  // start background bandwidth sampling immediately
        OUIDatabase.preload()      // warm the 39k-entry IEEE registry off-thread
        if !AppInfo.isRunningTests { NetworkChangeLog.shared.start() }
        WidgetFeed.shared.start()  // desktop widgets; a no-op in tests and builds with no team
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    // MARK: Location permission
    private func requestLocationPermission() {
        let lm = CLLocationManager()
        lm.delegate = self
        locationManager = lm
        if lm.authorizationStatus == .notDetermined {
            lm.requestWhenInUseAuthorization()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .locationPermissionChanged, object: nil)
        }
    }

    // MARK: About panel
    func showAbout() {
        Self.makeAboutAlert().runModal()
    }

    static func makeAboutAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "SNAP"
        alert.informativeText = """
        Version \(AppInfo.version)
        Sev's Network Analysis Platform for macOS

        Created by Sevag Bardakjian
        Copyright © 2025–2026 Sevag Bardakjian

        SNAP is free software, licensed under the GNU GPL v3, and comes with ABSOLUTELY NO WARRANTY.

        Built with SwiftUI for macOS \(Bundle.main.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String ?? "14.0")+.
        Supports Intel and Apple Silicon.
        """
        alert.alertStyle = .informational
        alert.accessoryView = aboutLinks()
        alert.addButton(withTitle: "OK")
        return alert
    }

    /// Clickable links under the About text. NSAlert's informative text is
    /// plain, so they live in an accessory text view.
    static func aboutLinks() -> NSView {
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let links: [(label: String, title: String, url: String)] = [
            ("Source code and license: ", "github.com/Sevoog/SNAP", "https://github.com/Sevoog/SNAP"),
            ("Website: ", "sevag.ai", "https://sevag.ai"),
        ]
        let text = NSMutableAttributedString()
        for (i, link) in links.enumerated() {
            if i > 0 { text.append(NSAttributedString(string: "\n", attributes: [.font: font])) }
            text.append(NSAttributedString(string: link.label,
                                           attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
            if let url = URL(string: link.url) {
                text.append(NSAttributedString(string: link.title, attributes: [.font: font, .link: url]))
            }
        }
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 34))
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textStorage?.setAttributedString(text)
        return view
    }
}

/// A menu command whose result shows in the main window. With that window
/// closed (SNAP running in the menu bar), it opens the window first instead
/// of doing nothing. `action` gets whether the window was already open.
private struct MainWindowCommand: View {
    let title: String
    let shortcut: KeyboardShortcut?
    let action: (_ wasOpen: Bool) -> Void
    @Environment(\.openWindow) private var openWindow

    init(_ title: String, shortcut: KeyboardShortcut? = nil,
         action: @escaping (_ wasOpen: Bool) -> Void) {
        self.title = title
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        Button(title) {
            let wasOpen = MainWindowTracker.bringToFront()
            if !wasOpen {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: SNAPApp.mainWindowID)
            }
            action(wasOpen)
        }
        .keyboardShortcut(shortcut)
    }
}

// MARK: - Notification Names
extension Notification.Name {
    static let locationPermissionChanged = Notification.Name("locationPermissionChanged")
}

// MARK: - Menu bar label with heartbeat dot

struct MenuBarLabel: View {
    @ObservedObject private var mon = MenuBarMonitor.shared

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "network")
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
        }
        .help(tooltip)
    }

    private var dotColor: Color {
        switch mon.health {
        case .good:    return Color(red: 0.188, green: 0.820, blue: 0.345) // green
        case .warn:    return Color(red: 1.0, green: 0.584, blue: 0.0)     // amber
        case .bad:     return Color(red: 1.0, green: 0.271, blue: 0.227)   // red
        case .offline: return Color(white: 0.4)
        case .unknown: return Color(white: 0.55)
        }
    }

    /// Names the state and why, from the same model as the Status Board's
    /// Gateway Latency tile — e.g. "SNAP · Gateway unstable · Jitter 20 ms ·
    /// No packet loss (5 ms gw)".
    private var tooltip: String {
        if mon.health == .offline { return "SNAP · Offline" }
        let s = mon.latencyStats
        let why = ConnectionHealth.assess(avgMs: s.avg, jitterMs: s.jitter, lossPct: s.lossPct,
                                          samples: s.sampleCount, wifiQuality: nil,
                                          recentAlerts: 0, trailingTimeouts: s.trailingTimeouts).summary
        switch mon.gatewayState {
        case .measuring:     return "SNAP · Checking…"
        case .healthy:       return "SNAP · Network healthy · \(why) (\(latency))"
        case .slow:          return "SNAP · Gateway slow · \(why) (\(latency))"
        case .unstable:      return "SNAP · Gateway unstable · \(why) (\(latency))"
        case .degraded:      return "SNAP · Gateway degraded · \(why) (\(latency))"
        case .notResponding: return "SNAP · Router not responding"
        }
    }

    private var latency: String {
        guard let ms = mon.gatewayLatencyMs else { return "—" }
        return String(format: "%.0f ms gw", ms)
    }
}
