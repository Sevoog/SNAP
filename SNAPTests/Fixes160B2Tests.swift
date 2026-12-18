// Fixes160B2Tests.swift
// SNAP: Tests for the 1.6.0 Bandwidth Monitor, Speed Test and Alerts fixes
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// The interface picker is locked while monitoring, the Speed Test's
// live line is paced and measures only recent bytes, each alert reading
// counts once, and alert banners show while SNAP is in front. Nothing here
// touches the network, real preferences or posts a real notification.

import XCTest
import UserNotifications
@testable import SNAP

// MARK: - Bandwidth Monitor interface switch

final class BandwidthInterfaceSwitchTests: XCTestCase {
    /// A monitor that says it's running without starting any timers or probes.
    /// The interface names don't exist, so no real counters are read.
    private func runningMonitor() -> BandwidthMonitor {
        let m = BandwidthMonitor()
        m.selectedInterface = "test0"
        m.isRunning = true
        m.peakRx = 9_000; m.peakTx = 8_000
        m.totalRx = 7_000; m.totalTx = 6_000
        m.currentRx = 5_000; m.currentTx = 4_000
        m.sessionSeconds = 42
        m.samples = [BandwidthSample(time: Date(), rxBps: 1, txBps: 2, interface: "test0")]
        return m
    }

    func testPickerIsLockedWhileRunning() {
        let m = runningMonitor()
        XCTAssertFalse(m.canChooseInterface)
        XCTAssertEqual(BandwidthMonitor.interfaceLockedHelp,
                       "Stop the monitor to choose another interface")
    }

    func testPickerIsUnlockedWhenStopped() {
        let m = runningMonitor()
        m.isRunning = false
        XCTAssertTrue(m.canChooseInterface)
        XCTAssertTrue(BandwidthMonitor().canChooseInterface, "a new monitor isn't running")
    }

    func testChangingTheInterfaceNoLongerRestartsReadings() {
        // The picker is locked while running; the model no longer restarts
        // the readings when the selection changes.
        let m = runningMonitor()
        m.selectedInterface = "test1"
        XCTAssertEqual(m.peakRx, 9_000)
        XCTAssertEqual(m.totalTx, 6_000)
        XCTAssertEqual(m.sessionSeconds, 42)
        XCTAssertEqual(m.samples.count, 1)
        XCTAssertTrue(m.isRunning)
    }

    func testSwitchingWhileStoppedKeepsLastSession() {
        let m = runningMonitor()
        m.isRunning = false
        m.selectedInterface = "test1"
        XCTAssertEqual(m.selectedInterface, "test1")
        XCTAssertEqual(m.peakRx, 9_000, "the last session's numbers stay on screen until Start")
        XCTAssertEqual(m.sessionSeconds, 42)
    }
}

// MARK: - Speed Test live line

final class LiveRateSamplerTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)

    func testGivesAtMostOneReadingPerInterval() {
        var s = LiveRateSampler(start: t0, interval: 0.125)
        var readings = 0
        // 1,024 reads of 64 KB spread over one second (times exact in binary)
        for i in 1...1_024 {
            if s.add(65_536, at: t0.addingTimeInterval(Double(i) / 1_024)) != nil { readings += 1 }
        }
        XCTAssertEqual(readings, 8)
    }

    func testReadingIsTheSpeedOverThatStretchOnly() {
        var s = LiveRateSampler(start: t0, interval: 0.1)
        // 100 Mbps for the first stretch: 1.25 MB in 0.1 s
        XCTAssertNil(s.add(625_000, at: t0.addingTimeInterval(0.05)))
        let first = s.add(625_000, at: t0.addingTimeInterval(0.1))
        XCTAssertEqual(first ?? 0, 100, accuracy: 0.001)
        // A second chunk at the same speed reads the same, not the whole
        // test's bytes over the new chunk's time (which read 2x and more)
        let second = s.add(1_250_000, at: t0.addingTimeInterval(0.2))
        XCTAssertEqual(second ?? 0, 100, accuracy: 0.001)
    }

    func testSlowReadsStillGiveEveryReading() {
        var s = LiveRateSampler(start: t0, interval: 0.1)
        // A 1 MB upload request that took half a second: 16 Mbps
        let r = s.add(1_000_000, at: t0.addingTimeInterval(0.5))
        XCTAssertEqual(r ?? 0, 16, accuracy: 0.001)
    }

    func testDefaultIsAboutTenReadingsASecond() {
        XCTAssertEqual(LiveRateSampler.defaultInterval, 0.1, accuracy: 0.0001)
    }
}

