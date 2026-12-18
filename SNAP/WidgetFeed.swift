// WidgetFeed.swift
// SNAP: keeps the desktop widgets' snapshot up to date
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Every 10 s the feed gathers what SNAP already measures into a
// `WidgetSnapshot`, writes it to the app group container at least once a
// minute, and asks WidgetKit to reload a kind of widget only when its
// readings changed enough (see `WidgetReloadThrottle`). It adds no network
// activity of its own; only the widgets' Refresh button, which someone
// clicks, takes one extra round of pings. Without an app group (a build
// with no team) it does nothing.

import Foundation
import AppKit
import CoreWLAN
import SwiftUI
import WidgetKit

@MainActor
final class WidgetFeed {
    static let shared = WidgetFeed()

    static let tickInterval: TimeInterval = 10
    /// The file is rewritten at least this often, so "Updated" stays honest.
    static let writeInterval: TimeInterval = 60
    /// An internet ping older than this isn't shown.
    static let internetMaxAge: TimeInterval = 10 * 60

    private var store: WidgetSnapshotStore?
    private var timer: Timer?
    private var throttle = WidgetReloadThrottle()
    private var lastWrite: Date?
    private var internet: (ms: Double?, at: Date)?
    /// At least one SNAP widget is on the desktop or in Notification Center
    private var widgetsInstalled = false
    private var widgetsCheckedAt: Date?
    private var internetPingRunning = false
    private var downSince: [UUID: Date] = [:]

    private init() {}

