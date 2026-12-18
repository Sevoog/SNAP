// StatusBoard2Tests.swift
// SNAP: Tests for Status Board 2.0's boards, layout math, rotation, keys,
// alert takeover, health tint, and incident feed (v1.6.0)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
import AppKit
@testable import SNAP

// MARK: - Board model and JSON

final class StatusBoardModelTests: XCTestCase {

    func test_documentRoundTripsThroughJSON() throws {
        var doc = StatusBoardsDocument.fresh()
        let home = doc.boards[0].id
        let lab = doc.addBoard(.homelab, after: home)
        doc.addTile(.bigNumber, to: lab, metric: .healthScore)
        doc.cycleSize(doc.boards[0].tiles[0].id, in: home)
        doc.select(lab, for: .detached)
        doc.select(home, for: .inWindow)
        doc.rotation = BoardRotationSettings(enabled: true, interval: .oneMinute)

        let data = try JSONEncoder().encode(doc)
        let back = try JSONDecoder().decode(StatusBoardsDocument.self, from: data)
        XCTAssertEqual(back, doc)
        XCTAssertEqual(back.boards.map(\.name), ["Home", "Homelab"])
        XCTAssertEqual(back.boards[0].tiles[0].size, .wide)
        XCTAssertEqual(back.boards[1].tiles.last?.metric, .healthScore)
        XCTAssertEqual(back.detachedBoard, lab)
        XCTAssertEqual(back.rotation, BoardRotationSettings(enabled: true, interval: .oneMinute))
    }

    func test_unknownTilesAreSkippedAndUnknownSizesFallBack() throws {
        let id = UUID()
        let json = """
        {"boards":[{"id":"\(id.uuidString)","name":"Lab","tiles":[
          {"id":"\(UUID().uuidString)","kind":"wifi","size":"huge"},
          {"id":"\(UUID().uuidString)","kind":"someFutureTile","size":"small"},
          {"id":"\(UUID().uuidString)","kind":"latency","size":"large"},
          {"id":"\(UUID().uuidString)","kind":"incidents","size":"small"}
        ]}],"rotation":{"enabled":true,"interval":7}}
        """
        let doc = try JSONDecoder().decode(StatusBoardsDocument.self, from: Data(json.utf8))
        XCTAssertEqual(doc.boards.count, 1)
        XCTAssertEqual(doc.boards[0].id, id)
        XCTAssertEqual(doc.boards[0].tiles.map(\.kind), [.wifi, .latency, .incidents])
        XCTAssertEqual(doc.boards[0].tiles.map(\.size), [.small, .large, .strip])
        XCTAssertTrue(doc.rotation.enabled)
        XCTAssertEqual(doc.rotation.interval, .thirtySeconds)
    }

    func test_newBigNumberDefaultsToDownload() {
        XCTAssertEqual(StatusBoardTile(kind: .bigNumber).metric, .download)
        XCTAssertNil(StatusBoardTile(kind: .wifi).metric)
    }

    func test_contextFallsBackToFirstBoard() {
        var doc = StatusBoardsDocument.fresh()
        let first = doc.boards[0].id
        XCTAssertEqual(doc.boardID(for: .inWindow), first)
        XCTAssertEqual(doc.boardID(for: .detached), first)
        doc.detachedBoard = UUID()   // a board that's gone
        XCTAssertEqual(doc.boardID(for: .detached), first)
    }

    func test_eachContextKeepsItsOwnBoard() {
        var doc = StatusBoardsDocument.fresh()
        let home = doc.boards[0].id
        let game = doc.addBoard(.gaming)
        doc.select(game, for: .detached)
        XCTAssertEqual(doc.boardID(for: .detached), game)
        XCTAssertEqual(doc.boardID(for: .inWindow), home)
        doc.select(UUID(), for: .inWindow)   // unknown ids are ignored
        XCTAssertEqual(doc.boardID(for: .inWindow), home)
    }

    func test_neighborWrapsAround() {
        var doc = StatusBoardsDocument.fresh()
        let a = doc.boards[0].id
        let b = doc.addBoard(.gaming)
        let c = doc.addBoard(.homelab)
        XCTAssertEqual(doc.boardID(from: a, offset: 1), b)
        XCTAssertEqual(doc.boardID(from: c, offset: 1), a)
        XCTAssertEqual(doc.boardID(from: a, offset: -1), c)
        XCTAssertEqual(doc.boardID(from: b, offset: -4), a)
    }

