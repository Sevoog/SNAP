// SettingsTests.swift
// SNAP: Tests for the Settings window's logic (v1.6.0)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Everything here uses its own UserDefaults suite, a temporary folder, and a
// fake Keychain. Nothing reads or writes SNAP's real preferences, its
// Application Support folder, or the Keychain, and AppData.live is never built.

import XCTest
@testable import SNAP

/// Records which services it was asked to empty, instead of touching the Keychain.
final class FakeKeychain: KeychainCleaning {
    private(set) var deleted: [String] = []
    func deleteAll(service: String) { deleted.append(service) }
}

private func sample(_ date: Date) -> HistorySample {
    HistorySample(ts: date, iface: "en0", rxBps: 1000, txBps: 500, latencyMs: 10, jitterMs: 1,
                  lossPct: 0, retransmitPct: 0, dnsLatencyMs: 20, quality: 90)
}

/// A fresh suite and temporary folder per test, removed afterward.
class SettingsTestCase: XCTestCase {
    let suite = "com.sevagbardakjian.snap.tests.settings"
    var defaults: UserDefaults!
    var folder: URL!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SNAPSettingsTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }
}

// MARK: - Bandwidth retention

final class BandwidthRetentionTests: SettingsTestCase {

    func test_choices_andTheDefault() {
        XCTAssertEqual(BandwidthRetention.allCases.map(\.days), [7, 30, 90])
        XCTAssertEqual(BandwidthRetention.current(defaults), .month, "30 days, the old fixed value")
        BandwidthRetention.save(.week, defaults)
        XCTAssertEqual(BandwidthRetention.current(defaults), .week)
        XCTAssertEqual(defaults.integer(forKey: BandwidthRetention.key), 7)
        defaults.set(45, forKey: BandwidthRetention.key)
        XCTAssertEqual(BandwidthRetention.current(defaults), .month, "not a choice: back to 30 days")
        XCTAssertTrue(BandwidthRetention.key.hasPrefix(PreferenceMigration.newPrefix))
        XCTAssertEqual(BandwidthRetention.quarter.seconds, 90 * 86_400)
        XCTAssertEqual(BandwidthRetention.week.label, "7 days")
    }

    func test_changingTheChoice_deletesOlderRows() {
        let now = Date()
        let store = BandwidthHistoryStore(file: nil, retention: .quarter)
        for days in [100.0, 60, 20, 3] { store.insert(sample(now.addingTimeInterval(-days * 86_400))) }
        XCTAssertEqual(store.rowCount(), 4)
        store.applyRetention(.quarter, now: now)
        XCTAssertEqual(store.rowCount(), 3)
        store.applyRetention(.month, now: now)
        XCTAssertEqual(store.rowCount(), 2)
        store.applyRetention(.week, now: now)
        XCTAssertEqual(store.rowCount(), 1)
        // Going back to a longer choice can't bring rows back.
        store.applyRetention(.quarter, now: now)
        XCTAssertEqual(store.rowCount(), 1)
    }

    func test_openingTheStore_appliesTheChoice() {
        let file = folder.appendingPathComponent("SNAP/bandwidth.sqlite")
        let now = Date()
        do {
            let store = BandwidthHistoryStore(file: file, retention: .quarter)
            store.insert(sample(now.addingTimeInterval(-10 * 86_400)))
            store.insert(sample(now.addingTimeInterval(-86_400)))
            XCTAssertEqual(store.rowCount(), 2)
            XCTAssertGreaterThan(store.sizeOnDisk, 0)
        }
        XCTAssertEqual(BandwidthHistoryStore(file: file, retention: .month).rowCount(), 2)
        XCTAssertEqual(BandwidthHistoryStore(file: file, retention: .week).rowCount(), 1)
    }

    func test_inMemoryStore_hasNoFile() {
        let store = BandwidthHistoryStore(file: nil, retention: .month)
        store.insert(sample(Date()))
        XCTAssertEqual(store.rowCount(), 1)
        XCTAssertNil(store.file)
        XCTAssertEqual(store.sizeOnDisk, 0)
    }

