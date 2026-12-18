// MenuBarView.swift
// SNAP v1.2 — Live Menu Bar Monitor
// Created by Sevag Bardakjian
// Copyright © 2025-2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import SwiftUI
import AppKit
import Network
import Darwin
import CoreWLAN

// MARK: - Match the hosting NSWindow's appearance to the theme
// (The menu bar popover's window doesn't pick up the app-wide setting on
// its own; this used to force dark for every theme.)

private struct AppearanceEnforcer: NSViewRepresentable {
    let name: NSAppearance.Name
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        let name = self.name
        DispatchQueue.main.async { v.window?.appearance = NSAppearance(named: name) }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        nsView.window?.appearance = NSAppearance(named: name)
    }
}

// MARK: - Live bandwidth monitor (samples continuously in background)

final class MenuBarMonitor: ObservableObject {
    static let shared = MenuBarMonitor()

    @Published var rxRate: Double = 0
    @Published var txRate: Double = 0
    @Published var rxStr: String = "0 KB/s"
    @Published var txStr: String = "0 KB/s"
    @Published var peakRx: Double = 0
    @Published var peakTx: Double = 0
    @Published var rxHistory: [Double] = Array(repeating: 0, count: 30)
    @Published var txHistory: [Double] = Array(repeating: 0, count: 30)
    @Published var isOnline: Bool = true
    @Published var activeInterface: String = "en0"

    // Network health — derived from a periodic gateway ping (every 10 s),
    // judged over the whole history window by the shared `ConnectionHealth`
    // model, so the dot always matches the Gateway Latency tile.
    enum Health { case unknown, good, warn, bad, offline }
    @Published var health: Health = .unknown
    @Published var gatewayState: ConnectionHealth.GatewayState = .measuring
    @Published var gatewayLatencyMs: Double?
    // Rolling latency history for the Gateway Latency tile's sparkline +
    // min/max/avg/jitter/loss stats. Timeouts stored as nil so we can
    // compute loss %.
    @Published var latencyHistory: [Double?] = []
    static let latencyHistoryMax = 30

    private var timer: Timer?
    private var healthTimer: Timer?
    /// Main-thread only. Turns counter readings into rates and skips a
    /// sample when the interface changes or its counters reset.
    private var rates = InterfaceRateTracker()
    private var pathMonitor = NWPathMonitor()
    private let sampleQueue = DispatchQueue(label: "snap.menubar.sample", qos: .utility)
    private let healthQueue = DispatchQueue(label: "snap.menubar.health", qos: .utility)
    private var isSampling = false