    func test_addBoardGetsUniqueNameAndGoesAfterCurrent() {
        var doc = StatusBoardsDocument.fresh()
        let home = doc.boards[0].id
        doc.addBoard(.gaming)
        let second = doc.addBoard(.home, after: home)
        XCTAssertEqual(doc.boards.map(\.name), ["Home", "Home 2", "Gaming"])
        XCTAssertEqual(doc.boards[1].id, second)
        doc.addBoard(.home)
        XCTAssertEqual(doc.boards.last?.name, "Home 3")
    }

    func test_renameIgnoresBlankNames() {
        var doc = StatusBoardsDocument.fresh()
        let id = doc.boards[0].id
        doc.rename(id, to: "  Office  ")
        XCTAssertEqual(doc.boards[0].name, "Office")
        doc.rename(id, to: "   ")
        XCTAssertEqual(doc.boards[0].name, "Office")
    }

    func test_neverDeletesTheLastBoard() {
        var doc = StatusBoardsDocument.fresh()
        XCTAssertFalse(doc.deleteBoard(doc.boards[0].id))
        XCTAssertEqual(doc.boards.count, 1)
    }

    func test_deleteMovesContextsToTheBoardInItsPlace() {
        var doc = StatusBoardsDocument.fresh()
        let a = doc.boards[0].id
        let b = doc.addBoard(.gaming)
        let c = doc.addBoard(.homelab)
        doc.select(b, for: .inWindow)
        doc.select(c, for: .detached)
        XCTAssertTrue(doc.deleteBoard(b))
        XCTAssertEqual(doc.inWindowBoard, c)
        XCTAssertTrue(doc.deleteBoard(c))
        XCTAssertEqual(doc.inWindowBoard, a)
        XCTAssertEqual(doc.detachedBoard, a)
    }

    func test_moveBoardsMatchesListOnMove() {
        var doc = StatusBoardsDocument.fresh()
        doc.addBoard(.gaming)
        doc.addBoard(.homelab)
        doc.moveBoards(from: IndexSet(integer: 0), to: 3)
        XCTAssertEqual(doc.boards.map(\.name), ["Gaming", "Homelab", "Home"])
        doc.moveBoards(from: IndexSet(integer: 2), to: 0)
        XCTAssertEqual(doc.boards.map(\.name), ["Home", "Gaming", "Homelab"])
        doc.moveBoards(from: IndexSet([0, 2]), to: 2)
        XCTAssertEqual(doc.boards.map(\.name), ["Gaming", "Home", "Homelab"])
    }

    func test_addTileRefusesDuplicatesExceptBigNumber() {
        var doc = StatusBoardsDocument.fresh()
        let id = doc.boards[0].id
        XCTAssertNil(doc.addTile(.wifi, to: id))
        XCTAssertNotNil(doc.addTile(.bigNumber, to: id))
        XCTAssertNotNil(doc.addTile(.bigNumber, to: id))
        XCTAssertNotNil(doc.addTile(.incidents, to: id))
        XCTAssertEqual(doc.boards[0].tiles.filter { $0.kind == .bigNumber }.count, 2)
        XCTAssertEqual(doc.boards[0].tiles.last?.size, .strip)
    }

    func test_sizeCycles() {
        XCTAssertEqual(StatusTileKind.wifi.nextSize(after: .small), .wide)
        XCTAssertEqual(StatusTileKind.wifi.nextSize(after: .wide), .large)
        XCTAssertEqual(StatusTileKind.wifi.nextSize(after: .large), .small)
        XCTAssertEqual(StatusTileKind.wifi.nextSize(after: .strip), .small)
        XCTAssertEqual(StatusTileKind.incidents.nextSize(after: .strip), .wide)
        XCTAssertEqual(StatusTileKind.incidents.nextSize(after: .large), .strip)

        var doc = StatusBoardsDocument.fresh()
        let board = doc.boards[0].id
        let tile = doc.boards[0].tiles[0].id
        doc.cycleSize(tile, in: board)
        doc.cycleSize(tile, in: board)
        XCTAssertEqual(doc.boards[0].tiles[0].size, .large)
        XCTAssertEqual(StatusTileSize.large.label, "2×2")
    }