// MARK: - Speed Test cancel

final class TransferCancellerTests: XCTestCase {
    func testStopBeforeTheTaskStartsCancelsItWhenTracked() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let c = TransferCanceller()
        c.cancel()
        // Never resumed, so nothing is sent
        let task = session.dataTask(with: URL(string: "https://example.com/")!)
        c.track(task)
        XCTAssertTrue([.canceling, .completed].contains(task.state))
    }

    func testStopCancelsTheTrackedTask() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let c = TransferCanceller()
        let task = session.dataTask(with: URL(string: "https://example.com/")!)
        c.track(task)
        XCTAssertEqual(task.state, .suspended)
        c.cancel()
        XCTAssertTrue([.canceling, .completed].contains(task.state))
    }
}

// MARK: - Alerts count each reading once

@MainActor
final class AlertReadingCountTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var delivered: [UNNotificationRequest] = []

    override func setUp() async throws {
        suite = "snap.tests.fixes160b2.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        delivered = []
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func manager() -> AlertManager {
        let m = AlertManager(defaults: defaults, asksPermission: false) { [weak self] in
            self?.delivered.append($0)
        }
        m.thresholds = [AlertThreshold(metric: .latencyMs, value: 150, consecutiveSamples: 3),
                        AlertThreshold(metric: .dnsLatencyMs, value: 250, consecutiveSamples: 2)]
        return m
    }

    func testOneBadLatencyReadingDoesNotFire() {
        let m = manager()
        m.evaluate(BandwidthMonitor.alertSnapshot(BandwidthMonitor.latencyRoundMetrics,
                                                  latencyMs: 400, jitterMs: 0, packetLoss: 0,
                                                  retransmitRate: 0, dnsLatencyMs: 0))
        // DNS readings in between don't count toward latency
        for _ in 0..<5 {
            m.evaluate(BandwidthMonitor.alertSnapshot(BandwidthMonitor.dnsMetrics,
                                                      latencyMs: 400, jitterMs: 0, packetLoss: 0,
                                                      retransmitRate: 0, dnsLatencyMs: 10))
        }
        XCTAssertTrue(m.recentEvents.isEmpty)
        XCTAssertTrue(delivered.isEmpty)
    }

    func testThreeBadLatencyRoundsFireOnce() {
        let m = manager()
        for _ in 0..<3 {
            m.evaluate(BandwidthMonitor.alertSnapshot(BandwidthMonitor.latencyRoundMetrics,
                                                      latencyMs: 400, jitterMs: 0, packetLoss: 0,
                                                      retransmitRate: 0, dnsLatencyMs: 900))
        }
        XCTAssertEqual(m.recentEvents.map(\.metric), [.latencyMs],
                       "the stale DNS value in the round's snapshot isn't checked")
        XCTAssertEqual(delivered.count, 1)
    }

    func testSnapshotHoldsOnlyTheMeasuredMetrics() {
        let round = BandwidthMonitor.alertSnapshot(BandwidthMonitor.latencyRoundMetrics,
                                                   latencyMs: 1, jitterMs: 2, packetLoss: 3,
                                                   retransmitRate: 4, dnsLatencyMs: 5)
        XCTAssertEqual(round, [.latencyMs: 1, .jitterMs: 2, .packetLoss: 3, .retransmitRate: 4])
        let dns = BandwidthMonitor.alertSnapshot(BandwidthMonitor.dnsMetrics,
                                                 latencyMs: 1, jitterMs: 2, packetLoss: 3,
                                                 retransmitRate: 4, dnsLatencyMs: 5)
        XCTAssertEqual(dns, [.dnsLatencyMs: 5])
    }

    func testEveryMetricIsMeasuredSomewhere() {
        let all = BandwidthMonitor.latencyRoundMetrics + BandwidthMonitor.dnsMetrics
        XCTAssertEqual(Set(all), Set(AlertMetric.allCases))
        XCTAssertEqual(all.count, AlertMetric.allCases.count, "each metric in one group only")
    }
}

// MARK: - Alert banners while SNAP is in front

final class AlertPresenterTests: XCTestCase {
    func testForegroundAlertsShowAsBanners() {
        let o = AlertNotificationPresenter.foregroundOptions
        XCTAssertTrue(o.contains(.banner))
        XCTAssertTrue(o.contains(.list))
        XCTAssertTrue(o.contains(.sound))
    }

    func testPresenterIsTheNotificationDelegate() {
        // The test host is SNAP, which sets the delegate at launch
        XCTAssertTrue(UNUserNotificationCenter.current().delegate === AlertNotificationPresenter.shared)
    }
}