    private init() {
        // Find the interface that carries the default route in the
        // background and seed its counters, so the first tick has a
        // reading to compare against.
        sampleQueue.async { [weak self] in
            let iface = RouteInfo.defaultInterface() ?? MenuBarMonitor.detectPrimaryInterface()
            let counters = InterfaceCounters.bytes(iface)
            let now = Date()
            DispatchQueue.main.async {
                guard let self else { return }
                self.activeInterface = iface
                _ = self.rates.rate(interface: iface, counters: counters, at: now)
            }
        }

        // Timer on main runloop — .common fires even during menu tracking
        let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.sample()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t

        pathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.isOnline = path.status == .satisfied }
        }
        pathMonitor.start(queue: .global())

        // Periodic gateway ping for the menu bar health dot.
        let ht = Timer(timeInterval: 10.0, repeats: true) { [weak self] _ in
            self?.pingHealth()
        }
        RunLoop.main.add(ht, forMode: .common)
        healthTimer = ht
        // Kick off the first health check after a short delay so it doesn't
        // race the path monitor and the route lookup.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.pingHealth()
        }
    }

    // MARK: Health probe

    /// One router ping now, for the widgets' Refresh button.
    func checkHealthNow() { pingHealth() }

    private func pingHealth() {
        guard isOnline else {
            self.health = .offline
            self.gatewayLatencyMs = nil
            return
        }
        healthQueue.async { [weak self] in
            guard let self else { return }
            guard let gw = RouteInfo.defaultGateway() else {
                DispatchQueue.main.async {
                    self.health = .unknown
                    self.gatewayLatencyMs = nil
                }
                return
            }
            let ms = Self.singlePing(host: gw)
            DispatchQueue.main.async {
                self.gatewayLatencyMs = ms
                // Roll the history buffer — nil samples represent timeouts and
                // are preserved (unlike Favorites history) so we can compute
                // loss % for the tile.
                self.latencyHistory.append(ms)
                if self.latencyHistory.count > Self.latencyHistoryMax {
                    self.latencyHistory.removeFirst(self.latencyHistory.count - Self.latencyHistoryMax)
                }
                // Judge the window, not this one ping. It used to be `ms < 40`
                // → green, and any single dropped ping → red.
                let s = self.latencyStats
                self.gatewayState = ConnectionHealth.gatewayState(
                    avgMs: s.avg, jitterMs: s.jitter, lossPct: s.lossPct,
                    samples: s.sampleCount, trailingTimeouts: s.trailingTimeouts)
                self.health = self.isOnline ? Self.dotHealth(self.gatewayState) : .offline
            }
        }
    }

    /// Aggregates of the latency history — used by the Gateway Latency and
    /// System Health tiles and the menu bar dot.
    struct LatencyStats {
        let min: Double?
        let avg: Double?
        let max: Double?
        let jitter: Double?
        let lossPct: Double  // 0…100
        let sampleCount: Int
        /// Timeouts in a row at the end of the history — the "down right
        /// now" signal (see `ConnectionHealth.outageTimeouts`).
        let trailingTimeouts: Int

        init(history all: [Double?]) {
            let hits = all.compactMap { $0 }
            sampleCount = all.count
            lossPct = all.isEmpty ? 0 : Double(all.count - hits.count) / Double(all.count) * 100
            trailingTimeouts = all.reversed().prefix { $0 == nil }.count
            guard !hits.isEmpty else {
                min = nil; avg = nil; max = nil; jitter = nil
                return
            }
            let mean = hits.reduce(0, +) / Double(hits.count)
            min = hits.min()
            max = hits.max()
            avg = mean
            // Mean absolute deviation as a light jitter proxy.
            jitter = hits.map { abs($0 - mean) }.reduce(0, +) / Double(hits.count)
        }
    }

    var latencyStats: LatencyStats { LatencyStats(history: latencyHistory) }

    /// Dot color bucket for a gateway state (offline is decided separately).
    static func dotHealth(_ state: ConnectionHealth.GatewayState) -> Health {
        switch state {
        case .measuring:               return .unknown
        case .healthy:                 return .good
        case .slow, .unstable:         return .warn
        case .degraded, .notResponding: return .bad
        }
    }

    /// Synchronous one-shot ping. Returns nil if no response.
    private static func singlePing(host: String) -> Double? {
        let p = Process()
        p.launchPath = "/sbin/ping"
        p.arguments = ["-c", "1", "-W", "1000", host]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8),
              let r = text.range(of: "time=") else { return nil }
        let tail = text[r.upperBound...]
        let token = tail.split(separator: " ").first ?? ""
        return Double(token)
    }

    private func sample() {
        guard !isSampling else { return }
        isSampling = true
        let current = activeInterface

        // Read off the main thread. Follow the default route, so a dock,
        // an Ethernet adapter or a switch from Wi-Fi is picked up. With no
        // default route, keep watching the last interface.
        sampleQueue.async { [weak self] in
            let iface = RouteInfo.defaultInterface() ?? current
            let counters = InterfaceCounters.bytes(iface)
            let now = Date()

            DispatchQueue.main.async {
                guard let s = self else { return }
                if s.activeInterface != iface { s.activeInterface = iface }
                guard let r = s.rates.rate(interface: iface, counters: counters, at: now) else {
                    s.isSampling = false
                    return
                }
                let rxR = r.rx, txR = r.tx
                s.rxRate = rxR
                s.txRate = txR
                s.rxStr  = MenuBarMonitor.formatRate(rxR)
                s.txStr  = MenuBarMonitor.formatRate(txR)
                s.peakRx = Swift.max(s.peakRx, rxR)
                s.peakTx = Swift.max(s.peakTx, txR)
                s.rxHistory.removeFirst()
                s.rxHistory.append(rxR)
                s.txHistory.removeFirst()
                s.txHistory.append(txR)
                s.isSampling = false
            }
        }
    }

    /// Fallback when there's no default route: the en* interface that has
    /// moved the most traffic.
    static func detectPrimaryInterface() -> String {
        var best = "en0"
        var bestBytes: UInt64 = 0
        // Only consider en* interfaces (skip lo, utun, gif, stf, bridge)
        for r in InterfaceCounters.readAll() where r.name.hasPrefix("en") {
            let total = r.traffic.rxBytes &+ r.traffic.txBytes
            if total > bestBytes { bestBytes = total; best = r.name }
        }
        return best
    }

    static func formatRate(_ bps: Double) -> String {
        if bps >= 1_000_000 { return String(format: "%.1f MB/s", bps / 1_000_000) }
        if bps >= 1_000     { return String(format: "%.0f KB/s", bps / 1_000) }
        return String(format: "%.0f B/s", Swift.max(0, bps))
    }

    func formatRate(_ bps: Double) -> String { MenuBarMonitor.formatRate(bps) }

    func formatPeak(_ bps: Double) -> String {
        bps == 0 ? "—" : formatRate(bps)
    }
}

