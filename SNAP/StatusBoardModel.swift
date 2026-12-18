// StatusBoardModel.swift
// SNAP: Status Board 2.0 boards, tile sizes, and the rules behind them (v1.6.0)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Everything here is plain data and pure functions, so the tests can check
// it without a window: named boards and their JSON, the move from the 1.5
// single layout, starter templates, grid packing, board rotation, the
// board's keys, the alert takeover, the health tint, and the incident feed.
// `StatusBoardLayout` at the bottom keeps the boards in UserDefaults.

import Foundation
import AppKit

// MARK: - Tile size

/// How much of the grid a tile takes, in columns by rows.
enum StatusTileSize: String, Codable, CaseIterable {
    case small   // 1x1
    case wide    // 2x1
    case large   // 2x2
    case strip   // 4x1, a full row on a wide board

    var columns: Int {
        switch self {
        case .small: return 1
        case .wide, .large: return 2
        case .strip: return 4
        }
    }

    var rows: Int { self == .large ? 2 : 1 }

    /// "1×1", "2×1", "2×2", "4×1".
    var label: String { "\(columns)×\(rows)" }

    var name: String {
        switch self {
        case .small: return "Small"
        case .wide:  return "Wide"
        case .large: return "Large"
        case .strip: return "Full width"
        }
    }
}

extension StatusTileKind {
    /// The size a tile gets when it's added, and when a 1.5 layout moves over.
    var defaultSize: StatusTileSize { self == .incidents ? .strip : .small }

    /// The sizes the edit-mode size button cycles through, in order.
    var sizes: [StatusTileSize] {
        self == .incidents ? [.strip, .wide, .large] : [.small, .wide, .large]
    }

    /// The size after `size` in the cycle, wrapping around.
    func nextSize(after size: StatusTileSize) -> StatusTileSize {
        guard let i = sizes.firstIndex(of: size) else { return sizes[0] }
        return sizes[(i + 1) % sizes.count]
    }

    /// Big Number tiles can be added more than once, each with its own metric.
    var allowsMany: Bool { self == .bigNumber }
}

// MARK: - Big Number metric

enum BigNumberMetric: String, Codable, CaseIterable, Identifiable {
    case download, upload, gatewayLatency, healthScore, wifiSignal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .download:       return "Download"
        case .upload:         return "Upload"
        case .gatewayLatency: return "Gateway Latency"
        case .healthScore:    return "Health Score"
        case .wifiSignal:     return "Wi-Fi Signal"
        }
    }
}

// MARK: - Tiles and boards

struct StatusBoardTile: Codable, Hashable, Identifiable {
    var id: UUID
    var kind: StatusTileKind
    var size: StatusTileSize
    /// Only for Big Number tiles.
    var metric: BigNumberMetric?

    init(id: UUID = UUID(), kind: StatusTileKind, size: StatusTileSize? = nil,
         metric: BigNumberMetric? = nil) {
        self.id = id
        self.kind = kind
        self.size = size ?? kind.defaultSize
        self.metric = metric ?? (kind == .bigNumber ? .download : nil)
    }

    private enum CodingKeys: String, CodingKey { case id, kind, size, metric }

    /// An unknown kind throws, so the board drops the tile. An unknown size
    /// or metric (from a newer SNAP) falls back to the default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(StatusTileKind.self, forKey: .kind)
        self.init(id: (try? c.decode(UUID.self, forKey: .id)) ?? UUID(),
                  kind: kind,
                  size: (try? c.decode(StatusTileSize.self, forKey: .size)).flatMap { kind.sizes.contains($0) ? $0 : nil },
                  metric: try? c.decodeIfPresent(BigNumberMetric.self, forKey: .metric))
    }
}

struct StatusBoard: Codable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var tiles: [StatusBoardTile]

    init(id: UUID = UUID(), name: String, tiles: [StatusBoardTile]) {
        self.id = id
        self.name = name
        self.tiles = tiles
    }

    private enum CodingKeys: String, CodingKey { case id, name, tiles }

    /// Tiles SNAP can't read are skipped instead of losing the whole board.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decode(String.self, forKey: .name)) ?? "Board"
        tiles = ((try? c.decode([Lossy<StatusBoardTile>].self, forKey: .tiles)) ?? []).compactMap(\.value)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(tiles, forKey: .tiles)
    }

    func contains(_ kind: StatusTileKind) -> Bool { tiles.contains { $0.kind == kind } }
}

