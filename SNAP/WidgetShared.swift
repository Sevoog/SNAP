// WidgetShared.swift
// SNAP: what the app and its desktop widgets share
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Compiled into both SNAP and the SNAPWidgets extension. The app writes a
// small JSON snapshot of readings it already has into the app group
// container; the widgets only read it, and never contact the network.
// Everything here except the file and signature access is pure, for tests.

import Foundation
import Security

// MARK: - App group

/// The shared container's identifier. Developer ID apps on macOS use the
/// team-prefixed form "<Team ID>.com.sevagbardakjian.snap". The Team ID
/// isn't in the repository: the entitlements files say
/// $(TeamIdentifierPrefix), and at run time it's read from the code
/// signature. A build with no team (built from source, CI) has no group,
/// so the app skips the snapshot and the widgets show their empty state.
enum AppGroup {
    static let suffix = "com.sevagbardakjian.snap"
    static let appBundleID = "com.sevagbardakjian.snap"
    static let entitlementKey = "com.apple.security.application-groups"

    /// "<team>.com.sevagbardakjian.snap", or nil when `teamID` isn't a Team ID.
    static func identifier(teamID: String?) -> String? {
        guard let team = teamID?.trimmingCharacters(in: .whitespacesAndNewlines),
              isTeamID(team) else { return nil }
        return "\(team).\(suffix)"
    }

    /// Ten characters, uppercase letters and digits.
    static func isTeamID(_ s: String) -> Bool {
        s.count == 10 && s.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
    }

    /// The group to use: only when the signature has a team and the
    /// entitlements really list that team's group. Anything else would make
    /// macOS ask the user about accessing another app's data.
    static func resolve(teamID: String?, entitledGroups: [String]) -> String? {
        guard let id = identifier(teamID: teamID), entitledGroups.contains(id) else { return nil }
        return id
    }

    /// The Team ID in this process's own code signature, or nil when it's
    /// signed ad hoc or to run locally.
    static func signingTeamID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// The app groups this process is signed with.
    static func entitledGroups() -> [String] {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, entitlementKey as CFString, nil)
        else { return [] }
        return value as? [String] ?? []
    }

    /// This build's group, or nil without a team.
    static let current: String? = resolve(teamID: signingTeamID(), entitledGroups: entitledGroups())

    static func containerURL() -> URL? {
        guard let current else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: current)
    }
}

// MARK: - Widget kinds

enum WidgetKind: String, CaseIterable {
    case connection = "com.sevagbardakjian.snap.widget.connection"
    case speedTest  = "com.sevagbardakjian.snap.widget.speedTest"
    case bandwidth  = "com.sevagbardakjian.snap.widget.bandwidth"
    case favorites  = "com.sevagbardakjian.snap.widget.favorites"
    case overview   = "com.sevagbardakjian.snap.widget.overview"
}

// MARK: - Snapshot

/// What the widgets show. Only readings SNAP already takes: the menu bar
/// monitor's router pings and traffic counters, Wi-Fi from CoreWLAN, the
/// Dashboard's internet ping, speed test history, and favorites.
struct WidgetSnapshot: Codable, Equatable {
    static let formatVersion = 1
    /// Bounds on the lists, so the file stays small.
    static let maxHistory = 30
    static let maxFavorites = 4

    var version: Int = WidgetSnapshot.formatVersion
    var updatedAt: Date

    var isOnline: Bool
    /// The interface carrying the default route, like "en0".
    var interfaceName: String?
    var onWiFi: Bool = false
    /// Nil without Location access, or off Wi-Fi.
    var wifiName: String?
    var wifiBand: String?
    var wifiRSSI: Int?
    /// 0 to 100, from RSSI.
    var wifiQuality: Int?

    var routerLatencyMs: Double?
    var internetLatencyMs: Double?
    var internetCheckedAt: Date?
    /// Router pings, oldest first; nil is a ping with no reply.
    var latencyHistory: [Double?] = []

    /// 0 to 100, nil while measuring or offline.
    var healthScore: Int?
    var healthGrade: String
    var healthSummary: String

    var downMbps: Double = 0
    var upMbps: Double = 0
    var downHistory: [Double] = []
    var upHistory: [Double] = []