// MARK: - Wi-Fi info helper

struct WiFiInfo {
    var ssid: String = "—"
    var rssi: Int = 0
    var channel: Int = 0
    var band: String = ""
    var txRate: Double = 0
    var security: String = "—"

    static func current() -> WiFiInfo {
        guard let iface = CWWiFiClient.shared().interface() else { return WiFiInfo() }
        var info = WiFiInfo()
        info.ssid = iface.ssid() ?? "—"
        info.rssi = iface.rssiValue()
        if let ch = iface.wlanChannel() {
            info.channel = ch.channelNumber
            info.band = WiFiDashText.bandName(ch.channelBand) ?? ""
        }
        info.txRate = iface.transmitRate()
        // Map security type to short label
        switch iface.security() {
        case .wpa3Personal, .wpa3Enterprise: info.security = "WPA3"
        case .wpa2Personal, .wpa2Enterprise: info.security = "WPA2"
        case .wpaPersonal, .wpaEnterprise:   info.security = "WPA"
        case .dynamicWEP:                           info.security = "WEP"
        case .none:                          info.security = "Open"
        default:                             info.security = "—"
        }
        return info
    }

    /// The Wi-Fi header's "ch 36 · 5 GHz", leaving out what CoreWLAN didn't report.
    static func headerText(channel: Int, band: String) -> String? {
        var parts: [String] = []
        if channel > 0 { parts.append("ch \(channel)") }
        if !band.isEmpty { parts.append(band) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Network detail helper (gateway, DNS)

struct NetworkDetail {
    var gateway: String = "—"
    var dnsServers: [String] = []
    var vpnInterfaces: [(name: String, ip: String)] = []

    static func current() -> NetworkDetail {
        var d = NetworkDetail()

        // Gateway via SCDynamicStore (no `route` shell-out)
        if let gw = RouteInfo.defaultGateway() { d.gateway = gw }

        // DNS from SCDynamicStore, like the rest of SNAP. /etc/resolv.conf
        // can disagree with it on VPN or split DNS.
        d.dnsServers = DNSInfo.systemResolvers()

        // VPN tunnels (utun interfaces with assigned IPs)
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return d }
        defer { freeifaddrs(ifaddr) }
        var addr = ifaddr
        while let ifa = addr {
            let name = String(cString: ifa.pointee.ifa_name)
            if name.hasPrefix("utun"),
               let sa = ifa.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_INET {
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
                let ip = String(cString: buf)
                if ip != "127.0.0.1" { d.vpnInterfaces.append((name: name, ip: ip)) }
            }
            addr = ifa.pointee.ifa_next
        }
        return d
    }
}

// MARK: - Popover shown

/// Calls `onShow` each time the popover's window becomes key, which happens
/// every time the menu bar item is clicked open, and `onHide` when it stops
/// being key or closes, which is when the popover goes away.
private struct PopoverShownWatcher: NSViewRepresentable {
    let onShow: () -> Void
    var onHide: () -> Void = {}
    func makeNSView(context: Context) -> WatcherView {
        let v = WatcherView()
        v.onShow = onShow
        v.onHide = onHide
        return v
    }
    func updateNSView(_ nsView: WatcherView, context: Context) {
        nsView.onShow = onShow
        nsView.onHide = onHide
    }

    final class WatcherView: NSView {
        var onShow: (() -> Void)?
        var onHide: (() -> Void)?
        private var tokens: [NSObjectProtocol] = []
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach { NotificationCenter.default.removeObserver($0) }
            tokens = []
            guard let window else { return }
            let nc = NotificationCenter.default
            tokens.append(nc.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
            ) { [weak self] _ in self?.onShow?() })
            for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                tokens.append(nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.onHide?()
                })
            }
        }
        deinit { tokens.forEach { NotificationCenter.default.removeObserver($0) } }
    }
}

// MARK: - Quick tools text

/// The popover's Quick Ping and DNS lookup results, and when it refreshes.
/// Pure, for tests.
enum MenuBarQuick {
    struct PingSummary: Equatable {
        let text: String
        /// Packet loss ping reported, 0 to 100; nil when it printed none.
        let lossPct: Double?
    }