/// Decodes one element, or nil if it can't be read.
private struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

// MARK: - Templates

enum StatusBoardTemplate: String, CaseIterable, Identifiable {
    case home, homelab, gaming, empty

    var id: String { rawValue }

    var name: String {
        switch self {
        case .home:    return "Home"
        case .homelab: return "Homelab"
        case .gaming:  return "Gaming"
        case .empty:   return "Empty"
        }
    }

    var kinds: [StatusTileKind] {
        switch self {
        case .home:
            return [.bandwidth, .wifi,
                    .latency, .alerts, .speedTest,
                    .favorites, .dnsLatency,
                    .topTalkers, .system]
        case .homelab:
            return [.snmpWatch, .topTalkers, .system, .latency, .dnsLatency]
        case .gaming:
            return [.latency, .wifi, .bandwidth, .speedTest, .alerts]
        case .empty:
            return []
        }
    }

    func makeBoard(name: String? = nil) -> StatusBoard {
        StatusBoard(name: name ?? self.name, tiles: kinds.map { StatusBoardTile(kind: $0) })
    }
}

// MARK: - Rotation settings

enum BoardRotationInterval: Int, Codable, CaseIterable, Identifiable {
    case tenSeconds = 10, thirtySeconds = 30, oneMinute = 60, fiveMinutes = 300

    var id: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue) }

    var label: String {
        switch self {
        case .tenSeconds:    return "10 seconds"
        case .thirtySeconds: return "30 seconds"
        case .oneMinute:     return "1 minute"
        case .fiveMinutes:   return "5 minutes"
        }
    }
}

struct BoardRotationSettings: Codable, Equatable {
    var enabled = false
    var interval: BoardRotationInterval = .thirtySeconds

    init(enabled: Bool = false, interval: BoardRotationInterval = .thirtySeconds) {
        self.enabled = enabled
        self.interval = interval
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        interval = (try? c.decode(BoardRotationInterval.self, forKey: .interval)) ?? .thirtySeconds
    }
}

// MARK: - The saved document

/// Where a board is showing: in the main window, or in the detached window.
/// Each remembers its own board.
enum StatusBoardContext: String, Codable {
    case inWindow, detached
}

/// Everything the Status Board saves, as one JSON value.
struct StatusBoardsDocument: Codable, Equatable {
    var boards: [StatusBoard]
    var inWindowBoard: UUID?
    var detachedBoard: UUID?
    var rotation = BoardRotationSettings()

    init(boards: [StatusBoard], inWindowBoard: UUID? = nil, detachedBoard: UUID? = nil,
         rotation: BoardRotationSettings = BoardRotationSettings()) {
        self.boards = boards
        self.inWindowBoard = inWindowBoard
        self.detachedBoard = detachedBoard
        self.rotation = rotation
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        boards = ((try? c.decode([Lossy<StatusBoard>].self, forKey: .boards)) ?? []).compactMap(\.value)
        inWindowBoard = try? c.decodeIfPresent(UUID.self, forKey: .inWindowBoard)
        detachedBoard = try? c.decodeIfPresent(UUID.self, forKey: .detachedBoard)
        rotation = (try? c.decodeIfPresent(BoardRotationSettings.self, forKey: .rotation)) ?? BoardRotationSettings()
    }

    /// One Home board with the default tiles.
    static func fresh() -> StatusBoardsDocument {
        StatusBoardsDocument(boards: [StatusBoardTemplate.home.makeBoard()])
    }

    /// One board named Home from the 1.5 layout (tile names in order), every
    /// tile at its default size. No layout, or an empty one, gets the default
    /// tiles, as 1.5 did.
    static func migrated(fromV1 raw: [String]?) -> StatusBoardsDocument {
        guard let raw, !raw.isEmpty else { return fresh() }
        var seen = Set<StatusTileKind>()
        let tiles = raw.compactMap(StatusTileKind.init(rawValue:))
            .filter { seen.insert($0).inserted }
            .map { StatusBoardTile(kind: $0) }
        return StatusBoardsDocument(boards: [StatusBoard(name: StatusBoardTemplate.home.name, tiles: tiles)])
    }

    // MARK: Reading

    func board(_ id: UUID) -> StatusBoard? { boards.first { $0.id == id } }

    func index(of id: UUID) -> Int? { boards.firstIndex { $0.id == id } }

