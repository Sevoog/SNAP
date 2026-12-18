// SpeedTestHistory.swift
// SNAP v1.1 — Persistent speed test history via UserDefaults
// Created by Sevag Bardakjian
// Copyright © 2025-2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import Foundation
import SwiftUI

// MARK: - Persistent SpeedResult

struct SpeedResult: Identifiable, Hashable, Codable {
    static func == (lhs: SpeedResult, rhs: SpeedResult) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    var id: UUID = UUID()
    var date: Date
    var download: Double
    var upload: Double
    var ping: Double
    var jitter: Double
    var provider: String
    var testSize: String
}

// MARK: - History Store

final class SpeedTestHistoryStore: ObservableObject {
    static let shared = SpeedTestHistoryStore()
    /// Before 1.6.0 this was "snap_speed_history"; PreferenceMigration moves it.
    static let defaultKey = "com.sevagbardakjian.snap.speedTest.history.v1"
    private let key: String
    private let defaults: UserDefaults

    @Published private(set) var results: [SpeedResult] = []

    /// Tests pass their own defaults.
    init(defaults: UserDefaults = .standard, key: String = SpeedTestHistoryStore.defaultKey) {
        self.defaults = defaults
        self.key = key
        load()
    }

    func add(_ result: SpeedResult) {
        results.insert(result, at: 0)   // newest first
        if results.count > 100 { results = Array(results.prefix(100)) }
        save()
    }

    func clear() {
        results = []
        defaults.removeObject(forKey: key)
    }

    /// The whole history. The Speed Test toolbar exports just the latest
    /// test with `csv(for:)` / `json(for:)`.
    func exportCSV() -> String { Self.csv(for: results) }

    func exportJSON() -> String { Self.json(for: results) }

    static func csv(for results: [SpeedResult]) -> String {
        var csv = "Date,Provider,Size,Download (Mbps),Upload (Mbps),Ping (ms),Jitter (ms)\n"
        for r in results {
            let d = ISO8601DateFormatter().string(from: r.date)
            csv += "\(d),\(r.provider),\(r.testSize),\(String(format:"%.2f",r.download)),\(String(format:"%.2f",r.upload)),\(String(format:"%.1f",r.ping)),\(String(format:"%.1f",r.jitter))\n"
        }
        return csv
    }

    static func json(for results: [SpeedResult]) -> String {
        let dicts = results.map { r -> [String: Any] in
            ["id": r.id.uuidString,
             "date": ISO8601DateFormatter().string(from: r.date),
             "provider": r.provider,
             "testSize": r.testSize,
             "download": r.download,
             "upload": r.upload,
             "ping": r.ping,
             "jitter": r.jitter]
        }
        let payload: [String: Any] = [
            "app": "SNAP",
            "exported": ISO8601DateFormatter().string(from: Date()),
            "results": dicts
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: .prettyPrinted),
              let str = String(data: data, encoding: .utf8) else { return "[]" }
        return str
    }

    private func save() {
        if let data = try? JSONEncoder().encode(results) {
            defaults.set(data, forKey: key)
        }
    }

    private func load() {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([SpeedResult].self, from: data) else { return }
        results = decoded
    }
}

// MARK: - iPerf3 (LAN) history

struct IperfHistoryEntry: Identifiable, Codable, Equatable {
    var id = UUID()
    var date: Date
    var server: String
    var port: String
    var direction: IperfDirection   // .upload or .download (a "Both" test saves two)
    var streams: Int
    var seconds: Int
    var receiverBps: Double
    var retransmits: Int?
    var linkMbps: Double?
}

/// Kept apart from the internet results: the Status Board's Speed Test tile
/// and the internet history graph only show internet tests.
final class IperfHistoryStore: ObservableObject {
    static let shared = IperfHistoryStore()
    /// Before 1.6.0 this was "snap_iperf_history"; PreferenceMigration moves it.
    static let defaultKey = "com.sevagbardakjian.snap.iperf.history.v1"
    private let key: String
    private let defaults: UserDefaults
    @Published private(set) var entries: [IperfHistoryEntry] = []

    /// Tests pass their own defaults.
    init(defaults: UserDefaults = .standard, key: String = IperfHistoryStore.defaultKey) {
        self.defaults = defaults
        self.key = key
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([IperfHistoryEntry].self, from: data) {
            entries = decoded
        }
    }

    func add(_ entry: IperfHistoryEntry) {
        entries.insert(entry, at: 0)   // newest first
        if entries.count > 100 { entries = Array(entries.prefix(100)) }
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
    }

    func clear() {
        entries = []
        defaults.removeObject(forKey: key)
    }
}