    /// "avg 12.3 ms · 33.3% loss" from `ping -c 3` output. It always said
    /// "0% loss", even when only one reply came back.
    static func pingSummary(_ out: String) -> PingSummary {
        let loss = lossPercent(out)
        if let r = out.range(of: "min/avg/max"),
           let eq = out[r.upperBound...].range(of: "=") {
            let parts = String(out[eq.upperBound...]).trimmingCharacters(in: .whitespaces)
                .components(separatedBy: "/")
            if parts.count >= 2 {
                let avg = "avg \(parts[1].trimmingCharacters(in: .whitespaces)) ms"
                guard let loss else { return PingSummary(text: avg, lossPct: nil) }
                return PingSummary(text: "\(avg) · \(percentText(loss)) loss", lossPct: loss)
            }
        }
        if loss == 100 { return PingSummary(text: "No response (100% loss)", lossPct: 100) }
        return PingSummary(text: "Failed", lossPct: loss)
    }

    /// The number before "% packet loss" ("66.7" in "1 packets received, 66.7% packet loss").
    static func lossPercent(_ out: String) -> Double? {
        guard let r = out.range(of: "% packet loss") else { return nil }
        let digits = out[..<r.lowerBound].reversed().prefix { $0.isNumber || $0 == "." }
        return Double(String(digits.reversed()))
    }

    /// "0%", "33.3%".
    static func percentText(_ pct: Double) -> String {
        pct == pct.rounded() ? "\(Int(pct))%" : String(format: "%.1f%%", pct)
    }

    /// Up to three addresses from the system resolver, IPv4 first, one per line.
    static func dnsText(host: String, addresses: [String], failure: DashLookup.Failure?) -> String {
        var seen = Set<String>()
        let unique = addresses.filter { seen.insert($0).inserted }
        let v4 = unique.filter { !$0.contains(":") }
        let ordered = v4 + unique.filter { $0.contains(":") }
        guard !ordered.isEmpty else {
            switch failure ?? .notFound {
            case .offline:  return "Couldn't look up \(host). Check that this Mac is online, then try again."
            case .notFound: return "Couldn't find \(host). Check the spelling."
            }
        }
        let shown = ordered.count > 3 ? Array(ordered.prefix(2)) + ["and \(ordered.count - 2) more"]
                                      : ordered
        return shown.joined(separator: "\n")
    }

    /// Refresh when the popover opens, unless a refresh is running or one
    /// just started (the first opening reports both onAppear and the window
    /// becoming key).
    static func shouldRefreshOnShow(lastRefresh: Date?, now: Date, isRefreshing: Bool) -> Bool {
        if isRefreshing { return false }
        guard let lastRefresh else { return true }
        return now.timeIntervalSince(lastRefresh) >= 2
    }
}

// MARK: - Main View

struct MenuBarView: View {
    @StateObject private var monitor = MenuBarMonitor.shared
    private var themeMgr = ThemeManager.shared
    @State private var externalIP = "Loading…"
    @State private var interfaces: [(String, String)] = []
    @State private var wifiInfo = WiFiInfo()
    @State private var netDetail = NetworkDetail()
    @State private var isRefreshing = false
    @State private var quickHost = ""
    @State private var pingResult = ""
    @State private var pingLoss: Double?
    @State private var lastRefresh: Date?
    @State private var dnsHost = ""
    @State private var dnsResult = ""
    /// The latest quick DNS lookup; an older, slower one doesn't overwrite it
    @State private var dnsRequest = 0
    @State private var wifiExpanded = true
    @State private var netExpanded = true
    @State private var vpnExpanded = true
    @State private var changesExpanded = true
    @ObservedObject private var changeLog = NetworkChangeLog.shared
    @State private var toolsExpanded = true

    // Computed so theme changes propagate (stored `let`s would freeze at init).
    private var bg0: Color { NS.bg0 }
    private var bg1: Color { NS.bg2 }
    private var bg2: Color { NS.bg3 }
    private var bg3: Color { NS.bg3.opacity(0.9) }

    /// Text and hairline color at a given strength: white on dark themes
    /// (the original design), black on Daylight. The backgrounds above
    /// already follow the theme, so the fixed white text this replaces
    /// vanished on Daylight's light surfaces.
    private func ink(_ alpha: Double) -> Color {
        themeMgr.current.isLight ? Color.black.opacity(alpha) : Color.white.opacity(alpha)
    }

    // Text uses the theme's text colors, checked against the surface it sits
    // on: faint white or black (ink at 15 to 30%) measured under 3:1 in
    // every theme. ink() is left for hairlines and fills only.

