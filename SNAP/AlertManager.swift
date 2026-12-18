// AlertManager.swift
// SNAP — Threshold alerts for Bandwidth Monitor
// Created by Sevag Bardakjian
// Copyright © 2025 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Watches Bandwidth Monitor samples and fires a macOS UserNotification when a
// metric crosses a user-configured threshold for N consecutive samples. The
// "N consecutive" gate avoids noise from single-sample spikes.

import Foundation
import UserNotifications
import AppKit
import SwiftUI

// MARK: - Threshold model

enum AlertMetric: String, CaseIterable, Identifiable, Codable {
    case latencyMs
    case packetLoss
    case jitterMs
    case retransmitRate
    case dnsLatencyMs

    var id: String { rawValue }
    var label: String {
        switch self {
        case .latencyMs:      return "Latency"
        case .packetLoss:     return "Packet Loss"
        case .jitterMs:       return "Jitter"
        case .retransmitRate: return "TCP Retransmits"
        case .dnsLatencyMs:   return "DNS Latency"
        }
    }
    var unit: String {
        switch self {
        case .latencyMs, .jitterMs, .dnsLatencyMs: return "ms"
        case .packetLoss, .retransmitRate:         return "%"
        }
    }
}

struct AlertThreshold: Identifiable, Hashable, Codable {
    var id = UUID()
    var metric: AlertMetric
    var value: Double
    var consecutiveSamples: Int     // require this many in a row before alerting
    var enabled: Bool = true

    /// A typed limit, or nil when it isn't a number above 0. A limit of 0
    /// is always crossed, so it sent a notification every minute.
    static func parseValue(_ text: String, locale: Locale = .current) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces)
        let f = NumberFormatter()
        f.locale = locale
        f.numberStyle = .decimal
        guard let v = Double(t) ?? f.number(from: t)?.doubleValue,
              v.isFinite, v > 0 else { return nil }
        return v
    }

    static let defaults: [AlertThreshold] = [
        AlertThreshold(metric: .latencyMs,      value: 150,  consecutiveSamples: 3),
        AlertThreshold(metric: .packetLoss,     value: 5,    consecutiveSamples: 2),
        AlertThreshold(metric: .jitterMs,       value: 30,   consecutiveSamples: 3),
        AlertThreshold(metric: .retransmitRate, value: 2,    consecutiveSamples: 3),
        AlertThreshold(metric: .dnsLatencyMs,   value: 250,  consecutiveSamples: 2),
    ]
}

// MARK: - AlertManager

@MainActor
final class AlertManager: ObservableObject {
    static let shared = AlertManager()

    @Published var thresholds: [AlertThreshold] = []
    @Published var notificationsEnabled: Bool = true
    @Published var recentEvents: [AlertEvent] = []

    private var consecutive: [UUID: Int] = [:]    // running count per threshold
    private var lastFiredAt: [UUID: Date] = [:]   // for cooldown
    private let cooldown: TimeInterval = 60       // don't re-fire same alert within 60s

    /// Preference names. Before 1.6.0 they were "snap.alertThresholds.v1"
    /// and "snap.alertNotificationsEnabled.v1"; PreferenceMigration moves them.
    enum Keys {
        static let thresholds = "com.sevagbardakjian.snap.alertThresholds.v1"
        static let notificationsEnabled = "com.sevagbardakjian.snap.alertNotificationsEnabled.v1"
    }

    private let defaults: UserDefaults
    /// Hands a notification to macOS. Tests pass their own so nothing is posted.
    private let deliver: (UNNotificationRequest) -> Void
    /// Asks macOS for permission to notify (if it hasn't been asked), then
    /// runs the closure. Tests pass their own to count the asks.
    private let askPermission: (@escaping () -> Void) -> Void

    private convenience init() {
        self.init(defaults: .standard, asksPermission: true)
    }

    /// Tests pass their own defaults, `asksPermission: false` and a `deliver`
    /// that keeps the notification instead of posting it, or their own
    /// `askPermission` to see when SNAP would ask.
    ///
    /// Creating the manager doesn't ask for permission: the Dashboard and
    /// Status Board read it at launch, which put up the macOS prompt before
    /// anyone had used alerts. SNAP asks when alerts are turned on in
    /// Settings or right before the first notification.
    init(defaults: UserDefaults, asksPermission: Bool,
         deliver: ((UNNotificationRequest) -> Void)? = nil,
         askPermission: ((@escaping () -> Void) -> Void)? = nil) {
        self.defaults = defaults
        self.deliver = deliver ?? { UNUserNotificationCenter.current().add($0, withCompletionHandler: nil) }
        if !asksPermission {
            self.askPermission = { $0() }
        } else {
            self.askPermission = askPermission ?? Self.requestSystemPermission
        }
        load()
    }

