// AppData.swift
// SNAP: What SNAP saves, and the code that clears it (v1.6.0)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Settings > History & Data and Settings > Saved Passwords delete things
// through `AppData`, which holds every store it can touch: the preferences,
// the Application Support folder, the Keychain, and the history objects.
// The app uses `AppData.live`. Tests build their own from a
// UserDefaults(suiteName:), a temporary folder, and a fake Keychain, so they
// never touch SNAP's real preferences, files, or Keychain items.
//
// `AppData.live` is only built by the confirmed buttons in Settings. Reset
// SNAP's relaunch is in `AppReset.relaunch()`, which only the confirmed
// Reset SNAP button calls.

import Foundation
import AppKit
import Security

// MARK: - Keychain

/// Deletes SNAP's Keychain items. The app uses `KeychainCleaner`; tests use
/// a fake that records what it was asked to delete.
protocol KeychainCleaning {
    /// Deletes every generic password saved under `service`.
    func deleteAll(service: String)
}

struct KeychainCleaner: KeychainCleaning {
    func deleteAll(service: String) {
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        // The login keychain can delete one match per call, so repeat until
        // nothing is left (bounded, in case an item can't be deleted).
        for _ in 0..<200 {
            guard SecItemDelete(query as CFDictionary) == errSecSuccess else { break }
        }
    }
}

enum SNAPKeychain {
    /// Every Keychain service SNAP saves under, current and before 1.5.7.
    static let uniFiServices = [UniFiKeychain.service, UniFiKeychain.legacyService]
    static let snmpServices = [SNMPCommunityStore.Backend.keychainService,
                               SNMPCommunityStore.Backend.legacyKeychainService]
    static var allServices: [String] { uniFiServices + snmpServices }
}

// MARK: - History stores

/// One row in Settings > History & Data.
enum HistoryItem: String, CaseIterable, Identifiable {
    case bandwidth, speedTests, iperf, changeLog, alertEvents, recentInputs, networkMapScan

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bandwidth:      return "Bandwidth history"
        case .speedTests:     return "Speed Test history"
        case .iperf:          return "iPerf3 history"
        case .changeLog:      return "Network change log"
        case .alertEvents:    return "Alert events"
        case .recentInputs:   return "Recent inputs"
        case .networkMapScan: return "Last Network Map scan"
        }
    }

    /// One short line under the title.
    var detail: String {
        switch self {
        case .bandwidth:      return "Saved while Bandwidth Monitor runs."
        case .speedTests:     return "Your last 100 internet speed tests."
        case .iperf:          return "Your last 100 iPerf3 tests."
        case .changeLog:      return "When your Mac's network changed."
        case .alertEvents:    return "Alerts since SNAP opened. They aren't saved when SNAP quits."
        case .recentInputs:   return "The hosts and addresses you typed in each tool."
        case .networkMapScan: return "The devices the last scan found."
        }
    }

    /// The title of one Clear…'s confirmation.
    var clearTitle: String {
        switch self {
        case .bandwidth:      return "Clear bandwidth history?"
        case .speedTests:     return "Clear Speed Test history?"
        case .iperf:          return "Clear iPerf3 history?"
        case .changeLog:      return "Clear the network change log?"
        case .alertEvents:    return "Clear alert events?"
        case .recentInputs:   return "Clear recent inputs?"
        case .networkMapScan: return "Clear the last Network Map scan?"
        }
    }

    /// What one Clear… removes, for its confirmation.
    var clearMessage: String {
        switch self {
        case .bandwidth:      return "This deletes the saved bandwidth history for every interface."
        case .speedTests:     return "This deletes every saved Speed Test result."
        case .iperf:          return "This deletes every saved iPerf3 result. Saved iPerf3 servers stay."
        case .changeLog:      return "This deletes every entry in the network change log."
        case .alertEvents:    return "This deletes the list of alerts since SNAP opened. Your alert settings stay."
        case .recentInputs:   return "This deletes the recent inputs in every tool. Favorites stay."
        case .networkMapScan: return "This deletes the saved Network Map scan. A map that's open keeps showing it until you scan again."
        }
    }
}

// MARK: - The stores

@MainActor
struct AppData {
    var defaults: UserDefaults
    /// The preferences domain Reset SNAP removes: SNAP's bundle identifier,
    /// or a test suite's name.
    var domainName: String
    /// ~/Library/Application Support/SNAP, or a test folder.
    var supportDirectory: URL
    var keychain: any KeychainCleaning
    /// nil when there's no bandwidth database yet. A closure, so building
    /// `live` doesn't create the database just to find it empty.
    var bandwidth: () -> BandwidthHistoryStore?
    var speedTests: SpeedTestHistoryStore
    var iperf: IperfHistoryStore
    var changeLog: NetworkChangeLog
    var alerts: AlertManager
    var toolHistory: ToolHistory
    /// The widgets' snapshot (nil without a team, and in tests). Reset SNAP
    /// removes it.
    var widgetStore: WidgetSnapshotStore? = nil

    /// The real stores. Only built when the person confirms a Clear,
    /// Forget, or Reset in Settings.
    static var live: AppData {
        AppData(defaults: .standard,
                domainName: Bundle.main.bundleIdentifier ?? "com.sevagbardakjian.snap",
                supportDirectory: BandwidthHistoryStore.defaultFile.deletingLastPathComponent(),
                keychain: KeychainCleaner(),
                bandwidth: { BandwidthHistoryStore.existingShared },
                speedTests: .shared,
                iperf: .shared,
                changeLog: .shared,
                alerts: .shared,
                toolHistory: .shared,
                widgetStore: .shared)
    }

