// WidgetSnapshotTests.swift
// SNAP: the desktop widgets' snapshot, text, empty states, reload throttle, and app group
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
@testable import SNAP

final class WidgetSnapshotTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func snapshot(at date: Date? = nil) -> WidgetSnapshot {
        var s = WidgetSnapshot(updatedAt: date ?? t0, isOnline: true, interfaceName: "en0",
                               healthGrade: "Excellent", healthSummary: "Latency stable · No packet loss")
        s.onWiFi = true
        s.wifiName = "Test Network"
        s.wifiBand = "5 GHz"
        s.wifiRSSI = -55
        s.wifiQuality = 66
        s.healthScore = 96
        s.routerLatencyMs = 3
        s.internetLatencyMs = 20
        s.internetCheckedAt = t0
        s.latencyHistory = [3, nil, 4]
        s.downMbps = 40
        s.upMbps = 5
        s.downHistory = [1, 2, 40]
        s.upHistory = [0.5, 1, 5]
        s.speedTest = .init(date: t0.addingTimeInterval(-3600), downMbps: 480, upMbps: 42, pingMs: 12)
        s.favorites = [
            .init(id: UUID(), label: "Router", state: .up, latencyMs: 2, checkedAt: t0),
            .init(id: UUID(), label: "Printer", state: .down, checkedAt: t0,
                  downSince: t0.addingTimeInterval(-300)),
        ]
        s.favoriteCount = 2
        return s
    }

    // MARK: Encode and decode

    func testRoundTrip() throws {
        let s = snapshot()
        let data = try WidgetSnapshot.encode(s)
        XCTAssertEqual(WidgetSnapshot.decode(data), s)
    }

    func testNilLatencyHistoryEntriesSurvive() throws {
        let data = try WidgetSnapshot.encode(snapshot())
        XCTAssertEqual(WidgetSnapshot.decode(data)?.latencyHistory, [3, nil, 4])
    }

    func testOtherFormatVersionIsIgnored() throws {
        var s = snapshot()
        s.version = WidgetSnapshot.formatVersion + 1
        XCTAssertNil(WidgetSnapshot.decode(try WidgetSnapshot.encode(s)))
    }

    func testGarbageDecodesToNil() {
        XCTAssertNil(WidgetSnapshot.decode(Data("not json".utf8)))
        XCTAssertNil(WidgetSnapshot.decode(Data()))
    }

    func testStoreWritesAndReadsInItsDirectory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WidgetSnapshotTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = WidgetSnapshotStore(directory: dir)
        XCTAssertNil(store.read())
        let s = snapshot()
        try store.write(s)
        XCTAssertEqual(store.read(), s)
    }

    func testRequestIsTakenOnceAndOnlyWhileFresh() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WidgetSnapshotTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = WidgetSnapshotStore(directory: dir)
        let request = WidgetRequest(action: .runSpeedTest, requestedAt: t0)
        try store.writeRequest(request)
        XCTAssertEqual(store.takeRequest(), request)
        XCTAssertNil(store.takeRequest())
        XCTAssertTrue(request.isFresh(now: t0.addingTimeInterval(30)))
        XCTAssertFalse(request.isFresh(now: t0.addingTimeInterval(61)))
        XCTAssertFalse(request.isFresh(now: t0.addingTimeInterval(-120)))
    }

    // MARK: Text

    func testUpdatedText() {
        XCTAssertEqual(WidgetText.updated(t0, now: t0), "Updated just now")
        XCTAssertEqual(WidgetText.updated(t0, now: t0.addingTimeInterval(59)), "Updated just now")
        XCTAssertEqual(WidgetText.updated(t0, now: t0.addingTimeInterval(60)), "Updated 1 min ago")
        XCTAssertEqual(WidgetText.updated(t0, now: t0.addingTimeInterval(12 * 60 + 30)), "Updated 12 min ago")
        XCTAssertEqual(WidgetText.updated(t0, now: t0.addingTimeInterval(3 * 3600)), "Updated 3 h ago")
        XCTAssertEqual(WidgetText.updated(t0, now: t0.addingTimeInterval(26 * 3600)), "Updated 1 day ago")
        XCTAssertEqual(WidgetText.updated(t0, now: t0.addingTimeInterval(72 * 3600)), "Updated 3 days ago")
        // A clock that moved back reads as just now, not a negative age.
        XCTAssertEqual(WidgetText.updated(t0, now: t0.addingTimeInterval(-300)), "Updated just now")
    }

    func testLatencyAndRateText() {
        XCTAssertEqual(WidgetText.latency(nil), "--")
        XCTAssertEqual(WidgetText.latency(0.4), "<1 ms")
        XCTAssertEqual(WidgetText.latency(12.6), "13 ms")
        XCTAssertEqual(WidgetText.mbps(0), "0")
        XCTAssertEqual(WidgetText.mbps(4.24), "4.2")
        XCTAssertEqual(WidgetText.mbps(38.4), "38")
        XCTAssertEqual(WidgetText.mbps(bytesPerSecond: 1_250_000), 10, accuracy: 0.0001)
    }

    func testNetworkText() {
        var s = snapshot()
        XCTAssertEqual(WidgetText.network(s), "Test Network, 5 GHz")
        s.wifiName = nil
        XCTAssertEqual(WidgetText.network(s), "Wi-Fi, 5 GHz")
        s.onWiFi = false
        XCTAssertEqual(WidgetText.network(s), "Ethernet")
        s.isOnline = false
        XCTAssertEqual(WidgetText.network(s), "Offline")
    }

    func testFavoriteText() {
        let up = WidgetSnapshot.FavoriteItem(id: UUID(), label: "A", state: .up, latencyMs: 8)
        XCTAssertEqual(WidgetText.favorite(up, now: t0), "8 ms")
        let down = WidgetSnapshot.FavoriteItem(id: UUID(), label: "B", state: .down,
                                               downSince: t0.addingTimeInterval(-7 * 60))
        XCTAssertEqual(WidgetText.favorite(down, now: t0), "Down 7 min")
        XCTAssertEqual(WidgetText.favorite(down, now: t0.addingTimeInterval(-7 * 60 + 10)), "Down")
        XCTAssertEqual(WidgetText.favorite(down, now: t0.addingTimeInterval(2 * 3600)), "Down 2 h")
        let unknown = WidgetSnapshot.FavoriteItem(id: UUID(), label: "C", state: .unknown)
        XCTAssertEqual(WidgetText.favorite(unknown, now: t0), "Not checked")
    }

    func testNoDashesInWidgetText() {
        let s = snapshot()
        let texts = [WidgetText.emptyTitle, WidgetText.emptyDetail, WidgetText.missing,
                     WidgetText.network(s), WidgetText.updated(t0, now: t0.addingTimeInterval(600)),
                     WidgetText.signal(rssi: -60, quality: 55)]
            + s.favorites.map { WidgetText.favorite($0, now: t0) }
        for text in texts {
            XCTAssertFalse(text.contains("\u{2014}") || text.contains("\u{2013}"), text)
        }
    }

    // MARK: Empty state

    func testEmptyStateWithoutSnapshot() {
        for kind in WidgetKind.allCases {
            XCTAssertEqual(WidgetDisplay.state(for: kind, snapshot: nil), .empty)
        }
    }

    func testNothingYetForFavoritesAndSpeedTest() {
        var s = snapshot()
        XCTAssertEqual(WidgetDisplay.state(for: .favorites, snapshot: s), .ready)
        XCTAssertEqual(WidgetDisplay.state(for: .speedTest, snapshot: s), .ready)
        s.favorites = []
        s.speedTest = nil
        if case .nothingYet = WidgetDisplay.state(for: .favorites, snapshot: s) {} else {
            XCTFail("favorites without any should say so")
        }
        if case .nothingYet = WidgetDisplay.state(for: .speedTest, snapshot: s) {} else {
            XCTFail("no speed test should say so")
        }
        XCTAssertEqual(WidgetDisplay.state(for: .overview, snapshot: s), .ready)
        XCTAssertEqual(WidgetDisplay.state(for: .connection, snapshot: s), .ready)
    }

    // MARK: Reload throttle

    func testFirstSnapshotReloadsEveryKind() {
        let throttle = WidgetReloadThrottle()
        XCTAssertEqual(throttle.due(snapshot(), now: t0), WidgetKind.allCases)
    }

    func testNoReloadWithoutSignificantChange() {
        var throttle = WidgetReloadThrottle()
        let s = snapshot()
        throttle.record(WidgetKind.allCases, snapshot: s, now: t0)
        var later = snapshot(at: t0.addingTimeInterval(600))
        later.favorites = s.favorites
        later.routerLatencyMs = 4          // a small wobble
        later.downMbps = 41
        XCTAssertEqual(throttle.due(later, now: t0.addingTimeInterval(600)), [])
    }

    func testSignificantChangeWaitsForMinInterval() {
        var throttle = WidgetReloadThrottle()
        let s = snapshot()
        throttle.record(WidgetKind.allCases, snapshot: s, now: t0)
        var offline = s
        offline.isOnline = false
        XCTAssertEqual(throttle.due(offline, now: t0.addingTimeInterval(10)), [])
        XCTAssertEqual(throttle.due(offline, now: t0.addingTimeInterval(30)), WidgetKind.allCases)
    }

    func testOnlyAffectedKindsReload() {
        var throttle = WidgetReloadThrottle()
        let s = snapshot()
        throttle.record(WidgetKind.allCases, snapshot: s, now: t0)
        var busy = s
        busy.downMbps = 300
        XCTAssertEqual(throttle.due(busy, now: t0.addingTimeInterval(60)), [.bandwidth])

        var tested = s
        tested.speedTest = .init(date: t0, downMbps: 500, upMbps: 40, pingMs: 10)
        XCTAssertEqual(Set(throttle.due(tested, now: t0.addingTimeInterval(60))), [.speedTest, .overview])

        var favDown = s
        favDown.favorites[0].state = .down
        XCTAssertEqual(throttle.due(favDown, now: t0.addingTimeInterval(60)), [.favorites])
    }

    func testForcedReloadHasItsOwnShortFloor() {
        var throttle = WidgetReloadThrottle()
        let s = snapshot()
        throttle.record(WidgetKind.allCases, snapshot: s, now: t0)
        XCTAssertEqual(throttle.due(s, now: t0.addingTimeInterval(2), force: true), [])
        XCTAssertEqual(throttle.due(s, now: t0.addingTimeInterval(5), force: true), WidgetKind.allCases)
    }

    func testRecordOnlyTouchesGivenKinds() {
        var throttle = WidgetReloadThrottle()
        throttle.record([.bandwidth], snapshot: snapshot(), now: t0)
        XCTAssertEqual(throttle.lastReload[.bandwidth], t0)
        XCTAssertNil(throttle.lastReload[.connection])
        XCTAssertTrue(throttle.due(snapshot(), now: t0.addingTimeInterval(1)).contains(.connection))
    }

    func testLatencyChangeThreshold() {
        XCTAssertFalse(WidgetChange.latencyChanged(nil, nil))
        XCTAssertTrue(WidgetChange.latencyChanged(nil, 10))
        XCTAssertFalse(WidgetChange.latencyChanged(3, 6))      // under 5 ms
        XCTAssertFalse(WidgetChange.latencyChanged(100, 110))  // under 30%
        XCTAssertTrue(WidgetChange.latencyChanged(20, 40))
    }

    // MARK: Favorites state

    @MainActor
    func testFavoriteStateMapping() {
        XCTAssertEqual(WidgetFeed.favoriteState(nil), .unknown)
        XCTAssertEqual(WidgetFeed.favoriteState(FavoriteStatus(state: .ok, rttMs: 5)), .up)
        XCTAssertEqual(WidgetFeed.favoriteState(FavoriteStatus(state: .bad, rttMs: nil)), .down)
        XCTAssertEqual(WidgetFeed.favoriteState(FavoriteStatus(state: .bad, rttMs: 300)), .slow)
    }

    // MARK: App group

    func testGroupIdentifierFromFakeTeam() {
        XCTAssertEqual(AppGroup.identifier(teamID: "ABCDE12345"), "ABCDE12345.com.sevagbardakjian.snap")
        XCTAssertEqual(AppGroup.identifier(teamID: " ABCDE12345\n"), "ABCDE12345.com.sevagbardakjian.snap")
    }

    func testNoGroupWithoutATeam() {
        XCTAssertNil(AppGroup.identifier(teamID: nil))
        XCTAssertNil(AppGroup.identifier(teamID: ""))
        XCTAssertNil(AppGroup.identifier(teamID: "abcde12345"))   // lowercase
        XCTAssertNil(AppGroup.identifier(teamID: "ABCDE1234"))    // too short
        XCTAssertNil(AppGroup.identifier(teamID: "ABCDE12345."))
    }

    func testGroupMustBeInTheEntitlements() {
        let fake = "ABCDE12345"
        XCTAssertEqual(AppGroup.resolve(teamID: fake, entitledGroups: ["ABCDE12345.com.sevagbardakjian.snap"]),
                       "ABCDE12345.com.sevagbardakjian.snap")
        // Unexpanded or ad hoc entitlements, or another team's group
        XCTAssertNil(AppGroup.resolve(teamID: fake, entitledGroups: []))
        XCTAssertNil(AppGroup.resolve(teamID: fake, entitledGroups: ["com.sevagbardakjian.snap"]))
        XCTAssertNil(AppGroup.resolve(teamID: fake, entitledGroups: ["ZZZZZ99999.com.sevagbardakjian.snap"]))
        XCTAssertNil(AppGroup.resolve(teamID: nil, entitledGroups: ["ABCDE12345.com.sevagbardakjian.snap"]))
    }

    func testDarwinNotificationNameFollowsGroup() {
        XCTAssertNil(WidgetRequest.notificationName(group: nil))
        XCTAssertEqual(WidgetRequest.notificationName(group: "ABCDE12345.com.sevagbardakjian.snap"),
                       "ABCDE12345.com.sevagbardakjian.snap.widget-request")
    }

    /// The test host is signed to run locally, so it has no group, and the
    /// feed never writes from tests.
    func testTestHostHasNoGroup() throws {
        try XCTSkipIf(AppGroup.signingTeamID() != nil, "this test host is signed with a team")
        XCTAssertNil(AppGroup.current)
        XCTAssertNil(WidgetSnapshotStore.shared)
    }
}