    /// The board a context shows: the one it remembers if it still exists,
    /// otherwise the first.
    func boardID(for context: StatusBoardContext) -> UUID? {
        let stored = context == .inWindow ? inWindowBoard : detachedBoard
        if let stored, board(stored) != nil { return stored }
        return boards.first?.id
    }

    /// The board `offset` places away from `id`, wrapping around.
    func boardID(from id: UUID, offset: Int) -> UUID? {
        guard !boards.isEmpty else { return nil }
        let i = index(of: id) ?? 0
        let n = boards.count
        return boards[((i + offset) % n + n) % n].id
    }

    /// True if any board has a tile of this kind.
    func contains(_ kind: StatusTileKind) -> Bool { boards.contains { $0.contains(kind) } }

    /// `base`, or "base 2", "base 3"... when a board already has that name.
    func uniqueName(_ base: String) -> String {
        let names = Set(boards.map(\.name))
        guard names.contains(base) else { return base }
        var n = 2
        while names.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    // MARK: Boards

    mutating func select(_ id: UUID, for context: StatusBoardContext) {
        guard board(id) != nil else { return }
        switch context {
        case .inWindow: inWindowBoard = id
        case .detached: detachedBoard = id
        }
    }

    /// Adds a board from a template right after `after` (or at the end) and
    /// returns its id.
    @discardableResult
    mutating func addBoard(_ template: StatusBoardTemplate, after: UUID? = nil) -> UUID {
        let board = template.makeBoard(name: uniqueName(template.name))
        if let after, let i = index(of: after) {
            boards.insert(board, at: i + 1)
        } else {
            boards.append(board)
        }
        return board.id
    }

    /// Renames a board. Blank names are ignored.
    mutating func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = index(of: id) else { return }
        boards[i].name = trimmed
    }

    /// Deletes a board, never the last one. A context that showed it moves
    /// to the board that took its place. Returns false when nothing changed.
    @discardableResult
    mutating func deleteBoard(_ id: UUID) -> Bool {
        guard boards.count > 1, let i = index(of: id) else { return false }
        boards.remove(at: i)
        let replacement = boards[min(i, boards.count - 1)].id
        if inWindowBoard == id { inWindowBoard = replacement }
        if detachedBoard == id { detachedBoard = replacement }
        return true
    }

    /// The same move as a SwiftUI list's `onMove`.
    mutating func moveBoards(from offsets: IndexSet, to destination: Int) {
        let valid = offsets.filter { boards.indices.contains($0) }
        guard !valid.isEmpty else { return }
        let moving = valid.sorted().map { boards[$0] }
        var rest = boards.enumerated().filter { !valid.contains($0.offset) }.map(\.element)
        let at = destination - valid.filter { $0 < destination }.count
        rest.insert(contentsOf: moving, at: max(0, min(at, rest.count)))
        boards = rest
    }

    // MARK: Tiles

    /// Adds a tile at the end of a board and returns its id. A kind that's
    /// already on the board isn't added twice, except Big Number.
    @discardableResult
    mutating func addTile(_ kind: StatusTileKind, to boardID: UUID,
                          metric: BigNumberMetric? = nil) -> UUID? {
        guard let b = index(of: boardID) else { return nil }
        if !kind.allowsMany && boards[b].contains(kind) { return nil }
        let tile = StatusBoardTile(kind: kind, metric: metric)
        boards[b].tiles.append(tile)
        return tile.id
    }

    mutating func removeTile(_ tileID: UUID, from boardID: UUID) {
        guard let b = index(of: boardID) else { return }
        boards[b].tiles.removeAll { $0.id == tileID }
    }

    /// Moves a tile to where `target` is now (drag to reorder).
    mutating func moveTile(_ tileID: UUID, to target: UUID, in boardID: UUID) {
        guard let b = index(of: boardID), tileID != target,
              let from = boards[b].tiles.firstIndex(where: { $0.id == tileID }),
              let to = boards[b].tiles.firstIndex(where: { $0.id == target }) else { return }
        let tile = boards[b].tiles.remove(at: from)
        boards[b].tiles.insert(tile, at: to)
    }

    /// The edit-mode size button.
    mutating func cycleSize(_ tileID: UUID, in boardID: UUID) {
        guard let b = index(of: boardID),
              let t = boards[b].tiles.firstIndex(where: { $0.id == tileID }) else { return }
        let tile = boards[b].tiles[t]
        boards[b].tiles[t].size = tile.kind.nextSize(after: tile.size)
    }