    func start() {
        guard timer == nil, !AppInfo.isRunningTests, let store = WidgetSnapshotStore.shared else { return }
        self.store = store
        WidgetActions.shared.startListening()
        let t = Timer(timeInterval: Self.tickInterval, repeats: true) { _ in
            Task { @MainActor in WidgetFeed.shared.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // After the first router ping (2 s after launch).
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            MainActor.assumeIsolated { WidgetFeed.shared.tick() }
        }
    }

    /// The Dashboard's connection card pinged the internet (nil: no reply).
    func noteInternetLatency(_ ms: Double?) {
        internet = (ms, Date())
    }

    /// How often the widgets get their own internet ping, and only while a
    /// SNAP widget is in use: one ping to 1.1.1.1 a minute.
    static let widgetPingInterval: TimeInterval = 60
    /// How often to ask macOS which SNAP widgets are in use.
    static let widgetsCheckInterval: TimeInterval = 5 * 60

    /// Whether to ping the internet for the widgets now: only while a SNAP
    /// widget is in use, and only when the latest reading (from the widgets
    /// or the Dashboard) is a minute old or more. Pure, for tests.
    static func shouldPingInternet(widgetsInstalled: Bool, lastReading: Date?, now: Date) -> Bool {
        guard widgetsInstalled else { return false }
        guard let last = lastReading else { return true }
        return now.timeIntervalSince(last) >= widgetPingInterval
    }

    /// Asks macOS whether any SNAP widget is in use, every few minutes.
    private func checkWidgetsInstalled(now: Date) {
        if let at = widgetsCheckedAt, now.timeIntervalSince(at) < Self.widgetsCheckInterval { return }
        widgetsCheckedAt = now
        WidgetCenter.shared.getCurrentConfigurations { result in
            let kinds = Set(WidgetKind.allCases.map(\.rawValue))
            let inUse = (try? result.get())?.contains { kinds.contains($0.kind) } ?? false
            Task { @MainActor in WidgetFeed.shared.widgetsInstalled = inUse }
        }
    }

    /// One ping to 1.1.1.1 when the widgets need a fresh internet reading.
    private func pingInternetIfNeeded(now: Date) {
        guard !internetPingRunning,
              Self.shouldPingInternet(widgetsInstalled: widgetsInstalled, lastReading: internet?.at, now: now)
        else { return }
        internetPingRunning = true
        Task { @MainActor in
            let ms = await ConnectionSummary.pingOnce("1.1.1.1")
            self.noteInternetLatency(ms)
            self.internetPingRunning = false
            self.tick()
        }
    }

    /// The widgets' Refresh button: one round of pings, then a reload.
    func refreshNow() {
        guard store != nil else { return }
        MenuBarMonitor.shared.checkHealthNow()
        FavoritesManager.shared.pingAllNow()
        Task { @MainActor in
            let ms = await ConnectionSummary.pingOnce("1.1.1.1")
            self.noteInternetLatency(ms)
            try? await Task.sleep(nanoseconds: 1_500_000_000)   // the router and favorites pings
            self.tick(force: true)
        }
    }

    func tick(force: Bool = false) {
        // In case a widget's request came while its notification was missed
        WidgetActions.shared.takePendingRequest()
        guard store != nil else { return }
        let now = Date()
        checkWidgetsInstalled(now: now)
        pingInternetIfNeeded(now: now)
        let iface = MenuBarMonitor.shared.activeInterface
        // CoreWLAN off the main thread
        DispatchQueue.global(qos: .utility).async {
            let wifi = WidgetWiFi.read(interface: iface)
            Task { @MainActor in WidgetFeed.shared.publish(wifi: wifi, force: force) }
        }
    }

    private func publish(wifi: WidgetWiFi?, force: Bool) {
        guard let store else { return }
        let now = Date()
        let snapshot = makeSnapshot(wifi: wifi, now: now)
        let kinds = throttle.due(snapshot, now: now, force: force)
        let writeDue = lastWrite.map { now.timeIntervalSince($0) >= Self.writeInterval } ?? true
        guard !kinds.isEmpty || writeDue else { return }
        do { try store.write(snapshot) } catch { return }
        lastWrite = now
        throttle.record(kinds, snapshot: snapshot, now: now)
        for kind in kinds { WidgetCenter.shared.reloadTimelines(ofKind: kind.rawValue) }
    }

    private func makeSnapshot(wifi: WidgetWiFi?, now: Date) -> WidgetSnapshot {
        let mon = MenuBarMonitor.shared
        let online = mon.isOnline
        let stats = mon.latencyStats
        let quality = wifi.map { ConnectionHealth.wifiQuality(rssi: $0.rssi) }
        let alerts = AlertManager.shared.recentEvents.filter { now.timeIntervalSince($0.date) < 3600 }.count
        let health = ConnectionHealth.assess(avgMs: stats.avg, jitterMs: stats.jitter, lossPct: stats.lossPct,
                                             samples: stats.sampleCount, wifiQuality: quality,
                                             recentAlerts: alerts, trailingTimeouts: stats.trailingTimeouts)
        let freshInternet = internet.flatMap { now.timeIntervalSince($0.at) <= Self.internetMaxAge ? $0 : nil }

        var s = WidgetSnapshot(updatedAt: now, isOnline: online,
                               interfaceName: online ? mon.activeInterface : nil,
                               healthGrade: online ? health.grade : "Offline",
                               healthSummary: online ? health.summary : "No network connection")
        s.healthScore = online ? health.score : nil
        if online, let wifi {
            s.onWiFi = true
            s.wifiName = wifi.ssid
            s.wifiBand = wifi.band
            s.wifiRSSI = wifi.rssi
            s.wifiQuality = quality
        }
        s.routerLatencyMs = online ? mon.gatewayLatencyMs : nil
        s.internetLatencyMs = online ? freshInternet?.ms : nil
        s.internetCheckedAt = freshInternet?.at
        s.latencyHistory = Array(mon.latencyHistory.suffix(WidgetSnapshot.maxHistory))
        s.downMbps = WidgetText.mbps(bytesPerSecond: mon.rxRate)
        s.upMbps = WidgetText.mbps(bytesPerSecond: mon.txRate)
        s.downHistory = mon.rxHistory.suffix(WidgetSnapshot.maxHistory).map { WidgetText.mbps(bytesPerSecond: $0) }
        s.upHistory = mon.txHistory.suffix(WidgetSnapshot.maxHistory).map { WidgetText.mbps(bytesPerSecond: $0) }

        if let r = SpeedTestHistoryStore.shared.results.first {
            s.speedTest = .init(date: r.date, downMbps: r.download, upMbps: r.upload, pingMs: r.ping)
        }

        let favs = FavoritesManager.shared
        var items: [WidgetSnapshot.FavoriteItem] = []
        for fav in favs.items {
            let status = favs.status[fav.id]
            let state = Self.favoriteState(status)
            if state == .down {
                if downSince[fav.id] == nil { downSince[fav.id] = status?.lastChecked ?? now }
            } else {
                downSince[fav.id] = nil
            }
            items.append(.init(id: fav.id, label: fav.label, state: state, latencyMs: status?.rttMs,
                               checkedAt: status?.lastChecked, downSince: downSince[fav.id]))
        }
        let ids = Set(favs.items.map(\.id))
        downSince = downSince.filter { ids.contains($0.key) }
        s.favorites = Array(items.prefix(WidgetSnapshot.maxFavorites))
        s.favoriteCount = items.count
        return s
    }

    /// A ping with no reply is down; one over 200 ms is slow, not down.
    static func favoriteState(_ status: FavoriteStatus?) -> WidgetSnapshot.FavoriteItem.State {
        guard let status else { return .unknown }
        switch status.state {
        case .unknown: return .unknown
        case .ok:      return .up
        case .slow:    return .slow
        case .bad:     return status.rttMs == nil ? .down : .slow
        }
    }
}

/// Wi-Fi, when it carries the default route.
struct WidgetWiFi {
    var ssid: String?
    var band: String?
    var rssi: Int

