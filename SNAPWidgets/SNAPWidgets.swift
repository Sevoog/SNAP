// SNAPWidgets.swift
// SNAP: desktop widgets
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Five widgets that read the snapshot SNAP writes to its app group
// container (WidgetShared.swift). They never contact the network. With no
// snapshot (SNAP hasn't run yet, or a build with no team) they show
// "Open SNAP to start". Buttons use the intents in WidgetIntents.swift.

import SwiftUI
import WidgetKit
import AppIntents

@main
struct SNAPWidgetBundle: WidgetBundle {
    var body: some Widget {
        ConnectionWidget()
        SpeedTestWidget()
        BandwidthWidget()
        FavoritesWidget()
        OverviewWidget()
    }
}

// MARK: - Timeline

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
    /// A speed test starting, running, or just failed (Speed Test widget)
    var speedTest: WidgetSpeedTestStatus? = nil
}

struct SnapshotProvider: TimelineProvider {
    /// One entry a minute keeps "Updated N min ago" current between reloads.
    static let entries = 10

    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: Date(), snapshot: .sample(now: Date()))
    }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        let now = Date()
        let real = WidgetSnapshotStore.shared?.read()
        // The widget gallery shows sample readings until SNAP has written some.
        completion(SnapshotEntry(date: now, snapshot: real ?? (context.isPreview ? .sample(now: now) : nil)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        let now = Date()
        let store = WidgetSnapshotStore.shared
        let snapshot = store?.read()
        let speedTest = store?.readSpeedTestStatus()
        var entries = (0..<Self.entries).map {
            SnapshotEntry(date: now.addingTimeInterval(Double($0) * 60), snapshot: snapshot, speedTest: speedTest)
        }
        // If SNAP never reports back, go back to the normal view when the
        // status expires
        if let expiry = speedTest?.expiresAt(), expiry > now {
            entries.append(SnapshotEntry(date: expiry, snapshot: snapshot, speedTest: speedTest))
            entries.sort { $0.date < $1.date }
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

extension WidgetSnapshot {
    /// Made-up readings for the widget gallery.
    static func sample(now: Date) -> WidgetSnapshot {
        var s = WidgetSnapshot(updatedAt: now, isOnline: true, interfaceName: "en0",
                               healthGrade: "Excellent", healthSummary: "Latency stable · No packet loss")
        s.onWiFi = true
        s.wifiName = "Wi-Fi"
        s.wifiBand = "5 GHz"
        s.wifiRSSI = -55
        s.wifiQuality = 66
        s.healthScore = 96
        s.routerLatencyMs = 3
        s.internetLatencyMs = 14
        s.latencyHistory = [3, 4, 3, 5, 3, 3, 4, 6, 3, 3, 4, 3, 3, 5, 4, 3, 3, 4, 3, 3]
        s.downMbps = 42
        s.upMbps = 6.5
        s.downHistory = [5, 8, 20, 42, 35, 12, 6, 30, 48, 44, 20, 9, 14, 38, 42]
        s.upHistory = [1, 2, 3, 6, 5, 2, 1, 4, 7, 6, 3, 1, 2, 5, 6]
        s.speedTest = .init(date: now.addingTimeInterval(-3 * 3600), downMbps: 480, upMbps: 42, pingMs: 12)
        s.favorites = [
            .init(id: UUID(), label: "Router", state: .up, latencyMs: 2, checkedAt: now),
            .init(id: UUID(), label: "NAS", state: .up, latencyMs: 4, checkedAt: now),
            .init(id: UUID(), label: "example.com", state: .slow, latencyMs: 120, checkedAt: now),
            .init(id: UUID(), label: "Printer", state: .down, checkedAt: now,
                  downSince: now.addingTimeInterval(-12 * 60)),
        ]
        s.favoriteCount = 4
        return s
    }
}

// MARK: - Widgets

struct ConnectionWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.connection.rawValue, provider: SnapshotProvider()) { entry in
            WidgetFrame(kind: .connection, entry: entry) { ConnectionView(snapshot: $0, now: entry.date) }
        }
        .configurationDisplayName("Connection")
        .description("Online or offline, internet latency, and Wi-Fi.")
        .supportedFamilies([.systemSmall])
    }
}

struct SpeedTestWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.speedTest.rawValue, provider: SnapshotProvider()) { entry in
            WidgetFrame(kind: .speedTest, entry: entry) {
                SpeedTestView(snapshot: $0, now: entry.date,
                              status: WidgetSpeedTestStatus.display(entry.speedTest, now: entry.date))
            }
        }
        .configurationDisplayName("Speed Test")
        .description("Your last speed test, and a button to run one.")
        .supportedFamilies([.systemSmall])
    }
}