    func test_metricOnlySticksToBigNumber() {
        var doc = StatusBoardsDocument.fresh()
        let board = doc.boards[0].id
        let wifi = doc.boards[0].tiles[1].id
        doc.setMetric(.upload, for: wifi, in: board)
        XCTAssertNil(doc.boards[0].tiles[1].metric)
        let big = doc.addTile(.bigNumber, to: board)!
        doc.setMetric(.wifiSignal, for: big, in: board)
        XCTAssertEqual(doc.boards[0].tiles.last?.metric, .wifiSignal)
    }

    func test_moveTileTakesTheTargetsPlace() {
        var doc = StatusBoardsDocument.fresh()
        let board = doc.boards[0].id
        let tiles = doc.boards[0].tiles
        doc.moveTile(tiles[0].id, to: tiles[2].id, in: board)
        XCTAssertEqual(doc.boards[0].tiles.prefix(3).map(\.kind), [.wifi, .latency, .bandwidth])
        doc.removeTile(tiles[1].id, from: board)
        XCTAssertFalse(doc.boards[0].contains(.wifi))
    }
}

// MARK: - Templates and migration

final class StatusBoardTemplateTests: XCTestCase {

    func test_templates() {
        XCTAssertEqual(StatusBoardTemplate.home.kinds,
                       [.bandwidth, .wifi, .latency, .alerts, .speedTest, .favorites, .dnsLatency, .topTalkers, .system])
        XCTAssertEqual(StatusBoardTemplate.homelab.kinds, [.snmpWatch, .topTalkers, .system, .latency, .dnsLatency])
        XCTAssertEqual(StatusBoardTemplate.gaming.kinds, [.latency, .wifi, .bandwidth, .speedTest, .alerts])
        XCTAssertEqual(StatusBoardTemplate.empty.kinds, [])
        let board = StatusBoardTemplate.gaming.makeBoard()
        XCTAssertEqual(board.name, "Gaming")
        XCTAssertTrue(board.tiles.allSatisfy { $0.size == .small })
    }

    func test_migrationFromV1KeepsOrderAtDefaultSize() {
        let doc = StatusBoardsDocument.migrated(fromV1: ["wifi", "notATile", "latency", "wifi", "snmpWatch"])
        XCTAssertEqual(doc.boards.count, 1)
        XCTAssertEqual(doc.boards[0].name, "Home")
        XCTAssertEqual(doc.boards[0].tiles.map(\.kind), [.wifi, .latency, .snmpWatch])
        XCTAssertTrue(doc.boards[0].tiles.allSatisfy { $0.size == .small })
        XCTAssertFalse(doc.rotation.enabled)
    }

    func test_migrationWithoutV1UsesDefaultLayout() {
        XCTAssertEqual(StatusBoardsDocument.migrated(fromV1: nil).boards[0].tiles.map(\.kind),
                       StatusBoardTemplate.home.kinds)
        XCTAssertEqual(StatusBoardsDocument.migrated(fromV1: []).boards[0].tiles.map(\.kind),
                       StatusBoardTemplate.home.kinds)
    }
}

// MARK: - Store (injected defaults)

@MainActor
final class StatusBoardStoreTests: XCTestCase {
    private let suiteName = "com.sevagbardakjian.snap.tests.StatusBoard2Tests"

    private func freshDefaults() -> UserDefaults {
        let d = UserDefaults(suiteName: suiteName)!
        d.removePersistentDomain(forName: suiteName)
        return d
    }