/// The widgets' own internet ping: once a minute, only while a SNAP widget
/// is in use, and not when a reading is already fresh.
@MainActor
final class WidgetInternetPingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    func testNoWidgetsMeansNoPing() {
        XCTAssertFalse(WidgetFeed.shouldPingInternet(widgetsInstalled: false, lastReading: nil, now: now))
        XCTAssertFalse(WidgetFeed.shouldPingInternet(widgetsInstalled: false,
                                                     lastReading: now.addingTimeInterval(-3600), now: now))
    }

    func testWidgetsWithNoReadingPingRightAway() {
        XCTAssertTrue(WidgetFeed.shouldPingInternet(widgetsInstalled: true, lastReading: nil, now: now))
    }

    func testFreshReadingSkipsThePing() {
        XCTAssertFalse(WidgetFeed.shouldPingInternet(widgetsInstalled: true,
                                                     lastReading: now.addingTimeInterval(-30), now: now))
    }

    func testMinuteOldReadingPingsAgain() {
        XCTAssertTrue(WidgetFeed.shouldPingInternet(widgetsInstalled: true,
                                                    lastReading: now.addingTimeInterval(-60), now: now))
        XCTAssertEqual(WidgetFeed.widgetPingInterval, 60)
    }
}

/// The Speed Test widget's feedback: Starting, Measuring, failures, and
/// expiry when SNAP never reports back.
@MainActor
final class WidgetSpeedTestStatusTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 2_000_000)

    func testStartingShowsRunningWithTheStartTime() {
        let s = WidgetSpeedTestStatus(state: .starting, detail: "Starting…", startedAt: t0)
        XCTAssertEqual(WidgetSpeedTestStatus.display(s, now: t0.addingTimeInterval(5)),
                       .running(detail: "Starting…", since: t0))
    }

    func testStaleRunningStatusIsIgnored() {
        let s = WidgetSpeedTestStatus(state: .measuring, detail: "Measuring download…", startedAt: t0)
        XCTAssertEqual(WidgetSpeedTestStatus.display(s, now: t0.addingTimeInterval(4 * 60)), .none)
        XCTAssertEqual(s.expiresAt(), t0.addingTimeInterval(WidgetSpeedTestStatus.activeFor + 1))
    }

    func testFailureShowsForTenMinutes() {
        let s = WidgetSpeedTestStatus(state: .failed, detail: "No connection", startedAt: t0)
        XCTAssertEqual(WidgetSpeedTestStatus.display(s, now: t0.addingTimeInterval(60)), .failed("No connection"))
        XCTAssertEqual(WidgetSpeedTestStatus.display(s, now: t0.addingTimeInterval(11 * 60)), .none)
    }

    func testPhasesMapToWidgetText() {
        XCTAssertEqual(WidgetActions.speedTestStatus(phase: "Ping", status: "", startedAt: t0)?.detail, "Measuring latency…")
        XCTAssertEqual(WidgetActions.speedTestStatus(phase: "Download", status: "", startedAt: t0)?.detail, "Measuring download…")
        XCTAssertEqual(WidgetActions.speedTestStatus(phase: "Upload", status: "", startedAt: t0)?.state, .measuring)
        XCTAssertNil(WidgetActions.speedTestStatus(phase: "Complete", status: "", startedAt: t0))
        XCTAssertNil(WidgetActions.speedTestStatus(phase: "Ready", status: "Stopped", startedAt: t0))
        let failed = WidgetActions.speedTestStatus(phase: "Failed", status: "Couldn't reach the server", startedAt: t0)
        XCTAssertEqual(failed?.state, .failed)
        XCTAssertEqual(failed?.detail, "Couldn't reach the server")
    }

    func testStatusRoundTripsThroughTheStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("snap-widget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = WidgetSnapshotStore(directory: dir)
        let s = WidgetSpeedTestStatus(state: .measuring, detail: "Measuring upload…", startedAt: t0)
        store.writeSpeedTestStatus(s)
        XCTAssertEqual(store.readSpeedTestStatus(), s)
        store.writeSpeedTestStatus(nil)
        XCTAssertNil(store.readSpeedTestStatus())
    }
}