struct BandwidthWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.bandwidth.rawValue, provider: SnapshotProvider()) { entry in
            WidgetFrame(kind: .bandwidth, entry: entry) { BandwidthView(snapshot: $0, now: entry.date) }
        }
        .configurationDisplayName("Bandwidth")
        .description("Download and upload right now on the active interface.")
        .supportedFamilies([.systemMedium])
    }
}

struct FavoritesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.favorites.rawValue, provider: SnapshotProvider()) { entry in
            WidgetFrame(kind: .favorites, entry: entry) { FavoritesView(snapshot: $0, now: entry.date) }
        }
        .configurationDisplayName("Favorites")
        .description("Up to four favorites, up or down.")
        .supportedFamilies([.systemMedium])
    }
}

struct OverviewWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.overview.rawValue, provider: SnapshotProvider()) { entry in
            WidgetFrame(kind: .overview, entry: entry) { OverviewView(snapshot: $0, now: entry.date) }
        }
        .configurationDisplayName("Network Overview")
        .description("Network health, latency, Wi-Fi signal, and your last speed test.")
        .supportedFamilies([.systemLarge])
    }
}

// MARK: - Frame and empty states

/// The background, plus the empty state when there's nothing to show.
struct WidgetFrame<Content: View>: View {
    let kind: WidgetKind
    let entry: SnapshotEntry
    @ViewBuilder let content: (WidgetSnapshot) -> Content

