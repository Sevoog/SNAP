// Fixes160L5Tests.swift
// SNAP: Tests for the 1.6.0 Bandwidth Monitor, history, Alerts and Interface Stats fixes
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Bandwidth history is pruned while the monitor writes and gives the space
// back, waits for another copy of SNAP, and says why a write failed. DNS
// latency is timed against the DNS server and a failure is its own reading.
// The retransmit rate waits for enough packets. Alert limits must be above
// 0, and permission is asked only when alerts are used. Interface Stats
// adds error counts without overflow. Databases live in memory or in a
// temporary folder; nothing touches the network, real preferences, or posts
// a real notification.

import XCTest
import SQLite3
@testable import SNAP

private func sample(_ date: Date, iface: String = "test0") -> HistorySample {
    HistorySample(ts: date, iface: iface, rxBps: 1000, txBps: 500, latencyMs: 10, jitterMs: 1,
                  lossPct: 0, retransmitPct: 0, dnsLatencyMs: 20, quality: 90)
}

// MARK: - Bandwidth history: pruning, space, busy, write failures

final class BandwidthHistoryMaintenanceTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SNAPL5Tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testOldRowsArePrunedWhileTheMonitorWrites() {
        let store = BandwidthHistoryStore(file: nil, retention: .week)
        let now = Date()
        store.insert(sample(now.addingTimeInterval(-10 * 86_400)), now: now)
        XCTAssertEqual(store.rowCount(), 1, "the store just pruned at open, so none is due yet")
        store.insert(sample(now), now: now.addingTimeInterval(BandwidthHistoryStore.pruneInterval + 1))
        XCTAssertEqual(store.rowCount(), 1, "an hour later the 10-day-old row is gone")
    }

    func testNewFileGivesFreedSpaceBack() {
        let file = folder.appendingPathComponent("bandwidth.sqlite")
        let store = BandwidthHistoryStore(file: file, retention: .week)
        XCTAssertEqual(store.storageStats().autoVacuum, 2, "a new file uses incremental vacuum")
        let old = Date().addingTimeInterval(-10 * 86_400)
        for i in 0..<3_000 { store.insert(sample(old.addingTimeInterval(Double(i)))) }
        let before = store.storageStats().pages
        store.applyRetention(.week)
        let after = store.storageStats()
        XCTAssertEqual(store.rowCount(), 0)
        XCTAssertEqual(after.freePages, 0, "freed pages went back to the disk")
        XCTAssertLessThan(after.pages, before)
    }

    func testOldFileIsSwitchedToIncrementalVacuumOnceItsWorthIt() throws {
        let file = folder.appendingPathComponent("legacy.sqlite")
        // A file as SNAP made it before 1.6.0: no auto-vacuum
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &raw), SQLITE_OK)
        let old = Date().addingTimeInterval(-20 * 86_400).timeIntervalSince1970
        let setup = """
        CREATE TABLE samples (ts REAL NOT NULL, iface TEXT NOT NULL, rx_bps REAL NOT NULL,
            tx_bps REAL NOT NULL, lat_ms REAL, jit_ms REAL, loss_pct REAL, retx_pct REAL,
            dns_ms REAL, quality INTEGER);
        WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < 120000)
        INSERT INTO samples SELECT \(old) + i, 'test0', 1000, 500, 10, 1, 0, 0, 20, 90 FROM n;
        """
        XCTAssertEqual(sqlite3_exec(raw, setup, nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)

        let store = BandwidthHistoryStore(file: file, retention: .week)
        let stats = store.storageStats()
        XCTAssertEqual(store.rowCount(), 0)
        XCTAssertEqual(stats.autoVacuum, 2, "converted by the one VACUUM")
        XCTAssertEqual(stats.freePages, 0)
        XCTAssertLessThan(store.sizeOnDisk, 1_048_576, "the file and its -wal shrank")
    }

    func testFullVacuumOnlyWhenEnoughIsFree() {
        XCTAssertFalse(BandwidthHistoryStore.worthVacuuming(pages: 0, freePages: 0, pageSize: 4096))
        XCTAssertFalse(BandwidthHistoryStore.worthVacuuming(pages: 100, freePages: 90, pageSize: 4096),
                       "under 4 MB to gain")
        XCTAssertFalse(BandwidthHistoryStore.worthVacuuming(pages: 100_000, freePages: 2_000, pageSize: 4096),
                       "under a quarter free")
        XCTAssertTrue(BandwidthHistoryStore.worthVacuuming(pages: 100_000, freePages: 30_000, pageSize: 4096))
    }

    func testWriteWaitsForAnotherCopyOfSNAP() {
        let file = folder.appendingPathComponent("shared.sqlite")
        let store = BandwidthHistoryStore(file: file, retention: .month)
        XCTAssertEqual(store.rowCount(), 0)
        // Another connection (the other copy of SNAP) holds the write lock for a moment
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &other), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        store.insert(sample(Date()))
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(sqlite3_exec(other, "COMMIT", nil, nil, nil), SQLITE_OK)
        sqlite3_close(other)
        XCTAssertEqual(store.rowCount(), 1, "the write waited instead of being dropped")
        let problem = expectation(description: "no write problem")
        store.currentWriteProblem { XCTAssertNil($0); problem.fulfill() }
        wait(for: [problem], timeout: 2)
    }

    func testWriteProblemsInWords() {
        XCTAssertNil(BandwidthHistoryStore.writeProblem(for: SQLITE_DONE))
        XCTAssertNil(BandwidthHistoryStore.writeProblem(for: SQLITE_OK))
        XCTAssertEqual(BandwidthHistoryStore.writeProblem(for: SQLITE_FULL), "the disk is full")
        XCTAssertEqual(BandwidthHistoryStore.writeProblem(for: SQLITE_BUSY),
                       "another copy of SNAP is using the history file")
        XCTAssertEqual(BandwidthHistoryStore.writeProblem(for: SQLITE_READONLY),
                       "SNAP can't write to the history file")
        // An extended code reads as its primary code
        XCTAssertEqual(BandwidthHistoryStore.writeProblem(for: SQLITE_IOERR | (4 << 8)),
                       "the disk reported an error")
        XCTAssertNotNil(BandwidthHistoryStore.writeProblem(for: SQLITE_MISMATCH))
    }
}