    func test_rowCountCompletion_comesBackOnTheMainThread() {
        let store = BandwidthHistoryStore(file: nil, retention: .month)
        store.insert(sample(Date()))
        let done = expectation(description: "count")
        store.rowCount { n in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(n, 1)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }
}

// MARK: - Clear History and Reset SNAP

@MainActor
final class AppDataTests: SettingsTestCase {

    private var keychain: FakeKeychain!
    private var data: AppData!
    private var bandwidthStore: BandwidthHistoryStore!

    /// Preferences Clear History must keep, with made-up values.
    private var keptKeys: [String: Any] {
        [
            "com.sevagbardakjian.snap.theme.v1": "nord",
            "com.sevagbardakjian.snap.favorites.v1": Data([1]),
            "com.sevagbardakjian.snap.dashboardLayout.v1": ["ping"],
            "com.sevagbardakjian.snap.statusboardLayout.v1": ["wifi"],
            IperfServerStore.savedKey: Data([2]),
            IperfServerStore.lastKey: ["host": "10.0.0.2", "port": "5201"],
            WOLDeviceStore.devicesKey: Data([3]),
            SNMPCommunityStore.Backend.rememberedHostsKey: ["switch:161"],
            SNMPCommunityStore.Backend.boardHostKey: "switch:161",
            SNMPBoardWatchEnvironment.targetKey: Data([4]),
            UniFiSettings.hostKey: "https://192.168.1.1",
            UniFiSettings.userKey: "admin",
            UniFiSettings.rememberKey: true,
            UniFiCertPins.key: ["192.168.1.1:443": "AA:BB"],
            AlertManager.Keys.thresholds: Data([5]),
            AlertManager.Keys.notificationsEnabled: false,
            UpdateChecker.Keys.autoCheck: true,
            BandwidthRetention.key: 90,
            SettingsPane.key: "alerts",
            "com.sevagbardakjian.snap.didOnboard.v1": true,
        ]
    }

    /// Each test calls this first. (XCTest's setUp isn't on the main actor.)
    private func prepare() {
        keychain = FakeKeychain()
        let support = folder.appendingPathComponent("SNAP", isDirectory: true)
        let bandwidth = BandwidthHistoryStore(file: support.appendingPathComponent("bandwidth.sqlite"), retention: .month)
        bandwidthStore = bandwidth
        data = AppData(defaults: defaults,
                       domainName: suite,
                       supportDirectory: support,
                       keychain: keychain,
                       bandwidth: { bandwidth },
                       speedTests: SpeedTestHistoryStore(defaults: defaults),
                       iperf: IperfHistoryStore(defaults: defaults),
                       changeLog: NetworkChangeLog(file: support.appendingPathComponent("network-changes.json")),
                       alerts: AlertManager(defaults: defaults, asksPermission: false),
                       toolHistory: ToolHistory(defaults: defaults))
        for (k, v) in keptKeys { defaults.set(v, forKey: k) }
        seedHistory()
    }