    private func cleanUp() { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

    func test_emptyDefaultsGiveOneHomeBoard() {
        defer { cleanUp() }
        let store = StatusBoardLayout(defaults: freshDefaults())
        XCTAssertEqual(store.boards.map(\.name), ["Home"])
        XCTAssertEqual(store.boards[0].tiles.map(\.kind), StatusBoardLayout.defaultLayout)
    }

    func test_v1LayoutMigratesAndV1KeyStays() {
        defer { cleanUp() }
        let d = freshDefaults()
        d.set(["system", "wifi"], forKey: StatusBoardLayout.v1Key)
        let store = StatusBoardLayout(defaults: d)
        XCTAssertEqual(store.boards[0].tiles.map(\.kind), [.system, .wifi])
        XCTAssertNil(d.data(forKey: StatusBoardLayout.key), "nothing is written until something changes")

        store.update { $0.addBoard(.gaming) }
        XCTAssertNotNil(d.data(forKey: StatusBoardLayout.key))
        XCTAssertEqual(d.array(forKey: StatusBoardLayout.v1Key) as? [String], ["system", "wifi"])

        // Saved boards win over the old layout from now on.
        let again = StatusBoardLayout(defaults: d)
        XCTAssertEqual(again.boards.map(\.name), ["Home", "Gaming"])
        XCTAssertEqual(again.doc, store.doc)
    }

    func test_unreadableV2FallsBackToMigration() {
        defer { cleanUp() }
        let d = freshDefaults()
        d.set(Data("not json".utf8), forKey: StatusBoardLayout.key)
        d.set(["wifi"], forKey: StatusBoardLayout.v1Key)
        XCTAssertEqual(StatusBoardLayout(defaults: d).boards[0].tiles.map(\.kind), [.wifi])
    }

    func test_resetPutsBackOneHomeBoard() {
        defer { cleanUp() }
        let d = freshDefaults()
        let store = StatusBoardLayout(defaults: d)
        store.update {
            $0.addBoard(.homelab)
            $0.rotation.enabled = true
        }
        store.reset()
        XCTAssertEqual(store.boards.map(\.name), ["Home"])
        XCTAssertFalse(store.doc.rotation.enabled)
        XCTAssertEqual(StatusBoardLayout(defaults: d).boards.map(\.name), ["Home"])
    }

    func test_containsAndAddToMainBoard() {
        defer { cleanUp() }
        let store = StatusBoardLayout(defaults: freshDefaults())
        XCTAssertFalse(store.contains(.snmpWatch))
        store.addToMainBoard(.snmpWatch)
        XCTAssertTrue(store.contains(.snmpWatch))
        XCTAssertEqual(store.boards[0].tiles.last?.kind, .snmpWatch)
    }

    func test_rotationSettingsPersist() {
        defer { cleanUp() }
        let d = freshDefaults()
        StatusBoardLayout(defaults: d).update {
            $0.rotation = BoardRotationSettings(enabled: true, interval: .fiveMinutes)
        }
        XCTAssertEqual(StatusBoardLayout(defaults: d).doc.rotation,
                       BoardRotationSettings(enabled: true, interval: .fiveMinutes))
    }
}

// MARK: - Packing

final class StatusBoardPackingTests: XCTestCase {
    private let mixed: [StatusTileSize] = [.small, .large, .wide, .small, .small, .strip]

    private func p(_ c: Int, _ r: Int, _ w: Int, _ h: Int) -> TilePlacement {
        TilePlacement(column: c, row: r, columns: w, rows: h)
    }

    func test_fourColumnsFillsGaps() {
        let out = StatusBoardPacking.pack(mixed, columns: 4)
        XCTAssertEqual(out, [p(0, 0, 1, 1), p(1, 0, 2, 2), p(0, 2, 2, 1),
                             p(3, 0, 1, 1), p(0, 1, 1, 1), p(0, 3, 4, 1)])
        XCTAssertEqual(StatusBoardPacking.rowCount(out), 4)
    }

    func test_twoColumnsNarrowsWideTiles() {
        let out = StatusBoardPacking.pack(mixed, columns: 2)
        XCTAssertEqual(out, [p(0, 0, 1, 1), p(0, 1, 2, 2), p(0, 3, 2, 1),
                             p(1, 0, 1, 1), p(0, 4, 1, 1), p(0, 5, 2, 1)])
        XCTAssertEqual(StatusBoardPacking.rowCount(out), 6)
    }

    func test_defaultHomeBoardIsThreeRowsWide() {
        let sizes = StatusBoardTemplate.home.makeBoard().tiles.map(\.size)
        XCTAssertEqual(StatusBoardPacking.rowCount(StatusBoardPacking.pack(sizes, columns: 4)), 3)
        XCTAssertEqual(StatusBoardPacking.rowCount(StatusBoardPacking.pack(sizes, columns: 2)), 5)
        XCTAssertEqual(StatusBoardPacking.rowCount(StatusBoardPacking.pack([], columns: 4)), 0)
    }