    // MARK: Clear History

    func clear(_ item: HistoryItem) {
        switch item {
        case .bandwidth:      bandwidth()?.clearAll()
        case .speedTests:     speedTests.clear()
        case .iperf:          iperf.clear()
        case .changeLog:      changeLog.clear()
        case .alertEvents:    alerts.clearEvents()
        case .recentInputs:   toolHistory.clearAll()
        case .networkMapScan: defaults.removeObject(forKey: NetworkMapModel.lastScanKey)
        }
    }

    /// Deletes every history and log. Keeps settings, layouts, favorites,
    /// saved servers, Wake-on-LAN devices, and saved passwords.
    func clearHistory() {
        for item in HistoryItem.allCases { clear(item) }
    }

    // MARK: Saved passwords

    /// Forgets the UniFi tool's saved login: the controller address, the
    /// username, the Remember setting, and every saved UniFi password.
    /// Pinned certificates stay.
    func forgetUniFiLogin() {
        for service in SNAPKeychain.uniFiServices { keychain.deleteAll(service: service) }
        for key in [UniFiSettings.hostKey, UniFiSettings.userKey, UniFiSettings.rememberKey] {
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: Reset SNAP

    /// Deletes everything SNAP saved: every Keychain item, the whole
    /// preferences domain, and the Application Support folder. The caller
    /// relaunches SNAP right after (`AppReset.relaunch()`), so nothing
    /// still in memory is saved again.
    func resetEverything() {
        // Empty what's in memory first, so a change logged before SNAP quits
        // can't write the old entries back. The bandwidth database is left
        // to the folder removal below: clearing it runs in the background
        // and could recreate files while the folder is being deleted.
        for item in HistoryItem.allCases where item != .bandwidth { clear(item) }
        for service in SNAPKeychain.allServices { keychain.deleteAll(service: service) }
        defaults.removePersistentDomain(forName: domainName)
        try? FileManager.default.removeItem(at: supportDirectory)
        if let widgetStore {
            try? FileManager.default.removeItem(at: widgetStore.snapshotURL)
            try? FileManager.default.removeItem(at: widgetStore.requestURL)
            try? FileManager.default.removeItem(at: widgetStore.speedTestStatusURL)
        }
    }
}

// MARK: - What the confirmations list

enum AppDataText {
    /// Clear History's confirmation.
    static var clearHistoryMessage: String {
        "This deletes:\n"
            + HistoryItem.allCases.map { "• \($0.title)" }.joined(separator: "\n")
            + "\n\nYour settings, layouts, favorites, saved servers, Wake-on-LAN devices, and saved passwords stay. This can't be undone."
    }

    /// What Reset SNAP deletes, in the order its confirmation lists it.
    static let resetItems = [
        "All history and logs",
        "Your settings, including the theme, alert limits, and update checks",
        "Dashboard and Status Board layouts",
        "Favorites, saved iPerf3 servers, and Wake-on-LAN devices",
        "The saved UniFi login and trusted certificates",
        "Saved SNMP community strings, including the Status Board's",
    ]

    /// Reset SNAP's confirmation.
    static var resetMessage: String {
        "This deletes everything SNAP has saved on this Mac:\n"
            + resetItems.map { "• \($0)" }.joined(separator: "\n")
            + "\n\nThen SNAP quits and opens again with the Quick Tour, like a new install. Open at Login and the permissions you gave SNAP in System Settings don't change. This can't be undone."
    }
}

// MARK: - Relaunch

enum AppReset {
    /// Quits SNAP and opens it again once it has quit. Only the confirmed
    /// Reset SNAP button calls this, right after `resetEverything()`.
    @MainActor
    static func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Waits for this process to exit, then opens the app. The PID and
        // path are passed as arguments, never pasted into the script.
        task.arguments = ["-c",
                          "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$2\"",
                          "snap-relaunch",
                          String(ProcessInfo.processInfo.processIdentifier),
                          Bundle.main.bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }
}

// MARK: - Settings panes

/// The Settings window's panes. The selected one is saved, so a link
/// elsewhere (Bandwidth Monitor's Alert Settings…) can choose it before
/// opening Settings.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general, appearance, alerts, data, passwords, layout

    static let key = "com.sevagbardakjian.snap.settings.pane"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general:    return "General"
        case .appearance: return "Appearance"
        case .alerts:     return "Alerts"
        case .data:       return "History & Data"
        case .passwords:  return "Saved Passwords"
        case .layout:     return "Layout"
        }
    }

    var symbol: String {
        switch self {
        case .general:    return "gearshape"
        case .appearance: return "paintpalette"
        case .alerts:     return "bell.badge"
        case .data:       return "clock.arrow.circlepath"
        case .passwords:  return "key"
        case .layout:     return "square.grid.2x2"
        }
    }

    /// The saved pane, or General when there's none.
    static func stored(_ defaults: UserDefaults = .standard) -> SettingsPane {
        defaults.string(forKey: key).flatMap(SettingsPane.init(rawValue:)) ?? .general
    }

    static func select(_ pane: SettingsPane, _ defaults: UserDefaults = .standard) {
        defaults.set(pane.rawValue, forKey: key)
    }
}

// MARK: - SNMP accounts

extension SNMPCommunityStore {
    /// Splits a "host:port" account back into its parts. The port is after
    /// the last colon, so IPv6 hosts keep theirs.
    static func split(account: String) -> (host: String, port: UInt16)? {
        guard let i = account.lastIndex(of: ":"),
              let port = UInt16(account[account.index(after: i)...]) else { return nil }
        let host = String(account[..<i])
        return host.isEmpty ? nil : (host, port)
    }
}