    // MARK: Persistence

    private func load() {
        if let data = defaults.data(forKey: Keys.thresholds),
           let stored = try? JSONDecoder().decode([AlertThreshold].self, from: data) {
            thresholds = stored
        } else {
            thresholds = AlertThreshold.defaults
        }
        if defaults.object(forKey: Keys.notificationsEnabled) != nil {
            notificationsEnabled = defaults.bool(forKey: Keys.notificationsEnabled)
        }
    }

    func save() {
        if let data = try? JSONEncoder().encode(thresholds) {
            defaults.set(data, forKey: Keys.thresholds)
        }
        defaults.set(notificationsEnabled, forKey: Keys.notificationsEnabled)
    }

    func resetToDefaults() {
        thresholds = AlertThreshold.defaults
        save()
    }

    // MARK: Permission

    /// Called when the user turns alerts on: asks macOS now, so the prompt
    /// follows that choice instead of the first alert.
    func alertsTurnedOn() {
        askPermission {}
    }

    /// Asks only while macOS hasn't been asked yet; `then` runs on the main
    /// queue either way (a denied permission just means macOS drops it).
    nonisolated private static func requestSystemPermission(then: @escaping () -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else {
                DispatchQueue.main.async(execute: then)
                return
            }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
                DispatchQueue.main.async(execute: then)
            }
        }
    }

    // MARK: Evaluation
    //
    // Called from BandwidthMonitor each time a metric gets a new reading.
    // `currentValues` holds only the metrics just measured (latency, jitter,
    // loss and retransmits after each latency round, DNS after each lookup),
    // so every reading counts once toward "N samples in a row". Metrics left
    // out keep their running count.

    func evaluate(_ currentValues: [AlertMetric: Double]) {
        guard notificationsEnabled else { return }
        // A limit of 0 or less (saved by an older version) is always crossed
        for t in thresholds where t.enabled && t.value > 0 {
            guard let v = currentValues[t.metric] else { continue }
            let exceeded = v >= t.value
            if exceeded {
                let now = (consecutive[t.id] ?? 0) + 1
                consecutive[t.id] = now
                if now >= t.consecutiveSamples {
                    fire(threshold: t, value: v)
                    consecutive[t.id] = 0
                }
            } else {
                consecutive[t.id] = 0
            }
        }
    }

    private func fire(threshold: AlertThreshold, value: Double) {
        // Cooldown — avoid spam
        if let last = lastFiredAt[threshold.id], Date().timeIntervalSince(last) < cooldown { return }
        lastFiredAt[threshold.id] = Date()

        let title = "\(threshold.metric.label) threshold exceeded"
        let unit = threshold.metric.unit
        let body = String(format: "%@ is %.1f%@ (threshold %.1f%@) for %d samples.",
                          threshold.metric.label, value, unit,
                          threshold.value, unit,
                          threshold.consecutiveSamples)

        recentEvents.insert(AlertEvent(date: Date(), title: title, body: body,
                                       metric: threshold.metric, value: value), at: 0)
        if recentEvents.count > 30 { recentEvents.removeLast(recentEvents.count - 30) }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body  = body
        content.sound = .default

        let request = UNNotificationRequest(identifier: "snap.alert.\(threshold.id)",
                                            content: content, trigger: nil)
        let deliver = self.deliver
        askPermission { deliver(request) }
    }

    func clearEvents() {
        recentEvents.removeAll()
    }
}

// MARK: - Showing alerts while SNAP is in front

/// Without a delegate, macOS doesn't show a banner for a notification that
/// arrives while the app is frontmost, so alerts went unseen while you were
/// looking at SNAP. Set as the notification center's delegate at launch.
final class AlertNotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AlertNotificationPresenter()

    /// How a notification shows while SNAP is in front: the same banner,
    /// sound and Notification Center entry as when it's in the background.
    static let foregroundOptions: UNNotificationPresentationOptions = [.banner, .list, .sound]

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(Self.foregroundOptions)
    }
}

// MARK: - Event log entry

struct AlertEvent: Identifiable, Hashable {
    let id = UUID()
    let date: Date
    let title: String
    let body:  String
    let metric: AlertMetric
    let value: Double
}