    static func read(interface name: String) -> WidgetWiFi? {
        guard let iface = CWWiFiClient.shared().interfaces()?.first(where: { $0.interfaceName == name }),
              iface.powerOn() else { return nil }
        let raw = iface.ssid()
        let channel = iface.wlanChannel()
        let rssi = iface.rssiValue()
        guard raw != nil || channel != nil || rssi != 0 else { return nil }
        return WidgetWiFi(ssid: raw?.isEmpty == false ? raw : nil,
                          band: channel.flatMap { WiFiDashText.bandName($0.channelBand) },
                          rssi: rssi)
    }
}

// MARK: - Acting on widget buttons

@MainActor
final class WidgetActions: ObservableObject {
    static let shared = WidgetActions()

    private var listening = false
    private var activeToken: NSObjectProtocol?
    /// First used at launch, by `startListening()` or an intent.
    private let startedAt = Date()

    private init() {}

    func startListening() {
        guard !listening else { return }
        listening = true
        if let name = WidgetRequest.notificationName(group: AppGroup.current) {
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                { _, _, _, _, _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { WidgetActions.shared.takePendingRequest() } }
                },
                name as CFString, nil, .deliverImmediately)
        }
        activeToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { WidgetActions.shared.takePendingRequest() }
        }
        takePendingRequest()   // the one that opened SNAP, if any
        // A widget launches SNAP hidden. If its request went missing, don't
        // leave SNAP hidden.
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        }
    }

    func takePendingRequest() {
        guard let request = WidgetSnapshotStore.shared?.takeRequest(),
              request.isFresh(now: Date()) else { return }
        handle(request.action)
    }

    func handle(_ action: WidgetRequest.Action) {
        // When a widget is what launched SNAP (hidden), the main window SNAP
        // opens at launch closes again, and SNAP stays in the menu bar.
        if Date().timeIntervalSince(startedAt) < 5 { Self.closeLaunchWindow() }
        switch action {
        case .runSpeedTest:
            // Quietly: no window, progress and the result on the widget
            QuietSpeedTest.shared.start()
        case .refresh:
            WidgetFeed.shared.refreshNow()
        }
    }

    /// Closes the main window SNAP opened at launch, once it exists. The
    /// widget launches SNAP hidden, so the window never shows; once it's
    /// closed (or after 10 s), SNAP un-hides so its Dock icon and menu bar
    /// item behave as usual.
    private static func closeLaunchWindow(tries: Int = 100) {
        if let w = launchWindow() {
            w.close()
            unhideIfHidden()
            return
        }
        guard tries > 0 else { return unhideIfHidden() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            MainActor.assumeIsolated { closeLaunchWindow(tries: tries - 1) }
        }
    }

    /// SwiftUI names the main window's NSWindow "main-AppWindow-1" and so on.
    private static func launchWindow() -> NSWindow? {
        if let w = MainWindowTracker.window { return w }
        return NSApp.windows.first { w in
            w.identifier?.rawValue.hasPrefix(SNAPApp.mainWindowID + "-") == true
        }
    }

    private static func unhideIfHidden() {
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
    }

    /// What the Speed Test widget should show for a phase of SNAP's
    /// internet speed test (nil clears it). Pure, for tests.
    static func speedTestStatus(phase: String, status: String, startedAt: Date) -> WidgetSpeedTestStatus? {
        switch phase {
        case "Ping":     return .init(state: .measuring, detail: "Measuring latency…", startedAt: startedAt)
        case "Download": return .init(state: .measuring, detail: "Measuring download…", startedAt: startedAt)
        case "Upload":   return .init(state: .measuring, detail: "Measuring upload…", startedAt: startedAt)
        case "Failed":
            let why = status.trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(state: .failed, detail: why.isEmpty ? "The test didn't finish." : why, startedAt: Date())
        default:         return nil   // Ready (stopped) or Complete
        }
    }

    private var speedTestStartedAt: Date?

    /// SNAP's Speed Test changed phase: tell the widgets, so a test started
    /// from the widget (or in SNAP) shows its progress there, and a finished
    /// one shows its result right away.
    func speedTestChanged(phase: String, status: String, isInternet: Bool) {
        guard isInternet, let store = WidgetSnapshotStore.shared else { return }
        if phase == "Ping" || speedTestStartedAt == nil { speedTestStartedAt = Date() }
        let next = Self.speedTestStatus(phase: phase, status: status, startedAt: speedTestStartedAt ?? Date())
        if next == nil || next?.state == .failed { speedTestStartedAt = nil }
        store.writeSpeedTestStatus(next)
        if phase == "Complete" {
            WidgetFeed.shared.tick(force: true)   // writes the new result and reloads
        }
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetKind.speedTest.rawValue)
    }
}

