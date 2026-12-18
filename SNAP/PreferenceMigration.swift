// PreferenceMigration.swift
// SNAP: Moves preferences off the old com.bardaklabs.snap names (v1.5.9)
// and off the names that never had a prefix (v1.6.0)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Up to 1.5.8, most preferences (theme, favorites, layouts, input history,
// the Quick Tour flag, SNMP hosts) were saved under "com.bardaklabs.snap.*"
// keys. They now use "com.sevagbardakjian.snap.*", like the Keychain items
// renamed in 1.5.7. This runs at launch, before anything reads them: each old
// key is copied to its new name and then removed. A value already saved
// under the new name is kept. Running it again finds nothing to move.
//
// A few keys never had the old prefix, so 1.5.9 left them alone: alert
// thresholds, whether alert notifications are on, the last Network Map scan,
// Speed Test and iPerf3 history, and the UniFi controller settings. From
// 1.6.0 they move the same way, to the names in `renamedKeys`.
//
// Older SNAP versions read only the old names, so going back to an earlier
// version after this runs starts those settings fresh.

import Foundation

enum PreferenceMigration {
    static let oldPrefix = "com.bardaklabs.snap."
    static let newPrefix = "com.sevagbardakjian.snap."

    /// Keys without the old prefix, and their new names (v1.6.0).
    static let renamedKeys: [String: String] = [
        "snap.alertThresholds.v1":           AlertManager.Keys.thresholds,
        "snap.alertNotificationsEnabled.v1": AlertManager.Keys.notificationsEnabled,
        "snap.networkMap.lastScan.v1":       NetworkMapModel.lastScanKey,
        "snap_speed_history":                SpeedTestHistoryStore.defaultKey,
        "snap_iperf_history":                IperfHistoryStore.defaultKey,
        "unifi.host":                        UniFiSettings.hostKey,
        "unifi.user":                        UniFiSettings.userKey,
        "unifi.remember":                    UniFiSettings.rememberKey,
        "unifi.certPins":                    UniFiCertPins.key,
    ]

    /// Returns how many keys moved.
    @discardableResult
    static func run(_ defaults: UserDefaults = .standard) -> Int {
        var moved = 0
        for (key, value) in defaults.dictionaryRepresentation() {
            let newKey: String
            if key.hasPrefix(oldPrefix) {
                newKey = newPrefix + key.dropFirst(oldPrefix.count)
            } else if let renamed = renamedKeys[key] {
                newKey = renamed
            } else {
                continue
            }
            if defaults.object(forKey: newKey) == nil {
                defaults.set(value, forKey: newKey)
                moved += 1
            }
            defaults.removeObject(forKey: key)
        }
        return moved
    }
}
