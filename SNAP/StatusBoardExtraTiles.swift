// StatusBoardExtraTiles.swift
// SNAP: Status Board 2.0 tiles and sheets (v1.6.0)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// The Big Number and Incidents tiles, the alert takeover banner, and the
// Boards sheet. They read the monitors the other tiles already use; nothing
// here sends anything over the network.

import SwiftUI

// MARK: - Big Number

/// One metric, as large as the tile allows, for reading across a room.
struct SBBigNumberTile: View {
    let metric: BigNumberMetric
    @ObservedObject var bwMonitor: BandwidthDashMonitor
    let onPick: (BigNumberMetric) -> Void

    @ObservedObject private var mon = MenuBarMonitor.shared
    @ObservedObject private var alerts = AlertManager.shared
    @Environment(\.statusBoardEditing) private var editing
    @State private var wifi: StatusBoardWiFi.Info?
    /// True while Wi-Fi carries the default route (the health score only
    /// counts Wi-Fi signal then, as the System Health tile does).
    @State private var wifiOnRoute = false
    @State private var timer: Timer?
    private var themeMgr = ThemeManager.shared

    private struct Reading {
        var value: String
        var unit: String
        var caption: String
        var color: Color
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if editing {
                Picker("Show", selection: Binding(get: { metric }, set: onPick)) {
                    ForEach(BigNumberMetric.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize()
            }
            GeometryReader { geo in
                let r = reading
                let chars = CGFloat(max(3, r.value.count))
                let size = max(28, min(geo.size.height * 0.6, geo.size.width / chars * 1.5))
                VStack(spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: r.value)
                            .font(.system(size: size, weight: .heavy, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(r.color)
                            .lineLimit(1)
                            .minimumScaleFactor(0.3)
                            .livingNumber(r.value)
                        Text(verbatim: r.unit)
                            .font(.system(size: max(12, size * 0.22), weight: .semibold))
                            .foregroundStyle(NS.text3)
                            .lineLimit(1)
                    }
                    Text(verbatim: r.caption)
                        .font(.system(size: max(11, size * 0.13)))
                        .foregroundStyle(NS.text2)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            bwMonitor.start()
            updateWiFiTimer()
        }
        .onDisappear { timer?.invalidate(); timer = nil }
        .onChange(of: metric) { updateWiFiTimer() }
    }

    private var reading: Reading {
        switch metric {
        case .download:
            return rate(bwMonitor.rxHistory.last ?? 0, caption: "Download now", color: NS.green)
        case .upload:
            return rate(bwMonitor.txHistory.last ?? 0, caption: "Upload now", color: NS.blue)
        case .gatewayLatency:
            let value = mon.gatewayLatencyMs.map { "\(Int($0.rounded()))" } ?? "--"
            return Reading(value: value, unit: "ms", caption: gatewayCaption, color: gatewayColor)
        case .healthScore:
            let a = assessment
            return Reading(value: a.score.map(String.init) ?? "--", unit: "of 100",
                           caption: a.grade, color: scoreColor(a.score))
        case .wifiSignal:
            guard let w = wifi, w.rssi != 0 else {
                return Reading(value: "--", unit: "dBm", caption: "Not connected to Wi-Fi", color: NS.text3)
            }
            let q = ConnectionHealth.wifiQuality(rssi: w.rssi)
            return Reading(value: "\(w.rssi)", unit: "dBm", caption: "\(q)% signal quality",
                           color: q >= 70 ? NS.green : (q >= 40 ? NS.amber : NS.red))
        }
    }

    /// "12.4" and "MB/s", from bytes per second.
    private func rate(_ bytesPerSecond: Double, caption: String, color: Color) -> Reading {
        let text = ByteFormat.rate(UInt64(max(0, bytesPerSecond)))
        let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
        return Reading(value: parts.first ?? text, unit: parts.count > 1 ? parts[1] : "",
                       caption: caption, color: color)
    }

    private var gatewayCaption: String {
        if !mon.isOnline { return "Offline" }
        switch mon.gatewayState {
        case .healthy:       return "Healthy"
        case .slow:          return "Slow"
        case .unstable:      return "Unstable"
        case .degraded:      return "Degraded"
        case .notResponding: return "Not responding"
        case .measuring:     return "Checking"
        }
    }

    private var gatewayColor: Color {
        if !mon.isOnline { return NS.red }
        switch mon.gatewayState {
        case .healthy:                  return NS.green
        case .slow, .unstable:          return NS.amber
        case .degraded, .notResponding: return NS.red
        case .measuring:                return NS.text3
        }
    }

    /// The same score as the System Health tile.
    private var assessment: ConnectionHealth.Assessment {
        let s = mon.latencyStats
        let recent = alerts.recentEvents.filter { Date().timeIntervalSince($0.date) < 3600 }.count
        let quality: Int? = {
            guard wifiOnRoute, let w = wifi, w.rssi != 0 else { return nil }
            return ConnectionHealth.wifiQuality(rssi: w.rssi)
        }()
        return ConnectionHealth.assess(avgMs: s.avg, jitterMs: s.jitter, lossPct: s.lossPct,
                                       samples: s.sampleCount, wifiQuality: quality,
                                       recentAlerts: recent, trailingTimeouts: s.trailingTimeouts)
    }

    private func scoreColor(_ score: Int?) -> Color {
        guard let score else { return NS.text3 }
        if score >= 75 { return NS.green }
        if score >= 50 { return NS.amber }
        return NS.red
    }

    /// Wi-Fi is read every 5 s, only for the metrics that use it.
    private func updateWiFiTimer() {
        timer?.invalidate(); timer = nil
        guard metric == .wifiSignal || metric == .healthScore else { return }
        readWiFi()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            Task { @MainActor in readWiFi() }
        }
    }

    private func readWiFi() {
        DispatchQueue.global(qos: .utility).async {
            let info = StatusBoardWiFi.read()
            let primary = RouteInfo.defaultInterface()
            DispatchQueue.main.async {
                wifi = info
                wifiOnRoute = info?.iface != nil && info?.iface == primary
            }
        }
    }
}

// MARK: - Incidents

/// Recent alerts, network changes, and speed tests, newest first. When they
/// don't fit, the list scrolls up slowly and starts over; with Reduce Motion
/// on, it stays still and shows the newest.
struct SBIncidentsTile: View {
    @ObservedObject private var alerts = AlertManager.shared
    @ObservedObject private var log = NetworkChangeLog.shared
    @ObservedObject private var speed = SpeedTestHistoryStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var listHeight: CGFloat = 0
    private var themeMgr = ThemeManager.shared