    mutating func setMetric(_ metric: BigNumberMetric, for tileID: UUID, in boardID: UUID) {
        guard let b = index(of: boardID),
              let t = boards[b].tiles.firstIndex(where: { $0.id == tileID }),
              boards[b].tiles[t].kind == .bigNumber else { return }
        boards[b].tiles[t].metric = metric
    }
}

// MARK: - Grid packing

/// A tile's place in the grid, in cells.
struct TilePlacement: Equatable {
    var column: Int
    var row: Int
    var columns: Int
    var rows: Int
}

enum StatusBoardPacking {
    /// Boards at least this wide use 4 columns; narrower ones use 2.
    static let wideBreakpoint: CGFloat = 1280
    /// The old board's smallest tile height, so 1.5 tiles still fit.
    static let minRowHeight: CGFloat = 220
    static let maxRowHeight: CGFloat = 380

    static func columns(forWidth width: CGFloat) -> Int { width >= wideBreakpoint ? 4 : 2 }

    /// Places tiles in order, each in the first spot (top to bottom, left to
    /// right) where it fits, so a small tile fills a gap left by a big one.
    /// A tile wider than the grid is narrowed to fit.
    static func pack(_ sizes: [StatusTileSize], columns: Int) -> [TilePlacement] {
        let cols = max(1, columns)
        var taken: [[Bool]] = []
        func free(_ r: Int, _ c: Int) -> Bool { r >= taken.count || !taken[r][c] }

        var out: [TilePlacement] = []
        for size in sizes {
            let w = min(size.columns, cols), h = size.rows
            var row = 0
            search: while true {
                for col in 0...(cols - w) {
                    let fits = (row..<(row + h)).allSatisfy { r in (col..<(col + w)).allSatisfy { free(r, $0) } }
                    if fits {
                        while taken.count < row + h { taken.append(Array(repeating: false, count: cols)) }
                        for r in row..<(row + h) { for c in col..<(col + w) { taken[r][c] = true } }
                        out.append(TilePlacement(column: col, row: row, columns: w, rows: h))
                        break search
                    }
                }
                row += 1
            }
        }
        return out
    }

    /// Each placement's frame, from the top left of a grid `width` wide.
    static func frames(_ placements: [TilePlacement], columns: Int, width: CGFloat,
                       rowHeight: CGFloat, spacing: CGFloat) -> [CGRect] {
        let cols = CGFloat(max(1, columns))
        let colWidth = max(0, (width - spacing * (cols - 1)) / cols)
        return placements.map { p in
            CGRect(x: CGFloat(p.column) * (colWidth + spacing),
                   y: CGFloat(p.row) * (rowHeight + spacing),
                   width: colWidth * CGFloat(p.columns) + spacing * CGFloat(p.columns - 1),
                   height: rowHeight * CGFloat(p.rows) + spacing * CGFloat(p.rows - 1))
        }
    }

    static func rowCount(_ placements: [TilePlacement]) -> Int {
        placements.map { $0.row + $0.rows }.max() ?? 0
    }

    /// Rows share the height they're given, within limits: a short board
    /// doesn't stretch tiles past `maxRowHeight`, and a long one scrolls
    /// instead of squeezing them under `minRowHeight`.
    static func rowHeight(available: CGFloat, rows: Int, spacing: CGFloat) -> CGFloat {
        guard rows > 0 else { return maxRowHeight }
        let h = (available - spacing * CGFloat(rows - 1)) / CGFloat(rows)
        return min(maxRowHeight, max(minRowHeight, h))
    }
}

// MARK: - Rotation

/// Counts toward the next board while rotation runs.
struct BoardRotationClock: Equatable {
    private(set) var elapsed: TimeInterval = 0

    /// Rotation runs only when it's turned on, there's more than one board,
    /// and nothing asks it to hold: Space, edit mode, a focused tile, or an
    /// alert takeover.
    static func isRunning(settings: BoardRotationSettings, boardCount: Int,
                          userPaused: Bool, editing: Bool, focused: Bool,
                          takeover: Bool) -> Bool {
        settings.enabled && boardCount > 1 && !userPaused && !editing && !focused && !takeover
    }