    var speedTest: SpeedTestResult?
    var favorites: [FavoriteItem] = []
    /// All favorites, including the ones not listed.
    var favoriteCount: Int = 0

    struct SpeedTestResult: Codable, Equatable {
        var date: Date
        var downMbps: Double
        var upMbps: Double
        var pingMs: Double
    }

    struct FavoriteItem: Codable, Equatable, Identifiable {
        enum State: String, Codable { case up, slow, down, unknown }
        var id: UUID
        var label: String
        var state: State
        var latencyMs: Double?
        var checkedAt: Date?
        /// When it was first seen down, while it's down.
        var downSince: Date?
    }

    static func encode(_ snapshot: WidgetSnapshot) throws -> Data {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        enc.outputFormatting = [.sortedKeys]
        return try enc.encode(snapshot)
    }

    /// Nil for anything unreadable or written by a different format version.
    static func decode(_ data: Data) -> WidgetSnapshot? {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        guard let s = try? dec.decode(WidgetSnapshot.self, from: data),
              s.version == formatVersion else { return nil }
        return s
    }
}

// MARK: - Requests from widget buttons

/// A widget button's request to the app, left in the container for the
/// app to pick up. Only fresh requests count, so an old "Run test" can't
/// start a speed test later on its own.
struct WidgetRequest: Codable, Equatable {
    enum Action: String, Codable { case runSpeedTest, refresh }
    static let maxAge: TimeInterval = 60

    var action: Action
    var requestedAt: Date

    func isFresh(now: Date) -> Bool {
        abs(now.timeIntervalSince(requestedAt)) <= Self.maxAge
    }

    /// The Darwin notification a widget posts after leaving a request.
    static func notificationName(group: String?) -> String? {
        group.map { "\($0).widget-request" }
    }
}

// MARK: - Files in the container

/// What the Speed Test widget shows while a test is starting, running, or
/// just failed. The widget's Run test button writes "starting" the moment
/// it's pressed; SNAP updates it as the test moves along and clears it when
/// the test ends.
struct WidgetSpeedTestStatus: Codable, Equatable {
    enum State: String, Codable { case starting, measuring, failed }
    var state: State
    /// "Starting…", "Measuring download…", or why a test failed
    var detail: String
    var startedAt: Date

    /// A "starting" or "measuring" status older than this is ignored, in
    /// case SNAP quit or never got the request.
    static let activeFor: TimeInterval = 3 * 60
    /// How long a failure stays on the widget.
    static let failedFor: TimeInterval = 10 * 60

    enum Display: Equatable { case none, running(detail: String, since: Date), failed(String) }

    /// What the widget should show now. Pure, for tests.
    static func display(_ status: WidgetSpeedTestStatus?, now: Date) -> Display {
        guard let status else { return .none }
        let age = now.timeIntervalSince(status.startedAt)
        switch status.state {
        case .starting, .measuring:
            return age <= activeFor ? .running(detail: status.detail, since: status.startedAt) : .none
        case .failed:
            return age <= failedFor ? .failed(status.detail) : .none
        }
    }

    /// When the widget should look again without being told (the status
    /// expires), or nil.
    func expiresAt() -> Date? {
        switch state {
        case .starting, .measuring: return startedAt.addingTimeInterval(Self.activeFor + 1)
        case .failed: return startedAt.addingTimeInterval(Self.failedFor + 1)
        }
    }
}

struct WidgetSnapshotStore {
    static let snapshotFile = "widget-snapshot.json"
    static let requestFile = "widget-request.json"
    static let speedTestStatusFile = "widget-speedtest.json"

    let directory: URL

    /// The app group container, or nil without a team.
    static var shared: WidgetSnapshotStore? {
        AppGroup.containerURL().map { WidgetSnapshotStore(directory: $0) }
    }

    var snapshotURL: URL { directory.appendingPathComponent(Self.snapshotFile) }
    var requestURL: URL { directory.appendingPathComponent(Self.requestFile) }
    var speedTestStatusURL: URL { directory.appendingPathComponent(Self.speedTestStatusFile) }