    /// Points per second.
    private static let crawlSpeed: Double = 14
    private static let gap: CGFloat = 28

    private var items: [BoardIncident] {
        BoardIncidentFeed.merge(alerts: alerts.recentEvents,
                                changes: Array(log.entries.prefix(40)),
                                speedTests: Array(speed.results.prefix(20)))
    }

    var body: some View {
        let items = self.items
        GeometryReader { geo in
            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal").font(.system(size: 30)).foregroundStyle(NS.text4)
                    Text("No recent events")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(NS.text2)
                    Text("Alerts, network changes, and speed tests show up here.")
                        .font(.system(size: 11)).foregroundStyle(NS.text3)
                        .multilineTextAlignment(.center)
                }
                .frame(width: geo.size.width, height: geo.size.height)
            } else if listHeight > geo.size.height + 1 && !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: false)) { ctx in
                    let cycle = Double(listHeight + Self.gap)
                    let t = ctx.date.timeIntervalSinceReferenceDate * Self.crawlSpeed
                    VStack(spacing: 0) {
                        list(items)
                        Color.clear.frame(height: Self.gap)
                        list(items)
                    }
                    .offset(y: -CGFloat(t.truncatingRemainder(dividingBy: cycle)))
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                .clipped()
                .mask(edgeFade)
            } else {
                list(items)
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                    .clipped()
                    .mask(listHeight > geo.size.height + 1 ? AnyView(edgeFade) : AnyView(Color.black))
            }
        }
    }

    private var edgeFade: some View {
        LinearGradient(stops: [.init(color: .clear, location: 0),
                               .init(color: .black, location: 0.08),
                               .init(color: .black, location: 0.9),
                               .init(color: .clear, location: 1)],
                       startPoint: .top, endPoint: .bottom)
    }

    private func list(_ items: [BoardIncident]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { row($0) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { g in
            Color.clear
                .onAppear { listHeight = g.size.height }
                .onChange(of: g.size.height) { _, h in listHeight = h }
        })
    }

    private func row(_ e: BoardIncident) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: Self.time(e.date))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(NS.text3)
                .frame(width: 92, alignment: .leading)
            Image(systemName: e.icon)
                .font(.system(size: 11))
                .foregroundStyle(color(e))
                .frame(width: 16)
            Text(verbatim: e.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(e.isWarning ? color(e) : NS.text1)
                .lineLimit(1)
                .layoutPriority(1)
            Text(verbatim: e.detail)
                .font(.system(size: 12))
                .foregroundStyle(NS.text2)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
    }

    private func color(_ e: BoardIncident) -> Color {
        let base: Color
        switch e.source {
        case .alert:     base = NS.red
        case .network:   base = e.isWarning ? NS.amber : NS.blue
        case .speedTest: base = NS.green
        }
        return ThemeContrast.readable(base, on: NS.bg2, toward: NS.text1)
    }

    /// "9:41 AM" today, "Nov 3, 9:41 AM" before.
    static func time(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

// MARK: - Alert takeover

/// "Internet down · 0:42" over the board. Outages are big and centered;
/// a latency spike is a smaller banner along the top.
struct BoardTakeoverBanner: View {
    let takeover: BoardTakeover
    let now: Date
    let onHide: () -> Void
    private var themeMgr = ThemeManager.shared

    init(takeover: BoardTakeover, now: Date, onHide: @escaping () -> Void) {
        self.takeover = takeover
        self.now = now
        self.onHide = onHide
    }

    private var outage: Bool { takeover.isOutage }
    private var color: Color { outage ? NS.red : NS.amber }

    private var icon: String {
        switch takeover {
        case .internetDown: return "wifi.slash"
        case .routerDown:   return "wifi.exclamationmark"
        case .latencySpike: return "tortoise.fill"
        }
    }

    var body: some View {
        Group {
            if outage {
                VStack(spacing: 12) {
                    Image(systemName: icon)
                        .font(.system(size: 54, weight: .bold))
                        .foregroundStyle(color)
                    headline(size: 56)
                    Text(takeover.detail)
                        .font(.system(size: 15))
                        .foregroundStyle(NS.text2)
                        .multilineTextAlignment(.center)
                    Button("Hide", action: onHide)
                        .controlSize(.regular)
                        .padding(.top, 4)
                }
                .padding(.horizontal, 56).padding(.vertical, 36)
            } else {
                HStack(spacing: 16) {
                    Image(systemName: icon)
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(color)
                    VStack(alignment: .leading, spacing: 2) {
                        headline(size: 30)
                        Text(takeover.detail)
                            .font(.system(size: 13))
                            .foregroundStyle(NS.text2)
                    }
                    Spacer(minLength: 12)
                    Button("Hide", action: onHide)
                        .controlSize(.regular)
                }
                .padding(.horizontal, 24).padding(.vertical, 16)
            }
        }
        .background(RoundedRectangle(cornerRadius: 20).fill(NS.bg2))
        .overlay(RoundedRectangle(cornerRadius: 20).fill(color.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(color.opacity(0.65), lineWidth: 2))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
        .accessibilityElement(children: .combine)
    }

    private func headline(size: CGFloat) -> some View {
        Text(verbatim: takeover.headline(now: now))
            .font(.system(size: size, weight: .heavy))
            .monospacedDigit()
            .foregroundStyle(NS.text1)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
    }
}

// MARK: - Boards sheet

/// Rename, reorder, add, and delete boards.
struct ManageBoardsSheet: View {
    @ObservedObject var layout: StatusBoardLayout
    let currentID: UUID?
    /// Shows a board (a new one, or the one double-clicked).
    let onShow: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var pendingDelete: StatusBoard?
    private var themeMgr = ThemeManager.shared

    init(layout: StatusBoardLayout, currentID: UUID?, onShow: @escaping (UUID) -> Void) {
        self.layout = layout
        self.currentID = currentID
        self.onShow = onShow
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Boards").font(.system(size: 14, weight: .semibold))
                Spacer()
                Menu {
                    ForEach(StatusBoardTemplate.allCases) { t in
                        Button(t.name) {
                            var newID: UUID?
                            layout.update { newID = $0.addBoard(t, after: currentID) }
                            if let newID { onShow(newID) }
                        }
                    }
                } label: {
                    Label("New Board", systemImage: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .padding(.horizontal, 16).padding(.vertical, 12)

            List {
                ForEach(layout.boards) { board in
                    BoardNameRow(board: board,
                                 isCurrent: board.id == currentID,
                                 canDelete: layout.boards.count > 1,
                                 onRename: { name in layout.update { $0.rename(board.id, to: name) } },
                                 onShow: { onShow(board.id) },
                                 onDelete: { pendingDelete = board })
                }
                .onMove { from, to in layout.update { $0.moveBoards(from: from, to: to) } }
            }
            .listStyle(.inset)

            HStack {
                Text("Drag to reorder. On the board, press 1 to 9 to jump to a board.")
                    .font(.system(size: 11))
                    .foregroundStyle(NS.text3)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 480, height: 400)
        .background(NS.bg1)
        .alert("Delete \u{201C}\(pendingDelete?.name ?? "")\u{201D}?",
               isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            Button("Delete Board", role: .destructive) {
                if let b = pendingDelete { layout.update { $0.deleteBoard(b.id) } }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("Its tiles are removed. This can't be undone.")
        }
    }
}

private struct BoardNameRow: View {
    let board: StatusBoard
    let isCurrent: Bool
    let canDelete: Bool
    let onRename: (String) -> Void
    let onShow: () -> Void
    let onDelete: () -> Void
    @State private var name = ""

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(NS.text3)
                .help("Drag to reorder")
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit { onRename(name) }
                .onChange(of: name) { _, new in onRename(new) }
            Text(verbatim: board.tiles.count == 1 ? "1 tile" : "\(board.tiles.count) tiles")
                .font(.system(size: 11))
                .foregroundStyle(NS.text3)
                .frame(width: 52, alignment: .trailing)
            Button("Show", action: onShow)
                .controlSize(.small)
                .disabled(isCurrent)
            Button(action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(!canDelete)
            .help(canDelete ? "Delete this board" : "The last board can't be deleted")
        }
        .padding(.vertical, 2)
        .onAppear { name = board.name }
    }
}