    /// Captions and labels: secondary text, nudged to 4.5:1 where a theme falls short.
    private func secondary(on bg: Color) -> Color {
        ThemeContrast.readable(NS.text2, on: bg, toward: NS.text1)
    }
    /// An accent used as text (rates, Online, links, badges): same hue, at least 4.5:1.
    private func accent(_ c: Color, on bg: Color) -> Color {
        ThemeContrast.readable(c, on: bg, toward: NS.text1)
    }
    /// Icons: at least 3:1.
    private func glyph(_ c: Color, on bg: Color) -> Color {
        ThemeContrast.readable(c, on: bg, toward: NS.text1, minimum: 3)
    }
    /// The surface under a tinted badge.
    private func tinted(_ c: Color, over bg: Color) -> Color {
        ThemeContrast.flatten(c.opacity(0.15), over: bg)
    }
    private var fieldBg: Color { ThemeContrast.flatten(ink(0.06), over: bg0) }

    var body: some View {
        VStack(spacing: 0) {
            header
            ratesRow
            sparklineRow
            if wifiInfo.ssid != "—" { wifiSection }
            networkSection
            if !netDetail.vpnInterfaces.isEmpty { vpnSection }
            if !changeLog.entries.isEmpty { changesSection }
            quickToolsSection
            footer
        }
        .frame(width: 300)
        .background(bg0)
        .background(AppearanceEnforcer(name: themeMgr.current.appearanceName))
        .background(PopoverShownWatcher(onShow: { popoverShown() },
                                        onHide: { FavoritesManager.shared.setPopoverShown(false) }))
        .onAppear { popoverShown() }
        .onDisappear { FavoritesManager.shared.setPopoverShown(false) }
    }

