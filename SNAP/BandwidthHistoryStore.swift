// BandwidthHistoryStore.swift
// SNAP — Persistent bandwidth + quality sample store
// Created by Sevag Bardakjian
// Copyright © 2025 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// SQLite-backed rolling history of bandwidth + quality samples (RX/TX bps,
// latency, jitter, packet loss, retransmit rate, DNS latency, quality
// score) so the Bandwidth Monitor view can show:
//   • Live (last 60s)               — straight from BandwidthMonitor.samples
//   • 5 minutes  → raw samples
//   • 1 hour     → 30-second buckets
//   • 6 hours    → 2-minute buckets
//   • 24 hours   → 5-minute buckets
//   • 7 days     → 30-minute buckets
//
// Storage: ~/Library/Application Support/SNAP/bandwidth.sqlite
// Retention: 7, 30 (the default) or 90 days, chosen in Settings > History &
// Data. Older rows are deleted when the store opens, when the choice changes,
// and about once an hour while the monitor writes. The freed space goes back
// to the disk (incremental vacuum), so the file shrinks after a prune.

import Foundation
import SQLite3

// MARK: - Public types

struct HistorySample: Hashable {
    let ts: Date
    let iface: String
    let rxBps: Double
    let txBps: Double
    let latencyMs: Double?
    let jitterMs: Double?
    let lossPct: Double?
    let retransmitPct: Double?
    let dnsLatencyMs: Double?
    let quality: Int?
}

enum HistoryRange: String, CaseIterable, Identifiable {
    case live  = "Live"
    case m5    = "5 min"
    case h1    = "1 h"
    case h6    = "6 h"
    case d1    = "24 h"
    case d7    = "7 d"

    var id: String { rawValue }

    /// Window length in seconds. Live shows ~last 60s from the in-memory buffer.
    var windowSeconds: TimeInterval {
        switch self {
        case .live: return 60
        case .m5:   return 300
        case .h1:   return 3600
        case .h6:   return 21_600
        case .d1:   return 86_400
        case .d7:   return 604_800
        }
    }

    /// Aggregation bucket size in seconds. Zero = no aggregation.
    /// Picked so each range renders ~120 points on the chart.
    var bucketSeconds: Int {
        switch self {
        case .live, .m5: return 0      // raw
        case .h1:        return 30
        case .h6:        return 120
        case .d1:        return 300
        case .d7:        return 1800
        }
    }

    /// Should the chart auto-update with live samples (true) or be frozen
    /// at the time of selection (false)?
    var isLive: Bool { self == .live }
}

// MARK: - Store

/// How long bandwidth history is kept. Chosen in Settings > History & Data.
enum BandwidthRetention: Int, CaseIterable, Identifiable {
    case week = 7
    case month = 30
    case quarter = 90

    static let key = "com.sevagbardakjian.snap.bandwidth.retentionDays"
    /// The fixed value before 1.6.0.
    static let standard: BandwidthRetention = .month

    var id: Int { rawValue }
    var days: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue) * 86_400 }
    var label: String { "\(rawValue) days" }

    /// The saved choice, or 30 days when there's none (or it isn't one of the choices).
    static func current(_ defaults: UserDefaults = .standard) -> BandwidthRetention {
        BandwidthRetention(rawValue: defaults.integer(forKey: key)) ?? standard
    }

    static func save(_ choice: BandwidthRetention, _ defaults: UserDefaults = .standard) {
        defaults.set(choice.rawValue, forKey: key)
    }
}

final class BandwidthHistoryStore {
    /// The test host keeps its history in memory, so tests never touch the real file.
    static let shared = BandwidthHistoryStore(file: AppInfo.isRunningTests ? nil : defaultFile,
                                              retention: .current())

    /// `shared`, unless its file doesn't exist yet: then nil, so Settings can
    /// show and clear history without creating an empty database.
    static var existingShared: BandwidthHistoryStore? {
        if AppInfo.isRunningTests { return shared }
        return FileManager.default.fileExists(atPath: defaultFile.path) ? shared : nil
    }