    func test_frames() {
        let placements = StatusBoardPacking.pack(mixed, columns: 4)
        let f = StatusBoardPacking.frames(placements, columns: 4, width: 1000, rowHeight: 100, spacing: 20)
        XCTAssertEqual(f[0], CGRect(x: 0, y: 0, width: 235, height: 100))
        XCTAssertEqual(f[1], CGRect(x: 255, y: 0, width: 490, height: 220))
        XCTAssertEqual(f[2], CGRect(x: 0, y: 240, width: 490, height: 100))
        XCTAssertEqual(f[3], CGRect(x: 765, y: 0, width: 235, height: 100))
        XCTAssertEqual(f[5], CGRect(x: 0, y: 360, width: 1000, height: 100))
    }

    func test_breakpointAndRowHeight() {
        XCTAssertEqual(StatusBoardPacking.columns(forWidth: 1279), 2)
        XCTAssertEqual(StatusBoardPacking.columns(forWidth: 1280), 4)
        XCTAssertEqual(StatusBoardPacking.rowHeight(available: 900, rows: 3, spacing: 20), 860.0 / 3, accuracy: 0.001)
        XCTAssertEqual(StatusBoardPacking.rowHeight(available: 900, rows: 1, spacing: 20), StatusBoardPacking.maxRowHeight)
        XCTAssertEqual(StatusBoardPacking.rowHeight(available: 900, rows: 10, spacing: 20), StatusBoardPacking.minRowHeight)
        XCTAssertEqual(StatusBoardPacking.rowHeight(available: 900, rows: 0, spacing: 20), StatusBoardPacking.maxRowHeight)
    }
}

// MARK: - Rotation

final class StatusBoardRotationTests: XCTestCase {
    private let on = BoardRotationSettings(enabled: true, interval: .tenSeconds)

    func test_pauseRules() {
        func run(_ s: BoardRotationSettings, boards: Int = 3, paused: Bool = false, editing: Bool = false,
                 focused: Bool = false, takeover: Bool = false) -> Bool {
            BoardRotationClock.isRunning(settings: s, boardCount: boards, userPaused: paused,
                                         editing: editing, focused: focused, takeover: takeover)
        }
        XCTAssertTrue(run(on))
        XCTAssertFalse(run(BoardRotationSettings()), "off by default")
        XCTAssertFalse(run(on, boards: 1))
        XCTAssertFalse(run(on, paused: true))
        XCTAssertFalse(run(on, editing: true))
        XCTAssertFalse(run(on, focused: true))
        XCTAssertFalse(run(on, takeover: true))
    }

    func test_tickAdvancesAtTheInterval() {
        var clock = BoardRotationClock()
        for _ in 0..<9 { XCTAssertFalse(clock.tick(1, interval: 10, running: true)) }
        XCTAssertEqual(clock.progress(interval: 10), 0.9, accuracy: 0.0001)
        XCTAssertTrue(clock.tick(1, interval: 10, running: true))
        XCTAssertEqual(clock.elapsed, 0)
    }

    func test_pausedTimeDoesNotCount() {
        var clock = BoardRotationClock()
        _ = clock.tick(4, interval: 10, running: true)
        XCTAssertFalse(clock.tick(100, interval: 10, running: false))
        XCTAssertEqual(clock.elapsed, 4)
        clock.restart()
        XCTAssertEqual(clock.progress(interval: 10), 0)
        XCTAssertEqual(clock.progress(interval: 0), 0)
    }

    func test_intervalsAndDefault() {
        XCTAssertEqual(BoardRotationInterval.allCases.map(\.seconds), [10, 30, 60, 300])
        XCTAssertEqual(BoardRotationInterval.oneMinute.label, "1 minute")
        XCTAssertEqual(BoardRotationSettings().interval, .thirtySeconds)
    }
}

// MARK: - Keys

final class StatusBoardKeyTests: XCTestCase {
    private func cmd(_ code: UInt16, _ chars: String?, _ mods: NSEvent.ModifierFlags = []) -> BoardKeyCommand? {
        BoardKeyCommand.command(keyCode: code, characters: chars, modifiers: mods)
    }