// MARK: - DNS latency

final class DNSLatencyProbeTests: XCTestCase {
    func testAsksTheFirstIPv4DNSServer() {
        XCTAssertEqual(DNSLatencyProbe.server(from: ["2001:db8::53", "192.0.2.53", "198.51.100.53"]),
                       "192.0.2.53")
        XCTAssertNil(DNSLatencyProbe.server(from: ["2001:db8::53"]))
        XCTAssertNil(DNSLatencyProbe.server(from: []))
    }

    func testAnswerFromTheServer() {
        var asked: [String] = []
        let r = DNSLatencyProbe.measure(resolvers: ["192.0.2.53"],
                                        ask: { asked.append($0); return 12 },
                                        system: { XCTFail("not used"); return nil })
        XCTAssertEqual(r, .answered(ms: 12, server: "192.0.2.53"))
        XCTAssertEqual(asked, ["192.0.2.53"])
    }

    func testFailureIsItsOwnReading() {
        let r = DNSLatencyProbe.measure(resolvers: ["192.0.2.53"], ask: { _ in nil }, system: { 5 })
        XCTAssertEqual(r, .failed(server: "192.0.2.53"), "a failed lookup isn't 'no data'")
    }

    func testNoIPv4ServerFallsBackToMacOS() {
        XCTAssertEqual(DNSLatencyProbe.measure(resolvers: ["2001:db8::53"], ask: { _ in 1 }, system: { 7 }),
                       .answered(ms: 7, server: nil))
        XCTAssertEqual(DNSLatencyProbe.measure(resolvers: [], ask: { _ in 1 }, system: { nil }),
                       .failed(server: nil))
    }
}

// MARK: - Retransmit rate, interface picker, latency colours

final class BandwidthMonitorL5Tests: XCTestCase {
    func testRetransmitRateWaitsForEnoughPackets() {
        let min = BandwidthMonitor.minimumSentForRetransmitRate
        XCTAssertNil(BandwidthMonitor.retransmitRate(retransmits: 1, sent: 20),
                     "1 of 20 used to read as 5% and set off the 2% alert")
        XCTAssertNil(BandwidthMonitor.retransmitRate(retransmits: 0, sent: min - 1))
        XCTAssertEqual(BandwidthMonitor.retransmitRate(retransmits: 0, sent: min), 0)
        XCTAssertEqual(BandwidthMonitor.retransmitRate(retransmits: 30, sent: 2_000) ?? -1, 1.5, accuracy: 1e-9)
        XCTAssertEqual(BandwidthMonitor.retransmitRate(retransmits: 5_000, sent: 2_000), 100, "capped")
    }

    func testPickerKeepsTheSelectedInterface() {
        XCTAssertEqual(BandwidthMonitor.pickerInterfaces(available: ["test0", "test1"], selected: "test1"),
                       ["test0", "test1"])
        XCTAssertEqual(BandwidthMonitor.pickerInterfaces(available: ["test0"], selected: "test9"),
                       ["test0", "test9"], "an interface that went away still shows as selected")
    }

    func testInterfaceListWatcherReadsTheList() {
        let w = InterfaceListWatcher()
        XCTAssertEqual(w.names, BandwidthMonitor.availableInterfaces())
        w.reload()
        XCTAssertFalse(w.names.isEmpty)
    }