    private func seedHistory() {
        bandwidthStore.insert(sample(Date()))
        data.speedTests.add(SpeedResult(date: Date(), download: 500, upload: 50, ping: 9, jitter: 1,
                                        provider: "Cloudflare", testSize: "25 MB"))
        data.iperf.add(IperfHistoryEntry(date: Date(), server: "10.0.0.2", port: "5201", direction: .upload,
                                         streams: 1, seconds: 10, receiverBps: 9e8))
        data.changeLog.record(NetworkSnapshot(interface: "en0", address: "192.168.1.20", router: "192.168.1.1"))
        data.alerts.recentEvents = [AlertEvent(date: Date(), title: "Latency threshold exceeded", body: "",
                                               metric: .latencyMs, value: 200)]
        data.toolHistory.add(.ping, "1.1.1.1")
        data.toolHistory.add(.snmp, "switch.local")
        defaults.set(Data(#"{"scannedAt":1,"devices":[{"ip":"192.168.1.1"}]}"#.utf8), forKey: NetworkMapModel.lastScanKey)
    }

    private func assertHistoryIsEmpty(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(bandwidthStore.rowCount(), 0, file: file, line: line)
        XCTAssertTrue(data.speedTests.results.isEmpty, file: file, line: line)
        XCTAssertTrue(data.iperf.entries.isEmpty, file: file, line: line)
        XCTAssertTrue(data.changeLog.entries.isEmpty, file: file, line: line)
        XCTAssertTrue(data.alerts.recentEvents.isEmpty, file: file, line: line)
        XCTAssertEqual(data.toolHistory.totalCount, 0, file: file, line: line)
        for key in [SpeedTestHistoryStore.defaultKey, IperfHistoryStore.defaultKey, NetworkMapModel.lastScanKey,
                    ToolHistory.prefix + "ping", ToolHistory.prefix + "snmp"] {
            XCTAssertNil(defaults.object(forKey: key), key, file: file, line: line)
        }
    }

    func test_seededStores_haveSomethingToClear() {
        prepare()
        XCTAssertEqual(bandwidthStore.rowCount(), 1)
        XCTAssertEqual(data.speedTests.results.count, 1)
        XCTAssertEqual(data.iperf.entries.count, 1)
        XCTAssertEqual(data.changeLog.entries.count, 1)
        XCTAssertEqual(data.toolHistory.totalCount, 2)
        XCTAssertEqual(NetworkMapModel.savedScanSummary(defaults)?.devices, 1)
    }

    func test_clearHistory_deletesEveryHistory_andKeepsEverythingElse() {
        prepare()
        data.clearHistory()
        assertHistoryIsEmpty()
        XCTAssertTrue(NetworkChangeLog(file: folder.appendingPathComponent("SNAP/network-changes.json")).entries.isEmpty)
        XCTAssertNil(NetworkMapModel.savedScanSummary(defaults))
        for key in keptKeys.keys {
            XCTAssertNotNil(defaults.object(forKey: key), "Clear History kept \(key)")
        }
        XCTAssertTrue(keychain.deleted.isEmpty, "Clear History never touches the Keychain")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("SNAP").path))
    }

    func test_clearOneItem_leavesTheOthers() {
        prepare()
        data.clear(.speedTests)
        XCTAssertTrue(data.speedTests.results.isEmpty)
        XCTAssertEqual(data.iperf.entries.count, 1)
        XCTAssertEqual(data.toolHistory.totalCount, 2)
        XCTAssertEqual(bandwidthStore.rowCount(), 1)

        data.clear(.networkMapScan)
        XCTAssertNil(defaults.object(forKey: NetworkMapModel.lastScanKey))
        XCTAssertEqual(data.changeLog.entries.count, 1)

        data.clear(.bandwidth)
        XCTAssertEqual(bandwidthStore.rowCount(), 0)
        XCTAssertEqual(data.iperf.entries.count, 1)
    }