    func test_mapping() {
        XCTAssertEqual(cmd(123, nil, [.numericPad, .function]), .previous)
        XCTAssertEqual(cmd(124, nil, [.numericPad, .function]), .next)
        XCTAssertEqual(cmd(49, " "), .toggleRotation)
        XCTAssertEqual(cmd(18, "1"), .jump(1))
        XCTAssertEqual(cmd(25, "9"), .jump(9))
        XCTAssertNil(cmd(29, "0"))
        XCTAssertNil(cmd(0, "a"))
        XCTAssertNil(cmd(18, "12"))
    }

    func test_shortcutsWithModifiersAreLeftAlone() {
        XCTAssertNil(cmd(18, "1", .command))
        XCTAssertNil(cmd(124, nil, [.option, .function]))
        XCTAssertNil(cmd(49, " ", .control))
        XCTAssertEqual(cmd(124, nil, [.shift, .function]), .next)
    }
}

// MARK: - Takeover

final class StatusBoardTakeoverTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func decide(online: Bool = true, state: ConnectionHealth.GatewayState = .healthy,
                        ms: Double? = 4, previous: BoardTakeover? = nil, at: Date? = nil) -> BoardTakeover? {
        BoardTakeoverRules.decide(online: online, gatewayState: state, latestMs: ms,
                                  previous: previous, now: at ?? t0)
    }

    func test_healthyShowsNothing() {
        XCTAssertNil(decide())
        XCTAssertNil(decide(state: .slow, ms: 80))
        XCTAssertNil(decide(state: .measuring, ms: nil))
    }

    func test_offlineKeepsItsStartTime() {
        let first = decide(online: false, ms: nil)
        XCTAssertEqual(first, .internetDown(since: t0))
        let later = decide(online: false, ms: nil, previous: first, at: t0.addingTimeInterval(42))
        XCTAssertEqual(later, .internetDown(since: t0))
        XCTAssertEqual(later?.headline(now: t0.addingTimeInterval(42)), "Internet down · 0:42")
        XCTAssertEqual(later?.key, first?.key)
        XCTAssertNil(decide(previous: later), "recovery removes it")
    }

    func test_routerNotResponding() {
        let t = decide(state: .notResponding, ms: nil)
        XCTAssertEqual(t, .routerDown(since: t0))
        XCTAssertTrue(t?.isOutage == true)
        // Going fully offline keeps the outage's start.
        XCTAssertEqual(decide(online: false, ms: nil, previous: t, at: t0.addingTimeInterval(30)),
                       .internetDown(since: t0))
    }

    func test_latencySpikeWithHysteresis() {
        XCTAssertNil(decide(ms: 249))
        let spike = decide(ms: 380)
        XCTAssertEqual(spike, .latencySpike(ms: 380))
        XCTAssertEqual(spike?.headline(now: t0), "Latency spike · 380 ms")
        XCTAssertEqual(decide(ms: 200, previous: spike), .latencySpike(ms: 200))
        XCTAssertNil(decide(ms: 149, previous: spike))
        XCTAssertNil(decide(ms: nil, previous: spike), "a timeout alone isn't a spike")
        XCTAssertFalse(spike?.isOutage == true)
    }

    func test_durationText() {
        XCTAssertEqual(BoardTakeoverRules.durationText(7), "0:07")
        XCTAssertEqual(BoardTakeoverRules.durationText(272), "4:32")
        XCTAssertEqual(BoardTakeoverRules.durationText(3723), "1:02:03")
        XCTAssertEqual(BoardTakeoverRules.durationText(-5), "0:00")
    }
}

// MARK: - Health tint