    /// Refreshes the popover, and lets favorites be pinged while it shows
    /// (idle in the menu bar, they otherwise aren't).
    private func popoverShown() {
        refreshOnShow()
        FavoritesManager.shared.setPopoverShown(true)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 9) {
            AppLogo(size: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text("SNAP").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(NS.text1)
                Text("Live Monitor").font(.system(size: 9))
                    .foregroundStyle(secondary(on: bg2))
            }
            Spacer()
            HStack(spacing: 4) {
                Circle().fill(monitor.isOnline ? NS.green : NS.red)
                    .frame(width: 5, height: 5)
                Text(monitor.isOnline ? "Online" : "Offline")
                    .font(.system(size: 9))
                    .foregroundStyle(accent(monitor.isOnline ? NS.green : NS.red, on: bg2))
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(bg2)
    }

    // MARK: - Live rates

    private var ratesRow: some View {
        HStack(spacing: 0) {
            rateCell(label: "DOWNLOAD", value: monitor.rxStr,
                     peak: monitor.formatPeak(monitor.peakRx), color: NS.green)
            Divider().background(ink(0.05))
            rateCell(label: "UPLOAD", value: monitor.txStr,
                     peak: monitor.formatPeak(monitor.peakTx), color: NS.blue)
        }
        .background(bg1)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ink(0.06)).frame(height: 0.5)
        }
    }

    private func rateCell(label: String, value: String, peak: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(secondary(on: bg1))
            Text(value)
                .font(.system(size: 15, weight: .medium, design: .monospaced))
                .foregroundStyle(accent(color, on: bg1))
            Text("peak \(peak)")
                .font(.system(size: 9))
                .foregroundStyle(secondary(on: bg1))
        }
        .padding(.horizontal, 13).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Sparkline

    private var sparklineRow: some View {
        VStack(spacing: 0) {
            sparkBar(history: monitor.rxHistory, color: NS.green,
                     label: "↓ RX", rateStr: monitor.rxStr, isTop: true)
            Rectangle().fill(ink(0.04)).frame(height: 0.5)
            sparkBar(history: monitor.txHistory, color: NS.blue,
                     label: "↑ TX", rateStr: monitor.txStr, isTop: false)
        }
        .background(bg1)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ink(0.06)).frame(height: 0.5)
        }
    }

    private func sparkBar(history: [Double], color: Color,
                           label: String, rateStr: String, isTop: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(secondary(on: bg1))
                Text(rateStr)
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(accent(color, on: bg1))
                Spacer()
                Text(isTop ? "\(monitor.activeInterface) · 2s" : "last 30 samples")
                    .font(.system(size: 9))
                    .foregroundStyle(secondary(on: bg1))
            }
            GeometryReader { geo in
                let peakVal = Swift.max(1.0, history.max() ?? 1.0)
                let totalSpacing: CGFloat = 29 * 2
                let barW = (geo.size.width - totalSpacing) / 30
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(Array(history.enumerated()), id: \.offset) { i, v in
                        let ratio = CGFloat(v / peakVal)
                        let h: CGFloat = v > 0 ? Swift.max(3, ratio * 20) : 2
                        RoundedRectangle(cornerRadius: 1)
                            .fill(color.opacity(i == 29 ? 1.0 : (v > 0 ? 0.6 : 0.15)))
                            .frame(width: Swift.max(1, barW), height: h)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            .frame(height: 22)
        }
        .padding(.horizontal, 13)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    // MARK: - Wi-Fi section

    private var wifiSection: some View {
        VStack(spacing: 0) {
            sectionHeader(
                label: "Wi-Fi",
                badge: wifiInfo.ssid != "—" ? "Connected" : nil,
                badgeColor: NS.green,
                trailing: WiFiInfo.headerText(channel: wifiInfo.channel, band: wifiInfo.band),
                expanded: $wifiExpanded
            )
            if wifiExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(wifiInfo.ssid)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(NS.text1)
                        Spacer()
                        signalBars(rssi: wifiInfo.rssi)
                        Text(wifiInfo.security)
                            .font(.system(size: 9)).padding(.horizontal, 5).padding(.vertical, 2)
                            .background(NS.green.opacity(0.15)).cornerRadius(3)
                            .foregroundStyle(accent(NS.green, on: tinted(NS.green, over: bg0)))
                    }
                    HStack(spacing: 16) {
                        infoCell(label: "RSSI", value: "\(wifiInfo.rssi) dBm",
                                 color: accent(wifiInfo.rssi > -60 ? NS.green : wifiInfo.rssi > -75 ? NS.amber : NS.red, on: bg0))
                        infoCell(label: "TX RATE", value: "\(Int(wifiInfo.txRate)) Mbps",
                                 color: NS.text1)
                    }
                }
                .padding(.horizontal, 13).padding(.vertical, 8)
                .background(bg0)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(ink(0.06)).frame(height: 0.5)
                }
            }
        }
    }

    // MARK: - Network section

    private var networkSection: some View {
        VStack(spacing: 0) {
            sectionHeader(label: "Network", badge: nil, badgeColor: .clear,
                          trailing: nil, expanded: $netExpanded)
            if netExpanded {
                VStack(spacing: 3) {
                    ForEach(interfaces, id: \.0) { (name, ip) in
                        netRow(icon: "antenna.radiowaves.left.and.right",
                               label: name == "en0" ? "Local (\(name))" : name,
                               value: ip, copyable: true)
                    }
                    netRow(icon: "globe", label: "External IP",
                           value: externalIP, copyable: true)
                    if netDetail.gateway != "—" {
                        netRow(icon: "arrow.triangle.swap", label: "Gateway",
                               value: netDetail.gateway, copyable: true)
                    }
                    if !netDetail.dnsServers.isEmpty {
                        netRow(icon: "person.crop.circle",
                               label: "DNS",
                               value: netDetail.dnsServers.prefix(2).joined(separator: ", "),
                               copyable: false)
                    }
                }
                .padding(.horizontal, 13).padding(.vertical, 8)
                .background(bg0)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(ink(0.06)).frame(height: 0.5)
                }
            }
        }
    }

    // MARK: - VPN section

    private var vpnSection: some View {
        VStack(spacing: 0) {
            sectionHeader(
                label: "VPN / Tunnels",
                badge: "\(netDetail.vpnInterfaces.count) active",
                badgeColor: NS.amber,
                trailing: nil,
                expanded: $vpnExpanded
            )
            if vpnExpanded {
                VStack(spacing: 5) {
                    ForEach(netDetail.vpnInterfaces, id: \.name) { vpn in
                        HStack(spacing: 7) {
                            Circle().fill(NS.amber).frame(width: 5, height: 5)
                            Text(vpn.name)
                                .font(.system(size: 10))
                                .foregroundStyle(NS.text1)
                            Spacer()
                            Text(vpn.ip)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(secondary(on: bg0))
                            Text("Active")
                                .font(.system(size: 9)).padding(.horizontal, 5).padding(.vertical, 2)
                                .background(NS.amber.opacity(0.12)).cornerRadius(3)
                                .foregroundStyle(accent(NS.amber, on: tinted(NS.amber, over: bg0)))
                        }
                    }
                }
                .padding(.horizontal, 13).padding(.vertical, 8)
                .background(bg0)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(ink(0.06)).frame(height: 0.5)
                }
            }
        }
    }

    // MARK: - Recent changes section

    private static let changeTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let changeDay: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()

    private var changesSection: some View {
        VStack(spacing: 0) {
            sectionHeader(label: "Recent Changes", badge: nil, badgeColor: .clear,
                          trailing: nil, expanded: $changesExpanded)
            if changesExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(changeLog.entries.prefix(3)) { e in
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Image(systemName: e.kind.icon)
                                .font(.system(size: 9))
                                .foregroundStyle(glyph(e.kind.isWarning ? NS.amber : NS.blue, on: bg0))
                                .frame(width: 12)
                            Text(Calendar.current.isDateInToday(e.date)
                                 ? Self.changeTime.string(from: e.date) : Self.changeDay.string(from: e.date))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(secondary(on: bg0))
                                .frame(width: 40, alignment: .leading)
                            Text("\(e.kind.title): \(e.text)")
                                .font(.system(size: 10))
                                .foregroundStyle(NS.text1)
                                .lineLimit(2)
                                .help(e.text)
                        }
                    }
                    Button { NetworkChangeLogWindow.shared.open() } label: {
                        Text("Show all \(changeLog.entries.count)…")
                            .font(.system(size: 10))
                            .foregroundStyle(accent(NS.blue, on: bg0))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 13).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(bg0)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(ink(0.06)).frame(height: 0.5)
                }
            }
        }
    }

    // MARK: - Quick Tools section

    private var quickToolsSection: some View {
        VStack(spacing: 0) {
            sectionHeader(label: "Quick Tools", badge: nil, badgeColor: .clear,
                          trailing: nil, expanded: $toolsExpanded)
            if toolsExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    // Ping
                    toolLabel("PING")
                    // Fields and buttons: a 1 pt outline. A 0.5 pt one can't
                    // land on a pixel on 1x displays and smears into a soft edge.
                    HStack(spacing: 6) {
                        TextField("Host or IP", text: $quickHost,
                                  prompt: Text("Host or IP").foregroundColor(secondary(on: fieldBg)))
                            .textFieldStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundStyle(NS.text1)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(fieldBg)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(ink(0.16), lineWidth: 1))
                        Button("Ping") { quickPing() }
                            .font(.system(size: 11))
                            .buttonStyle(.plain)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(ink(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(ink(0.16), lineWidth: 1))
                            // Primary text: macOS dims it while disabled, and
                            // a dimmer starting color made it unreadable.
                            .foregroundStyle(NS.text1)
                            .disabled(quickHost.isEmpty)
                    }
                    if !pingResult.isEmpty {
                        Text(pingResult)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(accent(!pingResult.contains("ms") ? NS.red
                                                    : (pingLoss ?? 0) > 0 ? NS.amber : NS.green, on: bg0))
                    }

                    // DNS
                    toolLabel("DNS LOOKUP")
                    HStack(spacing: 6) {
                        TextField("Domain", text: $dnsHost,
                                  prompt: Text("Domain").foregroundColor(secondary(on: fieldBg)))
                            .textFieldStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundStyle(NS.text1)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(fieldBg)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(ink(0.16), lineWidth: 1))
                        Button("Look up") { quickDNS() }
                            .font(.system(size: 11))
                            .buttonStyle(.plain)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(ink(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(ink(0.16), lineWidth: 1))
                            // Primary text: macOS dims it while disabled, and
                            // a dimmer starting color made it unreadable.
                            .foregroundStyle(NS.text1)
                            .disabled(dnsHost.isEmpty)
                    }
                    if !dnsResult.isEmpty {
                        Text(dnsResult)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(NS.text1)
                            .lineLimit(3)
                    }
                }
                .padding(.horizontal, 13).padding(.vertical, 8)
                .background(bg0)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(ink(0.06)).frame(height: 0.5)
                }
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button {
                NSWorkspace.shared.openApplication(
                    at: Bundle.main.bundleURL,
                    configuration: NSWorkspace.OpenConfiguration()
                )
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "network").font(.system(size: 10))
                    Text("Open SNAP").font(.system(size: 10))
                }
                .foregroundStyle(accent(NS.blue, on: bg2))
            }
            .buttonStyle(.plain)

            Spacer()
            Text("v\(AppInfo.version)")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(secondary(on: bg2))
            Button { refreshAll() } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
                    .foregroundStyle(secondary(on: bg2).opacity(isRefreshing ? 0.4 : 1))
            }
            .buttonStyle(.plain)
            .disabled(isRefreshing)
        }
        .padding(.horizontal, 13).padding(.vertical, 8)
        .background(bg2)
    }

    // MARK: - Reusable sub-views

    private func sectionHeader(label: String, badge: String?, badgeColor: Color,
                                trailing: String?, expanded: Binding<Bool>) -> some View {
        Button { withAnimation(.easeInOut(duration: 0.15)) { expanded.wrappedValue.toggle() } } label: {
            HStack(spacing: 6) {
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(secondary(on: bg2))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(NS.text1)
                if let badge = badge {
                    Text(badge)
                        .font(.system(size: 9)).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(badgeColor.opacity(0.15)).cornerRadius(3)
                        .foregroundStyle(accent(badgeColor, on: tinted(badgeColor, over: bg2)))
                }
                Spacer()
                if let trailing = trailing {
                    Text(trailing)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(secondary(on: bg2))
                }
            }
            .padding(.horizontal, 13).padding(.vertical, 7)
            .background(bg2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ink(0.06)).frame(height: 0.5)
        }
    }

    private func netRow(icon: String, label: String, value: String, copyable: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 10)).foregroundStyle(glyph(NS.blue, on: bg0)).frame(width: 12)
            Text(label)
                .font(.system(size: 10)).foregroundStyle(secondary(on: bg0))
                .frame(width: 76, alignment: .leading)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(NS.text1)
                .textSelection(.enabled)
                .lineLimit(1)
            Spacer()
            if copyable {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 9)).foregroundStyle(secondary(on: bg0))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 2)
    }

    private func infoCell(label: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 9)).foregroundStyle(secondary(on: bg0))
            Text(value).font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(color)
        }
    }

    private func signalBars(rssi: Int) -> some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach([4,7,10,13], id: \.self) { h in
                let active = rssi > -90 && (h == 4 || (rssi > -75 && h == 7) ||
                             (rssi > -65 && h == 10) || (rssi > -55 && h == 13))
                RoundedRectangle(cornerRadius: 1)
                    .fill(active ? NS.green : ink(0.25))
                    .frame(width: 3, height: CGFloat(h))
            }
        }
    }

    private func toolLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(secondary(on: bg0))
    }

    // MARK: - Actions

    private func quickPing() {
        guard !quickHost.isEmpty else { return }
        pingResult = "Pinging…"
        pingLoss = nil
        Task {
            let out = await Shell.run("/sbin/ping", args: ["-c", "3", "-t", "5", quickHost])
            let summary = MenuBarQuick.pingSummary(out)
            await MainActor.run {
                pingResult = summary.text
                pingLoss = summary.lossPct
            }
        }
    }

    /// Looks the name up the way the Mac does (system resolver: hosts file,
    /// VPN and split DNS, .local), like the Dashboard's DNS card. It used to
    /// ask Cloudflare over HTTPS and list CNAME targets as addresses.
    private func quickDNS() {
        let host = dnsHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        dnsResult = "Looking up…"
        dnsRequest += 1
        let request = dnsRequest
        DispatchQueue.global(qos: .userInitiated).async {
            let found = DashLookup.resolve(host, family: AF_UNSPEC)
            let failure = found.addresses.isEmpty
                ? DashLookup.failure(code: found.code, offline: DashLookup.isOffline())
                : nil
            let text = MenuBarQuick.dnsText(host: host, addresses: found.addresses, failure: failure)
            DispatchQueue.main.async { if request == dnsRequest { dnsResult = text } }
        }
    }

    /// Runs on every opening of the popover. The window can keep this view
    /// between openings, so onAppear alone may fire only the first time.
    private func refreshOnShow() {
        guard MenuBarQuick.shouldRefreshOnShow(lastRefresh: lastRefresh, now: Date(),
                                               isRefreshing: isRefreshing) else { return }
        refreshAll()
    }

    private func refreshAll() {
        isRefreshing = true
        lastRefresh = Date()
        wifiInfo = WiFiInfo.current()
        netDetail = NetworkDetail.current()
        loadLocalIPs()
        Task {
            await fetchExternalIP()
            await MainActor.run { isRefreshing = false }
        }
    }

    private func loadLocalIPs() {
        var ifaces: [(String, String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return }
        defer { freeifaddrs(ifaddr) }
        var addr = ifaddr
        while let ifa = addr {
            let name = String(cString: ifa.pointee.ifa_name)
            if let sa = ifa.pointee.ifa_addr,
               Int32(sa.pointee.sa_family) == AF_INET, name.hasPrefix("en") {
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
                let ip = String(cString: buf)
                if ip != "127.0.0.1" { ifaces.append((name, ip)) }
            }
            addr = ifa.pointee.ifa_next
        }
        interfaces = ifaces
    }

    @MainActor
    private func fetchExternalIP() async {
        guard let url = URL(string: "https://api.ipify.org") else { return }
        if let (data, response) = try? await URLSession.shared.data(from: url) {
            externalIP = PublicIPReply.address(from: data, response: response) ?? "Unavailable"
        } else {
            externalIP = "Unavailable"
        }
    }
}

#Preview { MenuBarView() }