// MARK: - The widget's quiet speed test

/// The Speed Test widget's "Run test": an internet test (Cloudflare,
/// Standard size) with no window. The widget shows its progress and result,
/// and it's saved to the same history as a test run in SNAP.
@MainActor
final class QuietSpeedTest: ObservableObject {
    static let shared = QuietSpeedTest()
    static let size: TestSize = .mb100

    @Published private(set) var isRunning = false
    /// The Speed Test pane's own test is running; the widget waits its turn.
    static var paneTestRunning = false
    private var task: Task<Void, Never>?

    private init() {}

    func start() {
        guard !isRunning, !Self.paneTestRunning else { return }
        isRunning = true
        report("Ping")
        let provider = SpeedProvider.cloudflare, size = Self.size
        task = Task { @MainActor in
            defer { self.isRunning = false; self.task = nil }
            guard let (ping, jitter) = await InternetSpeedEngine.ping(urlStr: provider.pingURL) else {
                return self.fail(.unreachable, download: 0)
            }
            self.report("Download")
            guard let down = await InternetSpeedEngine.download(provider: provider, size: size, onProgress: { _ in }) else {
                return self.fail(.download, download: 0)
            }
            self.report("Upload")
            guard let up = await InternetSpeedEngine.upload(size: size, onProgress: { _ in }) else {
                return self.fail(.upload, download: down)
            }
            SpeedTestHistoryStore.shared.add(SpeedResult(date: Date(), download: down, upload: up,
                                                         ping: ping, jitter: jitter,
                                                         provider: provider.rawValue, testSize: size.rawValue))
            self.report("Complete")
        }
    }

    private func report(_ phase: String, status: String = "") {
        WidgetActions.shared.speedTestChanged(phase: phase, status: status, isInternet: true)
    }

    private func fail(_ failure: SpeedTestFailure, download: Double) {
        report("Failed", status: failure.widgetMessage)
    }
}