    func testLatencyPointColours() {
        XCTAssertEqual(BandwidthMonitorView.latencyPointColor(20), .green)
        XCTAssertEqual(BandwidthMonitorView.latencyPointColor(100), .yellow)
        XCTAssertEqual(BandwidthMonitorView.latencyPointColor(200), .red)
    }
}

// MARK: - Alerts

@MainActor
final class AlertsL5Tests: XCTestCase {
    private let suite = "com.sevagbardakjian.snap.tests.alertsL5"
    private var defaults: UserDefaults!
    private var asks = 0
    private var delivered: [String] = []

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        asks = 0
        delivered = []
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func manager() -> AlertManager {
        AlertManager(defaults: defaults, asksPermission: true,
                     deliver: { [weak self] in self?.delivered.append($0.identifier) },
                     askPermission: { [weak self] then in self?.asks += 1; then() })
    }

    func testOpeningAlertsDoesNotAskForPermission() {
        let m = manager()
        _ = m.recentEvents   // what the Dashboard and Status Board cards read
        XCTAssertEqual(asks, 0)
    }

    func testAsksRightBeforeTheFirstNotification() {
        let m = manager()
        m.thresholds = [AlertThreshold(metric: .latencyMs, value: 100, consecutiveSamples: 1)]
        m.evaluate([.latencyMs: 50])
        XCTAssertEqual(asks, 0)
        m.evaluate([.latencyMs: 500])
        XCTAssertEqual(asks, 1)
        XCTAssertEqual(delivered.count, 1, "delivered once permission was asked")
    }

    func testTurningAlertsOnAsks() {
        manager().alertsTurnedOn()
        XCTAssertEqual(asks, 1)
    }

    func testZeroOrNegativeLimitsNeverFire() {
        let m = manager()
        m.thresholds = [AlertThreshold(metric: .latencyMs, value: 0, consecutiveSamples: 1),
                        AlertThreshold(metric: .jitterMs, value: -5, consecutiveSamples: 1)]
        m.evaluate([.latencyMs: 0, .jitterMs: 0])
        XCTAssertTrue(m.recentEvents.isEmpty)
        XCTAssertTrue(delivered.isEmpty)
    }

    func testTypedLimitsMustBeNumbersAboveZero() {
        let us = Locale(identifier: "en_US")
        XCTAssertEqual(AlertThreshold.parseValue("150", locale: us), 150)
        XCTAssertEqual(AlertThreshold.parseValue(" 2.5 ", locale: us), 2.5)
        XCTAssertEqual(AlertThreshold.parseValue("1,500", locale: us), 1_500)
        XCTAssertEqual(AlertThreshold.parseValue("2,5", locale: Locale(identifier: "de_DE")), 2.5)
        XCTAssertNil(AlertThreshold.parseValue("0", locale: us))
        XCTAssertNil(AlertThreshold.parseValue("-10", locale: us))
        XCTAssertNil(AlertThreshold.parseValue("", locale: us))
        XCTAssertNil(AlertThreshold.parseValue("abc", locale: us))
        XCTAssertNil(AlertThreshold.parseValue("inf", locale: us))
    }
}

// MARK: - Interface Stats errors

final class InterfaceErrorCountTests: XCTestCase {
    func testErrorTotalDoesNotOverflow() {
        var i = InterfaceInfo(name: "test0", displayName: "Test", ipv4: [], ipv6: [],
                              macAddress: "00:00:5e:00:53:01", isUp: true, flags: "UP")
        i.traffic = InterfaceTrafficCounters(rxBytes: 0, txBytes: 0, rxPackets: 0, txPackets: 0,
                                             rxErrors: .max, txErrors: .max, rxDropped: 0)
        XCTAssertEqual(i.totalErrorCount, UInt64(UInt32.max) * 2, "used to trap in UInt32")
        i.traffic = nil
        XCTAssertEqual(i.totalErrorCount, 0)
    }
}

/// Review fix: a database that can't be opened shows "History isn't being
/// saved" instead of dropping every sample without a word.
final class BandwidthHistoryOpenFailureTests: XCTestCase {
    func testUnopenableDatabaseReportsAWriteProblem() {
        // A path under /dev/null can never be created
        let store = BandwidthHistoryStore(file: URL(fileURLWithPath: "/dev/null/snap-test/bandwidth.sqlite"),
                                          retention: .month)
        store.insert(HistorySample(ts: Date(), iface: "en0", rxBps: 1, txBps: 1,
                                   latencyMs: nil, jitterMs: nil, lossPct: nil,
                                   retransmitPct: nil, dnsLatencyMs: nil, quality: nil))
        let done = expectation(description: "problem reported")
        store.currentWriteProblem { problem in
            XCTAssertNotNil(problem)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }
}