    func writeSpeedTestStatus(_ status: WidgetSpeedTestStatus?) {
        guard let status else {
            try? FileManager.default.removeItem(at: speedTestStatusURL)
            return
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        try? enc.encode(status).write(to: speedTestStatusURL, options: .atomic)
    }

    func readSpeedTestStatus() -> WidgetSpeedTestStatus? {
        guard let data = try? Data(contentsOf: speedTestStatusURL) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        return try? dec.decode(WidgetSpeedTestStatus.self, from: data)
    }

    func write(_ snapshot: WidgetSnapshot) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try WidgetSnapshot.encode(snapshot).write(to: snapshotURL, options: .atomic)
    }

    func read() -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: snapshotURL) else { return nil }
        return WidgetSnapshot.decode(data)
    }

    func writeRequest(_ request: WidgetRequest) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        try enc.encode(request).write(to: requestURL, options: .atomic)
    }

    /// Reads and removes the pending request.
    func takeRequest() -> WidgetRequest? {
        guard let data = try? Data(contentsOf: requestURL) else { return nil }
        try? FileManager.default.removeItem(at: requestURL)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        return try? dec.decode(WidgetRequest.self, from: data)
    }
}

// MARK: - What a widget shows

enum WidgetDisplay: Equatable {
    /// No snapshot: "Open SNAP to start".
    case empty
    /// A snapshot, but nothing for this widget yet (no favorites, no test).
    case nothingYet(String)
    case ready

    static func state(for kind: WidgetKind, snapshot: WidgetSnapshot?) -> WidgetDisplay {
        guard let snapshot else { return .empty }
        switch kind {
        case .favorites where snapshot.favorites.isEmpty:
            return .nothingYet("Add favorites in SNAP to see them here.")
        case .speedTest where snapshot.speedTest == nil:
            return .nothingYet("No speed test yet.")
        default:
            return .ready
        }
    }
}

// MARK: - Text

enum WidgetText {
    static let emptyTitle = "Open SNAP to start"
    static let emptyDetail = "Widgets show what SNAP measures while it's running."
    static let missing = "--"

    /// "just now", "1 min ago", "12 min ago", "3 h ago", "2 days ago".
    static func ago(_ date: Date, now: Date) -> String {
        let secs = max(0, now.timeIntervalSince(date))
        if secs < 60 { return "just now" }
        let mins = Int(secs / 60)
        if mins < 60 { return "\(mins) min ago" }
        let hours = mins / 60
        if hours < 24 { return "\(hours) h ago" }
        let days = hours / 24
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }

    /// "Updated 3 min ago".
    static func updated(_ date: Date, now: Date) -> String {
        "Updated \(ago(date, now: now))"
    }

    /// "12 ms", "<1 ms", or "--".
    static func latency(_ ms: Double?) -> String {
        guard let ms, ms.isFinite, ms >= 0 else { return missing }
        if ms < 1 { return "<1 ms" }
        return "\(Int(ms.rounded())) ms"
    }

    /// "940", "38", "4.2", "0.3": whole numbers from 10 up.
    static func mbps(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "0" }
        if value >= 10 { return "\(Int(value.rounded()))" }
        return String(format: "%.1f", value)
    }

    /// Bytes per second as megabits per second.
    static func mbps(bytesPerSecond: Double) -> Double {
        max(0, bytesPerSecond) * 8 / 1_000_000
    }

    /// "Home Network, 5 GHz", "Wi-Fi, 5 GHz", "Wi-Fi", "Ethernet", "Offline".
    static func network(_ s: WidgetSnapshot) -> String {
        guard s.isOnline else { return "Offline" }
        guard s.onWiFi else {
            if let name = s.interfaceName, name.hasPrefix("utun") { return "VPN" }
            return s.interfaceName == nil ? "Online" : "Ethernet"
        }
        let name = s.wifiName ?? "Wi-Fi"
        guard let band = s.wifiBand else { return name }
        return "\(name), \(band)"
    }

    /// A favorite's right-hand text: "12 ms", "Down 5 min", "Down", "Not checked".
    static func favorite(_ f: WidgetSnapshot.FavoriteItem, now: Date) -> String {
        switch f.state {
        case .down:
            guard let since = f.downSince else { return "Down" }
            let mins = Int(max(0, now.timeIntervalSince(since)) / 60)
            if mins < 1 { return "Down" }
            if mins < 60 { return "Down \(mins) min" }
            return "Down \(mins / 60) h"
        case .up, .slow:
            return latency(f.latencyMs)
        case .unknown:
            return "Not checked"
        }
    }

    /// "-58 dBm, 70%" or "--".
    static func signal(rssi: Int?, quality: Int?) -> String {
        guard let rssi, rssi != 0 else { return missing }
        guard let quality else { return "\(rssi) dBm" }
        return "\(rssi) dBm, \(quality)%"
    }
}