    func test_resetEverything_deletesPreferencesFilesAndKeychainItems() {
        prepare()
        let support = folder.appendingPathComponent("SNAP")
        try? Data("x".utf8).write(to: support.appendingPathComponent("other.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: support.appendingPathComponent("bandwidth.sqlite").path))

        data.resetEverything()

        XCTAssertFalse(FileManager.default.fileExists(atPath: support.path), "the Application Support folder is gone")
        XCTAssertTrue((defaults.persistentDomain(forName: suite) ?? [:]).isEmpty, "the preferences domain is empty")
        for key in keptKeys.keys {
            XCTAssertNil(defaults.object(forKey: key), "Reset SNAP deleted \(key)")
        }
        XCTAssertEqual(Set(keychain.deleted), Set(SNAPKeychain.allServices))
        XCTAssertEqual(Set(SNAPKeychain.allServices), [
            "com.sevagbardakjian.snap.unifi", "com.bardaklabs.snap.unifi",
            "com.sevagbardakjian.snap.snmp.community", "com.bardaklabs.snap.snmp.community",
        ])
        XCTAssertTrue(data.speedTests.results.isEmpty)
        XCTAssertTrue(data.changeLog.entries.isEmpty)
    }

    func test_forgetUniFiLogin_keepsCertificatesAndEverythingElse() {
        prepare()
        data.forgetUniFiLogin()
        XCTAssertNil(defaults.object(forKey: UniFiSettings.hostKey))
        XCTAssertNil(defaults.object(forKey: UniFiSettings.userKey))
        XCTAssertNil(defaults.object(forKey: UniFiSettings.rememberKey))
        XCTAssertEqual(UniFiCertPins.pinnedHosts(defaults), ["192.168.1.1:443": "AA:BB"])
        XCTAssertEqual(Set(keychain.deleted), Set(SNAPKeychain.uniFiServices))
        XCTAssertEqual(data.speedTests.results.count, 1)
        XCTAssertNotNil(defaults.object(forKey: SNMPCommunityStore.Backend.rememberedHostsKey))
    }

    func test_forgetPinnedCertificates() {
        prepare()
        XCTAssertEqual(UniFiCertPins.pinnedHosts(defaults).count, 1)
        UniFiCertPins.forgetAll(defaults)
        XCTAssertTrue(UniFiCertPins.pinnedHosts(defaults).isEmpty)
        XCTAssertNotNil(defaults.object(forKey: UniFiSettings.hostKey))
    }

    func test_liveFolder_isSNAPsApplicationSupportFolder() {
        prepare()
        let dir = BandwidthHistoryStore.defaultFile.deletingLastPathComponent()
        XCTAssertEqual(dir.lastPathComponent, "SNAP")
        XCTAssertEqual(dir.deletingLastPathComponent().lastPathComponent, "Application Support")
        XCTAssertNil(BandwidthHistoryStore.shared.file, "the test host keeps bandwidth history in memory")
    }
}

// MARK: - What the confirmations say

final class AppDataTextTests: XCTestCase {

    func test_clearHistoryMessage_listsEveryStore_andWhatStays() {
        let text = AppDataText.clearHistoryMessage
        for item in HistoryItem.allCases { XCTAssertTrue(text.contains(item.title), item.title) }
        for kept in ["settings", "layouts", "favorites", "saved servers", "Wake-on-LAN devices", "saved passwords"] {
            XCTAssertTrue(text.contains(kept), kept)
        }
        XCTAssertTrue(text.contains("can't be undone"))
    }

    func test_resetMessage_listsWhatGoes() {
        let text = AppDataText.resetMessage
        for item in AppDataText.resetItems { XCTAssertTrue(text.contains(item), item) }
        XCTAssertTrue(text.contains("Quick Tour"))
        XCTAssertTrue(text.contains("can't be undone"))
    }

    func test_eachItem_hasItsOwnConfirmation() {
        XCTAssertEqual(Set(HistoryItem.allCases.map(\.clearTitle)).count, HistoryItem.allCases.count)
        for item in HistoryItem.allCases {
            XCTAssertTrue(item.clearTitle.hasSuffix("?"))
            XCTAssertFalse(item.clearMessage.isEmpty)
        }
    }

    /// No em or en dashes in anything the Settings window shows.
    func test_copy_hasNoDashes() {
        var all = [AppDataText.clearHistoryMessage, AppDataText.resetMessage]
        all += HistoryItem.allCases.flatMap { [$0.title, $0.detail, $0.clearTitle, $0.clearMessage] }
        all += SettingsPane.allCases.map(\.title)
        for s in all {
            XCTAssertFalse(s.contains("\u{2014}") || s.contains("\u{2013}"), s)
        }
    }
}

// MARK: - Settings panes

final class SettingsPaneTests: SettingsTestCase {

    func test_selectedPane_isRemembered() {
        XCTAssertEqual(SettingsPane.stored(defaults), .general, "General when nothing is saved")
        SettingsPane.select(.alerts, defaults)
        XCTAssertEqual(SettingsPane.stored(defaults), .alerts)
        XCTAssertEqual(defaults.string(forKey: SettingsPane.key), "alerts")
        defaults.set("old-pane", forKey: SettingsPane.key)
        XCTAssertEqual(SettingsPane.stored(defaults), .general, "an unknown pane falls back to General")
    }

    func test_panes_inOrder() {
        XCTAssertEqual(SettingsPane.allCases.map(\.title),
                       ["General", "Appearance", "Alerts", "History & Data", "Saved Passwords", "Layout"])
        XCTAssertTrue(SettingsPane.key.hasPrefix(PreferenceMigration.newPrefix))
    }

    @MainActor
    func test_autoCheckFromSettings_countsAsTheAnswer() {
        defaults.set(true, forKey: UpdateChecker.Keys.autoCheck)
        let checker = UpdateChecker(defaults: defaults, currentVersion: "1.6.0")
        XCTAssertTrue(checker.autoCheck)
        XCTAssertFalse(checker.hasAskedAboutAutoCheck)
        checker.setAutoCheck(false)
        XCTAssertFalse(checker.autoCheck)
        XCTAssertFalse(defaults.bool(forKey: UpdateChecker.Keys.autoCheck))
        XCTAssertTrue(checker.hasAskedAboutAutoCheck, "the one-time question isn't asked after this")
    }

    func test_snmpAccount_splitsAtTheLastColon() {
        XCTAssertEqual(SNMPCommunityStore.split(account: "switch-1.local:161")?.host, "switch-1.local")
        XCTAssertEqual(SNMPCommunityStore.split(account: "switch-1.local:161")?.port, 161)
        XCTAssertEqual(SNMPCommunityStore.split(account: "fe80::1:1161")?.host, "fe80::1")
        XCTAssertEqual(SNMPCommunityStore.split(account: "fe80::1:1161")?.port, 1161)
        XCTAssertNil(SNMPCommunityStore.split(account: "switch"))
        XCTAssertNil(SNMPCommunityStore.split(account: ":161"))
        XCTAssertNil(SNMPCommunityStore.split(account: "switch:snmp"))
        // Round trip with the store's own account names.
        let a = SNMPCommunityStore.account(host: " Switch-1.local ", port: 161)!
        XCTAssertEqual(SNMPCommunityStore.split(account: a)?.host, "switch-1.local")
    }
}

// MARK: - Preference names (1.6.0 migration)

@MainActor
final class UnprefixedKeyMigrationTests: SettingsTestCase {

    private var oldValues: [String: Any] {
        [
            "snap.alertThresholds.v1": Data([1, 2]),
            "snap.alertNotificationsEnabled.v1": false,
            "snap.networkMap.lastScan.v1": Data([3]),
            "snap_speed_history": Data([4]),
            "snap_iperf_history": Data([5]),
            "unifi.host": "https://192.168.1.1",
            "unifi.user": "admin",
            "unifi.remember": true,
            "unifi.certPins": ["192.168.1.1:443": "AA:BB"],
        ]
    }

    func test_movesEveryUnprefixedKey_keepingValuesAndTypes() {
        for (k, v) in oldValues { defaults.set(v, forKey: k) }
        XCTAssertEqual(PreferenceMigration.run(defaults), oldValues.count)
        for old in oldValues.keys {
            XCTAssertNil(defaults.object(forKey: old), old)
        }
        XCTAssertEqual(defaults.data(forKey: AlertManager.Keys.thresholds), Data([1, 2]))
        XCTAssertEqual(defaults.object(forKey: AlertManager.Keys.notificationsEnabled) as? Bool, false)
        XCTAssertEqual(defaults.data(forKey: NetworkMapModel.lastScanKey), Data([3]))
        XCTAssertEqual(defaults.data(forKey: SpeedTestHistoryStore.defaultKey), Data([4]))
        XCTAssertEqual(defaults.data(forKey: IperfHistoryStore.defaultKey), Data([5]))
        XCTAssertEqual(defaults.string(forKey: UniFiSettings.hostKey), "https://192.168.1.1")
        XCTAssertEqual(defaults.string(forKey: UniFiSettings.userKey), "admin")
        XCTAssertTrue(defaults.bool(forKey: UniFiSettings.rememberKey))
        XCTAssertEqual(UniFiCertPins.pinnedHosts(defaults), ["192.168.1.1:443": "AA:BB"])
    }

    func test_existingNewValueWins_andRunningAgainMovesNothing() {
        defaults.set("https://10.0.0.1", forKey: UniFiSettings.hostKey)
        defaults.set("https://192.168.1.1", forKey: "unifi.host")
        XCTAssertEqual(PreferenceMigration.run(defaults), 0)
        XCTAssertEqual(defaults.string(forKey: UniFiSettings.hostKey), "https://10.0.0.1")
        XCTAssertNil(defaults.object(forKey: "unifi.host"))
        XCTAssertEqual(PreferenceMigration.run(defaults), 0)
    }

    func test_oldPrefixAndUnprefixedKeys_moveTogether() {
        defaults.set("midnight", forKey: "com.bardaklabs.snap.theme.v1")
        defaults.set("admin", forKey: "unifi.user")
        defaults.set("untouched", forKey: "someOtherApp.setting")
        XCTAssertEqual(PreferenceMigration.run(defaults), 2)
        XCTAssertEqual(defaults.string(forKey: "com.sevagbardakjian.snap.theme.v1"), "midnight")
        XCTAssertEqual(defaults.string(forKey: UniFiSettings.userKey), "admin")
        XCTAssertEqual(defaults.string(forKey: "someOtherApp.setting"), "untouched")
    }

    func test_newNames_useTheNewPrefix_andAreDistinct() {
        let names = Array(PreferenceMigration.renamedKeys.values)
        for n in names { XCTAssertTrue(n.hasPrefix(PreferenceMigration.newPrefix), n) }
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertEqual(Set(PreferenceMigration.renamedKeys.keys), Set(oldValues.keys))
    }

    /// After the move, the stores read what was saved under the old names.
    func test_storesRead_whatWasMoved() throws {
        let thresholds = [AlertThreshold(metric: .jitterMs, value: 12, consecutiveSamples: 4)]
        defaults.set(try JSONEncoder().encode(thresholds), forKey: "snap.alertThresholds.v1")
        defaults.set(false, forKey: "snap.alertNotificationsEnabled.v1")
        let speed = [SpeedResult(date: Date(timeIntervalSince1970: 5), download: 100, upload: 10, ping: 8,
                                 jitter: 1, provider: "Cloudflare", testSize: "25 MB")]
        defaults.set(try JSONEncoder().encode(speed), forKey: "snap_speed_history")
        let iperf = [IperfHistoryEntry(date: Date(timeIntervalSince1970: 6), server: "10.0.0.2", port: "5201",
                                       direction: .download, streams: 2, seconds: 10, receiverBps: 1e9)]
        defaults.set(try JSONEncoder().encode(iperf), forKey: "snap_iperf_history")
        defaults.set(Data(#"{"scannedAt":7,"devices":[{"ip":"192.168.1.1"},{"ip":"192.168.1.2"}]}"#.utf8),
                     forKey: "snap.networkMap.lastScan.v1")

        PreferenceMigration.run(defaults)

        let alerts = AlertManager(defaults: defaults, asksPermission: false)
        XCTAssertEqual(alerts.thresholds.map(\.value), [12])
        XCTAssertFalse(alerts.notificationsEnabled)
        XCTAssertEqual(SpeedTestHistoryStore(defaults: defaults).results.first?.download, 100)
        XCTAssertEqual(IperfHistoryStore(defaults: defaults).entries, iperf)
        let scan = try XCTUnwrap(NetworkMapModel.savedScanSummary(defaults))
        XCTAssertEqual(scan.devices, 2)
        XCTAssertEqual(scan.date, Date(timeIntervalSince1970: 7))
    }

    func test_alertManager_savesUnderTheNewNames() {
        let alerts = AlertManager(defaults: defaults, asksPermission: false)
        alerts.notificationsEnabled = false
        alerts.save()
        XCTAssertNotNil(defaults.data(forKey: AlertManager.Keys.thresholds))
        XCTAssertEqual(defaults.object(forKey: AlertManager.Keys.notificationsEnabled) as? Bool, false)
        XCTAssertNil(defaults.object(forKey: "snap.alertThresholds.v1"))
    }
}