    /// Adds `dt` while running. Returns true when the interval is up, and
    /// starts counting again.
    mutating func tick(_ dt: TimeInterval, interval: TimeInterval, running: Bool) -> Bool {
        guard running else { return false }
        elapsed += dt
        if elapsed >= interval {
            elapsed = 0
            return true
        }
        return false
    }

    /// After a manual switch, the full interval starts over.
    mutating func restart() { elapsed = 0 }

    /// 0 to 1, for the progress line.
    func progress(interval: TimeInterval) -> Double {
        guard interval > 0 else { return 0 }
        return min(1, max(0, elapsed / interval))
    }
}

// MARK: - Keys

enum BoardKeyCommand: Equatable {
    case previous, next
    /// 1 to 9: the board at that position.
    case jump(Int)
    case toggleRotation

    static let leftArrow: UInt16 = 123
    static let rightArrow: UInt16 = 124
    static let space: UInt16 = 49

    /// The board's keys: Left and Right arrows, 1 to 9, and Space. Keys held
    /// with Command, Option, or Control belong to menus and shortcuts.
    static func command(keyCode: UInt16, characters: String?,
                        modifiers: NSEvent.ModifierFlags) -> BoardKeyCommand? {
        if !modifiers.intersection([.command, .option, .control]).isEmpty { return nil }
        switch keyCode {
        case leftArrow:  return .previous
        case rightArrow: return .next
        case space:      return .toggleRotation
        default: break
        }
        guard let characters, characters.count == 1, let n = Int(characters), (1...9).contains(n) else { return nil }
        return .jump(n)
    }
}

// MARK: - Alert takeover

enum BoardTakeover: Equatable {
    /// macOS reports no usable network path.
    case internetDown(since: Date)
    /// Online, but the router stopped answering pings.
    case routerDown(since: Date)
    case latencySpike(ms: Double)

    /// Identifies one event, so Hide keeps it hidden until a new one starts.
    var key: String {
        switch self {
        case .internetDown(let since): return "down-\(since.timeIntervalSinceReferenceDate)"
        case .routerDown(let since):   return "router-\(since.timeIntervalSinceReferenceDate)"
        case .latencySpike:            return "spike"
        }
    }

    var isOutage: Bool {
        switch self {
        case .internetDown, .routerDown: return true
        case .latencySpike: return false
        }
    }

    var since: Date? {
        switch self {
        case .internetDown(let d), .routerDown(let d): return d
        case .latencySpike: return nil
        }
    }

    /// "Internet down · 0:42", "Router not responding · 1:05",
    /// "Latency spike · 380 ms".
    func headline(now: Date) -> String {
        switch self {
        case .internetDown(let since):
            return "Internet down · \(BoardTakeoverRules.durationText(now.timeIntervalSince(since)))"
        case .routerDown(let since):
            return "Router not responding · \(BoardTakeoverRules.durationText(now.timeIntervalSince(since)))"
        case .latencySpike(let ms):
            return "Latency spike · \(Int(ms.rounded())) ms"
        }
    }

    var detail: String {
        switch self {
        case .internetDown: return "Your Mac has no network connection. This goes away when it's back."
        case .routerDown:   return "Your router stopped answering. This goes away when it answers again."
        case .latencySpike: return "Your router is slow to answer. This goes away when it settles."
        }
    }
}

enum BoardTakeoverRules {
    /// A gateway ping this slow starts a spike banner...
    static let spikeStartMs: Double = 250
    /// ...and it stays until a ping comes back faster than this.
    static let spikeEndMs: Double = 150

    /// What the board should show over its tiles, from the same readings as
    /// the menu bar dot: macOS's network path, the gateway state judged over
    /// the ping window, and the latest gateway ping (nil for a timeout).
    /// An outage keeps the time it started across checks.
    static func decide(online: Bool, gatewayState: ConnectionHealth.GatewayState,
                       latestMs: Double?, previous: BoardTakeover?, now: Date) -> BoardTakeover? {
        let since = previous?.since ?? now
        if !online { return .internetDown(since: since) }
        if gatewayState == .notResponding { return .routerDown(since: since) }
        if let ms = latestMs {
            let wasSpike: Bool
            if case .latencySpike = previous { wasSpike = true } else { wasSpike = false }
            if ms >= spikeStartMs || (wasSpike && ms >= spikeEndMs) { return .latencySpike(ms: ms) }
        }
        return nil
    }

    /// "0:07", "4:32", "1:02:03".
    static func durationText(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
        return String(format: "%d:%02d", m, sec)
    }
}