    var body: some View {
        Group {
            switch WidgetDisplay.state(for: kind, snapshot: entry.snapshot) {
            case .empty:
                EmptyStateView()
            case .nothingYet(let message):
                if kind == .speedTest, let s = entry.snapshot {
                    content(s)
                } else {
                    NothingYetView(message: message)
                }
            case .ready:
                if let s = entry.snapshot { content(s) }
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

struct EmptyStateView: View {
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "network")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(WidgetText.emptyTitle)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(WidgetText.emptyDetail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct NothingYetView: View {
    let message: String
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "star")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(message)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Pieces

enum WidgetColors {
    static func health(_ s: WidgetSnapshot) -> Color {
        guard s.isOnline else { return .gray }
        guard let score = s.healthScore else { return .gray }
        if score >= 75 { return .green }
        if score >= 50 { return .orange }
        return .red
    }

    static func favorite(_ state: WidgetSnapshot.FavoriteItem.State) -> Color {
        switch state {
        case .up:      return .green
        case .slow:    return .orange
        case .down:    return .red
        case .unknown: return .gray
        }
    }
}

struct Dot: View {
    let color: Color
    var size: CGFloat = 8
    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
    }
}

struct WidgetTitle: View {
    let text: String
    let systemImage: String
    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}

struct UpdatedText: View {
    let snapshot: WidgetSnapshot
    let now: Date
    var body: some View {
        Text(WidgetText.updated(snapshot.updatedAt, now: now))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}

/// A line through the values; nil values (no reply) leave a gap.
struct Sparkline: View {
    let values: [Double?]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let points = values
            let top = max(points.compactMap { $0 }.max() ?? 1, 0.001)
            let step = points.count > 1 ? geo.size.width / CGFloat(points.count - 1) : 0
            Path { path in
                var drawing = false
                for (i, v) in points.enumerated() {
                    guard let v else { drawing = false; continue }
                    let p = CGPoint(x: CGFloat(i) * step,
                                    y: geo.size.height * (1 - CGFloat(min(v / top, 1))))
                    if drawing { path.addLine(to: p) } else { path.move(to: p) }
                    drawing = true
                }
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
    }
}

// MARK: - Connection (small)

struct ConnectionView: View {
    let snapshot: WidgetSnapshot
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Dot(color: WidgetColors.health(snapshot), size: 10)
                Text(snapshot.isOnline ? "Online" : "Offline")
                    .font(.headline)
            }
            Spacer(minLength: 2)
            Text("Internet")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(WidgetText.latency(snapshot.internetLatencyMs))
                .font(.system(.title, design: .rounded).weight(.semibold))
                .minimumScaleFactor(0.6)
                .lineLimit(1)
            Text(WidgetText.network(snapshot))
                .font(.caption)
                .lineLimit(2)
            Spacer(minLength: 2)
            UpdatedText(snapshot: snapshot, now: now)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Speed test (small)

struct SpeedTestView: View {
    let snapshot: WidgetSnapshot
    let now: Date
    var status: WidgetSpeedTestStatus.Display = .none

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            WidgetTitle(text: "Speed Test", systemImage: "speedometer")
            Spacer(minLength: 2)
            if case .running(let detail, let since) = status {
                // A test is starting or running: no Run button, a live timer
                Text("Testing…")
                    .font(.title3.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(since, style: .timer)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 2)
                Label("Results appear here", systemImage: "hourglass")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                if case .failed(let why) = status {
                    Text("Test didn't finish")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(why)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if let t = snapshot.speedTest {
                    rate("arrow.down", WidgetText.mbps(t.downMbps), .blue)
                    rate("arrow.up", WidgetText.mbps(t.upMbps), .purple)
                    Text(WidgetText.ago(t.date, now: now).capitalizedFirst)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("No speed test yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                Button(intent: RunSpeedTestIntent()) {
                    Label(isFailed ? "Try again" : "Run test", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var isFailed: Bool {
        if case .failed = status { return true }
        return false
    }

    private func rate(_ icon: String, _ value: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: icon).font(.caption.weight(.bold)).foregroundStyle(color)
            Text(value).font(.system(.title3, design: .rounded).weight(.semibold))
            Text("Mbps").font(.caption2).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
}

// MARK: - Bandwidth (medium)

struct BandwidthView: View {
    let snapshot: WidgetSnapshot
    let now: Date

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                WidgetTitle(text: "Bandwidth" + (snapshot.interfaceName.map { " (\($0))" } ?? ""),
                            systemImage: "arrow.up.arrow.down")
                Spacer(minLength: 2)
                rate("arrow.down", snapshot.downMbps, .blue)
                rate("arrow.up", snapshot.upMbps, .purple)
                Spacer(minLength: 2)
                UpdatedText(snapshot: snapshot, now: now)
            }
            VStack(spacing: 6) {
                Sparkline(values: snapshot.downHistory.map { Optional($0) }, color: .blue)
                Sparkline(values: snapshot.upHistory.map { Optional($0) }, color: .purple)
            }
            .padding(.vertical, 6)
        }
    }

    private func rate(_ icon: String, _ mbps: Double, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: icon).font(.caption.weight(.bold)).foregroundStyle(color)
            Text(snapshot.isOnline ? WidgetText.mbps(mbps) : WidgetText.missing)
                .font(.system(.title2, design: .rounded).weight(.semibold))
            Text("Mbps").font(.caption2).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
}

// MARK: - Favorites (medium)

struct FavoritesView: View {
    let snapshot: WidgetSnapshot
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                WidgetTitle(text: "Favorites", systemImage: "star.fill")
                Spacer()
                if snapshot.favoriteCount > snapshot.favorites.count {
                    Text("\(snapshot.favoriteCount - snapshot.favorites.count) more")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(snapshot.favorites) { f in
                HStack(spacing: 6) {
                    Dot(color: WidgetColors.favorite(f.state))
                    Text(f.label).font(.callout).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(WidgetText.favorite(f, now: now))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(f.state == .down ? .red : .secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            UpdatedText(snapshot: snapshot, now: now)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Network overview (large)

struct OverviewView: View {
    let snapshot: WidgetSnapshot
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 6)
                    Circle()
                        .trim(from: 0, to: CGFloat(snapshot.healthScore ?? 0) / 100)
                        .stroke(WidgetColors.health(snapshot), style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text(snapshot.healthScore.map(String.init) ?? WidgetText.missing)
                        .font(.system(.title3, design: .rounded).weight(.bold))
                }
                .frame(width: 54, height: 54)
                VStack(alignment: .leading, spacing: 2) {
                    Text(snapshot.healthGrade).font(.title2.weight(.semibold))
                    Text(snapshot.healthSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }

            Divider()

            VStack(spacing: 8) {
                row("Router", systemImage: "wifi.router", WidgetText.latency(snapshot.routerLatencyMs))
                row("Internet", systemImage: "globe", WidgetText.latency(snapshot.internetLatencyMs))
                row(snapshot.onWiFi ? (snapshot.wifiName ?? "Wi-Fi") : "Wi-Fi", systemImage: "wifi",
                    snapshot.onWiFi ? WidgetText.signal(rssi: snapshot.wifiRSSI, quality: snapshot.wifiQuality)
                                    : WidgetText.network(snapshot))
                row("Last speed test", systemImage: "speedometer", speedText)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Router latency")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Sparkline(values: snapshot.latencyHistory, color: WidgetColors.health(snapshot))
                    .frame(maxHeight: .infinity)
            }

            HStack {
                UpdatedText(snapshot: snapshot, now: now)
                Spacer()
                Button(intent: RefreshWidgetsIntent()) {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var speedText: String {
        guard let t = snapshot.speedTest else { return "None yet" }
        return "\(WidgetText.mbps(t.downMbps)) / \(WidgetText.mbps(t.upMbps)) Mbps, \(WidgetText.ago(t.date, now: now))"
    }

    private func row(_ label: String, systemImage: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            Text(label).lineLimit(1)
            Spacer(minLength: 6)
            Text(value)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .font(.callout)
    }
}

private extension String {
    /// "just now" to "Just now".
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
