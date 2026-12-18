// FavoritesManager.swift
// SNAP — Pinned hosts with periodic liveness check
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Stores up to 10 favorite hosts (label + host string) and re-pings each one
// every 30 seconds (10 while a Status Board shows) via `/sbin/ping -c 1`,
// but only while something shows them: the main window or a Status Board.
// The menu bar popover doesn't show favorites, so it doesn't ping them.
// See `FavoritesSchedule`.
// Surfaced on the Dashboard via `FavoritesDashCard` and populated by the
// right-click "Add to Favorites" action.

import Foundation
import SwiftUI

struct Favorite: Identifiable, Hashable, Codable {
    let id: UUID
    var label: String
    var host: String
    var addedAt: Date

    init(label: String, host: String) {
        self.id = UUID()
        self.label = label
        self.host = host
        self.addedAt = Date()
    }
}

struct FavoriteStatus: Equatable {
    enum State { case unknown, ok, slow, bad }
    var state: State = .unknown
    var rttMs: Double?
    var lastChecked: Date?
}

/// What's on screen that can show favorites' status.
struct FavoritesWatchers: Equatable {
    var mainWindow = false
    var popover = false
    var inWindowBoard = false
    var detachedBoard = false
}

/// When favorites are pinged. Pure, for tests.
enum FavoritesSchedule {
    /// A Status Board counts as showing when it's detached, or open in a
    /// main window that can be seen.
    static func boardShowing(_ w: FavoritesWatchers) -> Bool {
        w.detachedBoard || (w.inWindowBoard && w.mainWindow)
    }

    /// Pinging runs while the main window can be seen, or a Status Board
    /// shows: the places favorites appear. Idle in the menu bar, with or
    /// without the popover open, favorites aren't pinged.
    static func pings(_ w: FavoritesWatchers) -> Bool {
        w.mainWindow || boardShowing(w)
    }

    /// Every 10 s while a Status Board shows (its tiles look live),
    /// otherwise every 30 s.
    static func interval(_ w: FavoritesWatchers) -> TimeInterval {
        boardShowing(w) ? 10 : 30
    }

    /// Ping right away when the main window can be seen again or a Status
    /// Board opens.
    static func refreshNow(from old: FavoritesWatchers, to new: FavoritesWatchers) -> Bool {
        (new.mainWindow && !old.mainWindow)
            || (boardShowing(new) && !boardShowing(old))
    }
}

@MainActor
final class FavoritesManager: ObservableObject {
    static let shared = FavoritesManager()
    private let key = "com.sevagbardakjian.snap.favorites.v1"
    nonisolated static let maxFavorites = 10
    static let maxHistorySamples = 30

    @Published private(set) var items: [Favorite] = []
    @Published private(set) var status: [UUID: FavoriteStatus] = [:]
    /// Rolling RTT history per favorite. Only successful ping samples land here
    /// (timeouts are excluded so the chart isn't distorted by zero-spikes).
    @Published private(set) var history: [UUID: [Double]] = [:]

    private var timer: Timer?
    private var currentInterval: TimeInterval = 30
    private var watchers = FavoritesWatchers()

    /// No pings until something that shows favorites appears.
    private init() {
        load()
    }

    // MARK: persistence

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([Favorite].self, from: data)
        else { return }
        items = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    // MARK: CRUD

    /// Why `host` can't be added to `items`, in words for the user, or nil
    /// when it can. Pure, for tests.
    nonisolated static func refusal(adding host: String, to items: [Favorite]) -> String? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if items.contains(where: { $0.host.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return "\(trimmed) is already a favorite."
        }
        if items.count >= maxFavorites {
            return "You can have up to \(maxFavorites) favorites. Remove one to add another."
        }
        return nil
    }

    /// Why `host` can't be added right now, or nil when it can.
    func refusal(adding host: String) -> String? {
        Self.refusal(adding: host, to: items)
    }

    var isFull: Bool { items.count >= Self.maxFavorites }

    @discardableResult
    func add(label: String? = nil, host: String) -> Favorite? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, refusal(adding: trimmed) == nil else { return nil }
        let fav = Favorite(label: label?.isEmpty == false ? label! : trimmed, host: trimmed)
        items.append(fav); save()
        pingOne(fav)
        return fav
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        status.removeValue(forKey: id)
        save()
    }

    func contains(host: String) -> Bool {
        let t = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.contains { $0.host.caseInsensitiveCompare(t) == .orderedSame }
    }

    // MARK: ping cycle

    /// The main window can or can't be seen (`MainWindowVisibility`).
    func setMainWindowVisible(_ visible: Bool) {
        var w = watchers; w.mainWindow = visible; apply(w)
    }

    /// The menu bar popover opened or closed.
    func setPopoverShown(_ shown: Bool) {
        var w = watchers; w.popover = shown; apply(w)
    }

    /// The Status Board opened or closed, in a main window or detached.
    func setStatusBoard(inWindow: Bool, detached: Bool) {
        var w = watchers; w.inWindowBoard = inWindow; w.detachedBoard = detached; apply(w)
    }

    private func apply(_ new: FavoritesWatchers) {
        let old = watchers
        guard new != old else { return }
        watchers = new
        guard FavoritesSchedule.pings(new) else {
            timer?.invalidate(); timer = nil
            return
        }
        let interval = FavoritesSchedule.interval(new)
        let now = FavoritesSchedule.refreshNow(from: old, to: new)
        if now { pingAll() }
        if now || timer == nil || interval != currentInterval {
            currentInterval = interval
            startTimer()
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: currentInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pingAll() }
        }
    }

    /// Pings every favorite once now, for the widgets' Refresh button.
    func pingAllNow() { pingAll() }

    private func pingAll() {
        for fav in items { pingOne(fav) }
    }

    private func pingOne(_ fav: Favorite) {
        DispatchQueue.global(qos: .utility).async {
            let result = Self.ping(host: fav.host)
            Task { @MainActor in
                self.status[fav.id] = result
                if let ms = result.rttMs {
                    var samples = self.history[fav.id, default: []]
                    samples.append(ms)
                    let cap = Self.maxHistorySamples
                    if samples.count > cap { samples.removeFirst(samples.count - cap) }
                    self.history[fav.id] = samples
                }
            }
        }
    }

    /// Synchronous single-shot ping. Returns a status with RTT if reachable.
    /// `nonisolated` — spawns `/sbin/ping` and blocks; no actor state touched,
    /// and it is deliberately called from a background queue.
    nonisolated private static func ping(host: String) -> FavoriteStatus {
        let p = Process()
        p.launchPath = "/sbin/ping"
        p.arguments = ["-c", "1", "-W", "1500", host]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch {
            return FavoriteStatus(state: .bad, rttMs: nil, lastChecked: Date())
        }
        // Drain to EOF before waiting — same pattern as Shell.run.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8),
              let r = text.range(of: "time=") else {
            return FavoriteStatus(state: .bad, rttMs: nil, lastChecked: Date())
        }
        let tail = text[r.upperBound...]
        let token = tail.split(separator: " ").first ?? ""
        let ms = Double(token) ?? 0
        let state: FavoriteStatus.State = ms < 80 ? .ok : (ms < 200 ? .slow : .bad)
        return FavoriteStatus(state: state, rttMs: ms, lastChecked: Date())
    }
}