final class StatusBoardTintTests: XCTestCase {
    func test_choice() {
        let now = Date()
        XCTAssertEqual(BoardHealthTint.choose(online: true, gatewayState: .healthy, takeover: nil), .calm)
        XCTAssertEqual(BoardHealthTint.choose(online: true, gatewayState: .measuring, takeover: nil), .calm)
        XCTAssertEqual(BoardHealthTint.choose(online: true, gatewayState: .slow, takeover: nil), .degraded)
        XCTAssertEqual(BoardHealthTint.choose(online: true, gatewayState: .unstable, takeover: nil), .degraded)
        XCTAssertEqual(BoardHealthTint.choose(online: true, gatewayState: .degraded, takeover: nil), .degraded)
        XCTAssertEqual(BoardHealthTint.choose(online: true, gatewayState: .healthy,
                                              takeover: .latencySpike(ms: 300)), .degraded)
        XCTAssertEqual(BoardHealthTint.choose(online: true, gatewayState: .notResponding, takeover: nil), .outage)
        XCTAssertEqual(BoardHealthTint.choose(online: false, gatewayState: .healthy, takeover: nil), .outage)
        XCTAssertEqual(BoardHealthTint.choose(online: true, gatewayState: .healthy,
                                              takeover: .internetDown(since: now)), .outage)
    }

    func test_tintStaysFaint() {
        XCTAssertEqual(BoardHealthTint.calm.opacity, 0)
        XCTAssertGreaterThan(BoardHealthTint.outage.opacity, BoardHealthTint.degraded.opacity)
        XCTAssertLessThanOrEqual(BoardHealthTint.outage.opacity, 0.12)
    }
}

// MARK: - Incidents

final class StatusBoardIncidentTests: XCTestCase {
    func test_mergeIsNewestFirstAndSkipsStarted() {
        let base = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let alert = AlertEvent(date: base.addingTimeInterval(30), title: "Latency threshold exceeded",
                               body: "", metric: .latencyMs, value: 181.4)
        let changes = [
            NetworkChange(date: base.addingTimeInterval(60), kind: .disconnected, text: "No network"),
            NetworkChange(date: base, kind: .started, text: "Offline"),
        ]
        let speed = SpeedResult(date: base.addingTimeInterval(10), download: 512.4, upload: 48.2,
                                ping: 12, jitter: 1, provider: "Test", testSize: "")
        let items = BoardIncidentFeed.merge(alerts: [alert], changes: changes, speedTests: [speed])
        XCTAssertEqual(items.map(\.source), [.network, .alert, .speedTest])
        XCTAssertEqual(items[0].title, "Disconnected")
        XCTAssertTrue(items[0].isWarning)
        XCTAssertEqual(items[1].detail, "Latency 181 ms")
        XCTAssertEqual(items[2].detail, "512 Mbps down, 48 Mbps up, 12 ms ping")
        XCTAssertFalse(items[2].isWarning)
    }

    func test_limit() {
        let base = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let changes = (0..<50).map { NetworkChange(date: base.addingTimeInterval(Double($0)), kind: .dns, text: "x") }
        let items = BoardIncidentFeed.merge(alerts: [], changes: changes, speedTests: [], limit: 30)
        XCTAssertEqual(items.count, 30)
        XCTAssertEqual(items.first?.date, base.addingTimeInterval(49))
    }
}

// MARK: - Tiles stay inside their cells

final class FavoritesTileFitTests: XCTestCase {
    func testShortTileListsFewerFavorites() {
        // A 1×1 tile about 290 points tall inside the padding: 7 rows by
        // pitch, capped at 6
        XCTAssertEqual(FavoritesTileFit.rows(height: 290, cap: 6), 6)
        XCTAssertEqual(FavoritesTileFit.rows(height: 200, cap: 6), 4)
    }

    func testAlwaysAtLeastOne() {
        XCTAssertEqual(FavoritesTileFit.rows(height: 10, cap: 6), 1)
        XCTAssertEqual(FavoritesTileFit.rows(height: 0, cap: 12), 1)
    }

    func testTallTileStopsAtTheCap() {
        XCTAssertEqual(FavoritesTileFit.rows(height: 2_000, cap: 12), 12)
        XCTAssertEqual(FavoritesTileFit.rows(height: .infinity, cap: 12), 12)
    }
}

final class QuietSpeedTestMessageTests: XCTestCase {
    func testWidgetMessagesAreShort() {
        for f in [SpeedTestFailure.unreachable, .download, .upload] {
            XCTAssertLessThanOrEqual(f.widgetMessage.count, 30, f.widgetMessage)
        }
    }
}