    static var defaultFile: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport.appendingPathComponent("SNAP", isDirectory: true)
            .appendingPathComponent("bandwidth.sqlite")
    }

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "snap.bandwidth.history", qos: .utility)
    /// nil: an in-memory database.
    let file: URL?

    /// How long rows are kept. Set by `applyRetention`; read on `queue`.
    private var retention: BandwidthRetention
    /// When old rows were last deleted. Read and written on `queue`.
    private var lastPrune = Date.distantPast
    /// While the monitor writes (one row a second), old rows are deleted
    /// this often. Before 1.6.0 they were deleted only at launch.
    static let pruneInterval: TimeInterval = 3_600
    /// How long a write waits for another copy of SNAP (an installed copy
    /// and a development build share the file) before giving up.
    static let busyTimeoutMs: Int32 = 5_000

    /// Why the last write failed, or nil when it worked. Read and written on `queue`.
    private var writeProblem: String?
    /// Posted on the main queue when writes start failing (`object` is the
    /// reason, a String) or work again (`object` is nil).
    static let writeProblemChanged = Notification.Name("com.sevagbardakjian.snap.bandwidthHistoryWriteProblem")

    /// Opens (or creates) the database at `file` and deletes rows older than
    /// `retention`. A nil file keeps everything in memory.
    init(file: URL?, retention: BandwidthRetention) {
        self.file = file
        self.retention = retention
        if let file {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
        }
        open()
        createSchema()
        applyRetention(retention)
    }

    deinit {
        if let db = db { sqlite3_close(db) }
    }

    // MARK: Open / schema

    /// The open's result, so each write while the database couldn't be
    /// opened reports why ("History isn't being saved: ...").
    private var openResult: Int32 = SQLITE_OK

    private func open() {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let path = file?.path ?? ":memory:"
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        openResult = rc
        if rc != SQLITE_OK {
            NSLog("SNAP: BandwidthHistoryStore failed to open \(path): \(rc)")
            sqlite3_close(db)   // a failed open still hands back a handle
            db = nil
        } else {
            // Wait for another copy of SNAP instead of failing at once.
            sqlite3_busy_timeout(db, Self.busyTimeoutMs)
            // A new file gives freed pages back to the disk. Must come before
            // the first table; an existing file is switched in reclaimSpace().
            exec("PRAGMA auto_vacuum=INCREMENTAL")
            // Larger cache + WAL for better concurrent read while writing.
            exec("PRAGMA journal_mode=WAL")
            exec("PRAGMA synchronous=NORMAL")
            // Shrink the -wal file back after a checkpoint
            exec("PRAGMA journal_size_limit=4194304")
        }
    }

    private func createSchema() {
        exec("""
        CREATE TABLE IF NOT EXISTS samples (
            ts        REAL    NOT NULL,
            iface     TEXT    NOT NULL,
            rx_bps    REAL    NOT NULL,
            tx_bps    REAL    NOT NULL,
            lat_ms    REAL,
            jit_ms    REAL,
            loss_pct  REAL,
            retx_pct  REAL,
            dns_ms    REAL,
            quality   INTEGER
        )
        """)
        exec("CREATE INDEX IF NOT EXISTS idx_samples_ts ON samples(ts)")
        exec("CREATE INDEX IF NOT EXISTS idx_samples_iface_ts ON samples(iface, ts)")
    }

    /// Deletes rows older than `retention` and gives the space back. Runs
    /// when the store opens and when the choice changes in Settings; while
    /// the monitor writes, `insert` repeats it every `pruneInterval`.
    func applyRetention(_ retention: BandwidthRetention, now: Date = Date()) {
        queue.async { [weak self] in
            guard let self else { return }
            self.retention = retention
            self.prune(now: now)
        }
    }

    /// Call on `queue`.
    private func prune(now: Date) {
        lastPrune = now
        guard let db else { return }
        let cutoff = now.addingTimeInterval(-retention.seconds).timeIntervalSince1970
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM samples WHERE ts < ?1", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_double(stmt, 1, cutoff)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        if sqlite3_changes(db) > 0 { reclaimSpace() }
    }

    /// Prunes when the last prune was `pruneInterval` or more ago. Call on `queue`.
    private func pruneIfDue(now: Date) {
        if now.timeIntervalSince(lastPrune) >= Self.pruneInterval { prune(now: now) }
    }

    /// Gives free pages back to the disk. A file from before 1.6.0 has no
    /// auto-vacuum, and switching it on takes one full VACUUM; that runs only
    /// once a quarter of the file is free space (and at least 4 MB), since
    /// it rewrites the whole file. After that each prune frees its pages
    /// with a quick incremental vacuum. Call on `queue`.
    private func reclaimSpace() {
        let pages = pragmaInt("page_count")
        let free = pragmaInt("freelist_count")
        if pragmaInt("auto_vacuum") == 2 {
            if free > 0 { exec("PRAGMA incremental_vacuum") }
        } else if Self.worthVacuuming(pages: pages, freePages: free, pageSize: pragmaInt("page_size")) {
            exec("PRAGMA auto_vacuum=INCREMENTAL")
            exec("VACUUM")
        } else {
            return
        }
        // VACUUM and big deletes go through the -wal file; empty it now
        exec("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    /// Whether a full VACUUM is worth rewriting the file for.
    static func worthVacuuming(pages: Int, freePages: Int, pageSize: Int) -> Bool {
        guard pages > 0, freePages > 0 else { return false }
        return freePages * 4 >= pages && freePages * Swift.max(pageSize, 512) >= 4 * 1_048_576
    }

    /// One integer PRAGMA, or 0. Call on `queue`.
    private func pragmaInt(_ name: String) -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA \(name)", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// Pages in the file and how many are free, for tests and the size shown in Settings.
    func storageStats() -> (pages: Int, freePages: Int, autoVacuum: Int) {
        queue.sync { (pragmaInt("page_count"), pragmaInt("freelist_count"), pragmaInt("auto_vacuum")) }
    }

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        guard let db = db else { return false }
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let msg = err.flatMap { String(cString: $0) } ?? "?"
            NSLog("SNAP: SQL exec failed: \(msg) — \(sql)")
            sqlite3_free(err)
            return false
        }
        return true
    }

    // MARK: Insert

    /// Insert one sample. Called from BandwidthMonitor on the main actor;
    /// the actual SQL write happens off-thread via the serial queue. Old
    /// rows are pruned along the way when one is due (`now` is for tests).
    func insert(_ s: HistorySample, now: Date = Date()) {
        let ts = s.ts.timeIntervalSince1970
        let iface = s.iface
        let rx = s.rxBps
        let tx = s.txBps
        let lat = s.latencyMs
        let jit = s.jitterMs
        let loss = s.lossPct
        let retx = s.retransmitPct
        let dns = s.dnsLatencyMs
        let qual = s.quality

        queue.async { [weak self] in
            guard let self = self else { return }
            guard let db = self.db else {
                // Couldn't open the database: say so instead of dropping
                // every sample without a word
                self.noteWrite(self.openResult == SQLITE_OK ? SQLITE_CANTOPEN : self.openResult)
                return
            }
            var stmt: OpaquePointer?
            let sql = "INSERT INTO samples (ts, iface, rx_bps, tx_bps, lat_ms, jit_ms, loss_pct, retx_pct, dns_ms, quality) VALUES (?,?,?,?,?,?,?,?,?,?)"
            var rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            defer {
                sqlite3_finalize(stmt)
                self.noteWrite(rc)
                if rc == SQLITE_DONE { self.pruneIfDue(now: now) }
            }
            guard rc == SQLITE_OK else { return }
            sqlite3_bind_double(stmt, 1, ts)
            sqlite3_bind_text(stmt, 2, iface, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, rx)
            sqlite3_bind_double(stmt, 4, tx)
            Self.bindOptionalDouble(stmt, 5, lat)
            Self.bindOptionalDouble(stmt, 6, jit)
            Self.bindOptionalDouble(stmt, 7, loss)
            Self.bindOptionalDouble(stmt, 8, retx)
            Self.bindOptionalDouble(stmt, 9, dns)
            if let q = qual { sqlite3_bind_int(stmt, 10, Int32(q)) } else { sqlite3_bind_null(stmt, 10) }
            rc = sqlite3_step(stmt)
        }
    }

    /// Why a write with result `rc` failed, in words for the Bandwidth
    /// Monitor, or nil when it worked.
    static func writeProblem(for rc: Int32) -> String? {
        switch rc & 0xFF {   // the primary result code
        case SQLITE_OK, SQLITE_DONE, SQLITE_ROW: return nil
        case SQLITE_FULL:               return "the disk is full"
        case SQLITE_BUSY, SQLITE_LOCKED: return "another copy of SNAP is using the history file"
        case SQLITE_READONLY, SQLITE_PERM, SQLITE_CANTOPEN: return "SNAP can't write to the history file"
        case SQLITE_IOERR:              return "the disk reported an error"
        case SQLITE_CORRUPT, SQLITE_NOTADB: return "the history file is damaged"
        default:                        return "a database error (code \(rc))"
        }
    }

    /// Records a write's result. Logs and posts only when writes start
    /// failing or work again, not once a second. Call on `queue`.
    private func noteWrite(_ rc: Int32) {
        let problem = Self.writeProblem(for: rc)
        guard problem != writeProblem else { return }
        writeProblem = problem
        if let problem { NSLog("SNAP: bandwidth history write failed (\(rc)): \(problem)") }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.writeProblemChanged, object: problem)
        }
    }

    /// Why history isn't being saved right now, or nil, handed back on the main queue.
    func currentWriteProblem(completion: @escaping (String?) -> Void) {
        queue.async { [weak self] in
            let p = self?.writeProblem
            DispatchQueue.main.async { completion(p) }
        }
    }

    // MARK: Query

    /// Synchronously fetch samples for an interface over a time range, with
    /// optional aggregation. Called off the main thread from a Task.
    func samples(iface: String, range: HistoryRange) -> [HistorySample] {
        let now = Date()
        let from = now.addingTimeInterval(-range.windowSeconds).timeIntervalSince1970
        let to   = now.timeIntervalSince1970

        return queue.sync {
            guard let db = db else { return [] }
            let bucket = range.bucketSeconds

            let sql: String
            if bucket == 0 {
                sql = """
                SELECT ts, iface, rx_bps, tx_bps, lat_ms, jit_ms, loss_pct, retx_pct, dns_ms, quality
                FROM samples
                WHERE iface = ?1 AND ts >= ?2 AND ts <= ?3
                ORDER BY ts
                """
            } else {
                // CAST(ts / bucket) * bucket gives the bucket start time.
                sql = """
                SELECT
                    CAST(ts / \(bucket) AS INTEGER) * \(bucket) AS bucket_ts,
                    iface,
                    AVG(rx_bps), AVG(tx_bps),
                    AVG(lat_ms), AVG(jit_ms), AVG(loss_pct), AVG(retx_pct), AVG(dns_ms),
                    CAST(AVG(quality) AS INTEGER)
                FROM samples
                WHERE iface = ?1 AND ts >= ?2 AND ts <= ?3
                GROUP BY bucket_ts
                ORDER BY bucket_ts
                """
            }

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, iface, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, from)
            sqlite3_bind_double(stmt, 3, to)

            var out: [HistorySample] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let ts    = sqlite3_column_double(stmt, 0)
                let iface = String(cString: sqlite3_column_text(stmt, 1))
                let rx    = sqlite3_column_double(stmt, 2)
                let tx    = sqlite3_column_double(stmt, 3)
                let lat   = Self.columnOptionalDouble(stmt, 4)
                let jit   = Self.columnOptionalDouble(stmt, 5)
                let loss  = Self.columnOptionalDouble(stmt, 6)
                let retx  = Self.columnOptionalDouble(stmt, 7)
                let dns   = Self.columnOptionalDouble(stmt, 8)
                let quality: Int? = sqlite3_column_type(stmt, 9) == SQLITE_NULL
                    ? nil : Int(sqlite3_column_int(stmt, 9))
                out.append(HistorySample(
                    ts: Date(timeIntervalSince1970: ts),
                    iface: iface,
                    rxBps: rx, txBps: tx,
                    latencyMs: lat, jitterMs: jit,
                    lossPct: loss, retransmitPct: retx,
                    dnsLatencyMs: dns, quality: quality
                ))
            }
            return out
        }
    }

    /// Total row count. Blocks until the count is done (a full scan), so
    /// views use `rowCount(completion:)`.
    func rowCount() -> Int {
        queue.sync { countRows() }
    }

    /// Call on `queue`.
    private func countRows() -> Int {
        guard let db = db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM samples", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int64(stmt, 0))
        }
        return 0
    }

    /// The row count, worked out off the main thread and handed back on it.
    func rowCount(completion: @escaping (Int) -> Void) {
        queue.async { [weak self] in
            let n = self?.countRows() ?? 0
            DispatchQueue.main.async { completion(n) }
        }
    }

    /// Bytes on disk: the database and its -wal and -shm files.
    var sizeOnDisk: Int64 {
        guard let file else { return 0 }
        let fm = FileManager.default
        return [file.path, file.path + "-wal", file.path + "-shm"].reduce(Int64(0)) { total, path in
            let size = (try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
            return total + size
        }
    }

    /// Wipe all rows (used by user-initiated "Clear history" action).
    func clearAll() {
        queue.async { [weak self] in
            guard let db = self?.db else { return }
            sqlite3_exec(db, "DELETE FROM samples", nil, nil, nil)
            sqlite3_exec(db, "VACUUM", nil, nil, nil)
            sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
        }
    }

    // MARK: SQLite C glue

    // SQLite needs a stable lifetime for bound text — use the magic
    // SQLITE_TRANSIENT sentinel so it makes its own copy.
    private static let SQLITE_TRANSIENT = unsafeBitCast(
        OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self
    )

    private static func bindOptionalDouble(_ stmt: OpaquePointer?,
                                           _ idx: Int32,
                                           _ value: Double?) {
        if let v = value {
            sqlite3_bind_double(stmt, idx, v)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private static func columnOptionalDouble(_ stmt: OpaquePointer?, _ idx: Int32) -> Double? {
        if sqlite3_column_type(stmt, idx) == SQLITE_NULL { return nil }
        return sqlite3_column_double(stmt, idx)
    }
}