// MARK: - Health tint

/// The faint wash behind the board.
enum BoardHealthTint: Equatable {
    case calm, degraded, outage

    static func choose(online: Bool, gatewayState: ConnectionHealth.GatewayState,
                       takeover: BoardTakeover?) -> BoardHealthTint {
        if !online || gatewayState == .notResponding || takeover?.isOutage == true { return .outage }
        if takeover != nil { return .degraded }
        switch gatewayState {
        case .slow, .unstable, .degraded: return .degraded
        case .healthy, .measuring, .notResponding: return .calm
        }
    }

    /// How strongly the theme's warning or danger color shows.
    var opacity: Double {
        switch self {
        case .calm:     return 0
        case .degraded: return 0.06
        case .outage:   return 0.10
        }
    }
}

// MARK: - Incidents

struct BoardIncident: Identifiable, Equatable {
    enum Source: Equatable { case alert, network, speedTest }

    let id: String
    let date: Date
    let source: Source
    let icon: String
    let title: String
    let detail: String
    let isWarning: Bool
}

enum BoardIncidentFeed {
    /// Alerts, network changes, and finished speed tests, newest first.
    /// "SNAP started" entries are left out.
    static func merge(alerts: [AlertEvent], changes: [NetworkChange],
                      speedTests: [SpeedResult], limit: Int = 30) -> [BoardIncident] {
        var out: [BoardIncident] = []
        for a in alerts {
            out.append(BoardIncident(id: "a-\(a.id)", date: a.date, source: .alert,
                                     icon: "exclamationmark.triangle.fill", title: a.title,
                                     detail: "\(a.metric.label) \(Int(a.value.rounded())) \(a.metric.unit)",
                                     isWarning: true))
        }
        for c in changes where c.kind != .started {
            out.append(BoardIncident(id: "n-\(c.id)", date: c.date, source: .network,
                                     icon: c.kind.icon, title: c.kind.title, detail: c.text,
                                     isWarning: c.kind.isWarning))
        }
        for s in speedTests {
            out.append(BoardIncident(id: "s-\(s.id)", date: s.date, source: .speedTest,
                                     icon: "speedometer", title: "Speed test",
                                     detail: String(format: "%.0f Mbps down, %.0f Mbps up, %.0f ms ping",
                                                    s.download, s.upload, s.ping),
                                     isWarning: false))
        }
        return Array(out.sorted { $0.date > $1.date }.prefix(limit))
    }
}

// MARK: - Store (persisted)

/// The Status Board's boards, saved as JSON under `key`. The 1.5 layout key
/// is read once to build the first board and is never deleted.
@MainActor
final class StatusBoardLayout: ObservableObject {
    static let shared = StatusBoardLayout(defaults: .standard)
    static let key = "com.sevagbardakjian.snap.statusBoards.v2"
    static let v1Key = "com.sevagbardakjian.snap.statusboardLayout.v1"

    /// The tiles a new Home board starts with (and Reset Status Board puts back).
    static var defaultLayout: [StatusTileKind] { StatusBoardTemplate.home.kinds }

    @Published private(set) var doc: StatusBoardsDocument
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        self.doc = Self.load(from: defaults)
    }

    static func load(from defaults: UserDefaults) -> StatusBoardsDocument {
        if let data = defaults.data(forKey: key),
           let doc = try? JSONDecoder().decode(StatusBoardsDocument.self, from: data),
           !doc.boards.isEmpty {
            return doc
        }
        return .migrated(fromV1: defaults.array(forKey: v1Key) as? [String])
    }

    var boards: [StatusBoard] { doc.boards }

    /// Applies a change and saves it, if anything changed.
    func update(_ change: (inout StatusBoardsDocument) -> Void) {
        var next = doc
        change(&next)
        guard next != doc else { return }
        doc = next
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(doc) else { return }
        defaults.set(data, forKey: Self.key)
    }

    /// Back to one Home board with the default tiles, rotation off.
    func reset() { update { $0 = .fresh() } }

    /// True if any board has a tile of this kind.
    func contains(_ kind: StatusTileKind) -> Bool { doc.contains(kind) }

    /// Adds a tile to the board in the main window (the SNMP tab's Pin).
    func addToMainBoard(_ kind: StatusTileKind) {
        guard let id = doc.boardID(for: .inWindow) else { return }
        update { $0.addTile(kind, to: id) }
    }
}