// MARK: - When to reload widgets

/// Whether a new snapshot differs enough from the one a widget last showed
/// to be worth a reload. Small wobbles in latency or traffic aren't.
enum WidgetChange {
    /// Latency moved by at least 5 ms and 30%, or appeared or went away.
    static func latencyChanged(_ a: Double?, _ b: Double?) -> Bool {
        switch (a, b) {
        case (nil, nil): return false
        case let (x?, y?):
            let d = abs(x - y)
            return d >= 5 && d >= 0.3 * max(x, y)
        default: return true
        }
    }

    /// Traffic moved by at least 1 Mbps and 50%.
    static func rateChanged(_ a: Double, _ b: Double) -> Bool {
        let d = abs(a - b)
        return d >= 1 && d >= 0.5 * max(a, b)
    }

    static func isSignificant(_ kind: WidgetKind, from old: WidgetSnapshot, to new: WidgetSnapshot) -> Bool {
        if old.isOnline != new.isOnline { return true }
        switch kind {
        case .connection:
            return old.healthGrade != new.healthGrade
                || old.wifiName != new.wifiName || old.wifiBand != new.wifiBand || old.onWiFi != new.onWiFi
                || latencyChanged(old.internetLatencyMs, new.internetLatencyMs)
                || latencyChanged(old.routerLatencyMs, new.routerLatencyMs)
        case .speedTest:
            return old.speedTest != new.speedTest
        case .bandwidth:
            return old.interfaceName != new.interfaceName
                || rateChanged(old.downMbps, new.downMbps) || rateChanged(old.upMbps, new.upMbps)
        case .favorites:
            guard old.favorites.map(\.id) == new.favorites.map(\.id),
                  old.favorites.map(\.label) == new.favorites.map(\.label) else { return true }
            return zip(old.favorites, new.favorites).contains { o, n in
                o.state != n.state || (n.state != .down && latencyChanged(o.latencyMs, n.latencyMs))
            }
        case .overview:
            if old.healthGrade != new.healthGrade || old.speedTest != new.speedTest { return true }
            if abs((old.healthScore ?? -100) - (new.healthScore ?? -100)) >= 5 { return true }
            if abs((old.wifiQuality ?? -100) - (new.wifiQuality ?? -100)) >= 10 { return true }
            return latencyChanged(old.internetLatencyMs, new.internetLatencyMs)
                || latencyChanged(old.routerLatencyMs, new.routerLatencyMs)
        }
    }
}

/// Limits how often the app asks WidgetKit to reload each kind of widget:
/// at most every `minInterval` for a significant change, and every
/// `forcedInterval` for a Refresh request.
struct WidgetReloadThrottle {
    var minInterval: TimeInterval = 30
    var forcedInterval: TimeInterval = 5
    private(set) var lastReload: [WidgetKind: Date] = [:]
    private(set) var lastShown: [WidgetKind: WidgetSnapshot] = [:]

    /// The kinds to reload now for `snapshot`.
    func due(_ snapshot: WidgetSnapshot, now: Date, force: Bool = false) -> [WidgetKind] {
        WidgetKind.allCases.filter { kind in
            guard let at = lastReload[kind], let shown = lastShown[kind] else { return true }
            let elapsed = now.timeIntervalSince(at)
            if force { return elapsed >= forcedInterval }
            return elapsed >= minInterval && WidgetChange.isSignificant(kind, from: shown, to: snapshot)
        }
    }

    /// Notes that `kinds` were reloaded with `snapshot`.
    mutating func record(_ kinds: [WidgetKind], snapshot: WidgetSnapshot, now: Date) {
        for kind in kinds {
            lastReload[kind] = now
            lastShown[kind] = snapshot
        }
    }
}
