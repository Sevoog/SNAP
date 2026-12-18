// BandwidthMonitorView.swift
// SNAP — Bandwidth Monitor with latency, jitter, packet loss, retransmits
// Created by Sevag Bardakjian
// Copyright © 2025-2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import SwiftUI
import Charts
import Darwin
import Network

// MARK: - Sample model

struct BandwidthSample: Identifiable, Hashable {
    let id = UUID()
    static func == (l: BandwidthSample, r: BandwidthSample) -> Bool { l.id == r.id }
    func hash(into h: inout Hasher) { h.combine(id) }
    let time: Date
    let rxBps: Double
    let txBps: Double
    let interface: String
}

// MARK: - Chart helpers

/// X axis gridlines and labels for the bandwidth charts, picked from how much
/// time the chart spans. One 15-second stride for every range drew 240
/// gridlines on 1 h and about 40,000 on 7 d, with no hour or date.
struct BandwidthTimeAxis: Equatable {
    let component: Calendar.Component
    let count: Int
    let format: Date.FormatStyle

    /// Live and 5 min stay in seconds and minutes, 1 h and 6 h show hour and
    /// minute, 24 h shows hours, 7 d shows the day. A history range with
    /// only a little data in it gets the finer axis that data needs.
    static func forSpan(_ seconds: TimeInterval) -> BandwidthTimeAxis {
        switch seconds {
        case ..<150:     return .init(component: .second, count: 15, format: .dateTime.minute().second())
        case ..<600:     return .init(component: .minute, count: 1,  format: .dateTime.hour().minute())
        case ..<5_400:   return .init(component: .minute, count: 10, format: .dateTime.hour().minute())
        case ..<28_800:  return .init(component: .hour,   count: 1,  format: .dateTime.hour().minute())
        case ..<129_600: return .init(component: .hour,   count: 3,  format: .dateTime.hour())
        default:         return .init(component: .day,    count: 1,  format: .dateTime.weekday(.abbreviated).day())
        }
    }

    static func forSamples(_ samples: [BandwidthSample]) -> BandwidthTimeAxis {
        guard let first = samples.first, let last = samples.last else { return forSpan(0) }
        return forSpan(last.time.timeIntervalSince(first.time))
    }

    /// Length of one stride, for checking how many gridlines a span draws.
    var strideSeconds: TimeInterval {
        switch component {
        case .second: return TimeInterval(count)
        case .minute: return TimeInterval(count * 60)
        case .hour:   return TimeInterval(count * 3_600)
        default:      return TimeInterval(count * 86_400)
        }
    }
}

/// What the latency and packet loss sections show in place of a chart.
enum MonitorReadingState: Equatable {
    case chart         // two or more readings
    case measuring     // running, first readings on the way
    case unreachable   // running, and the last round got no reply at all
    case idle          // not running

    /// `lastRoundLost` is true when every probe in the latest round went
    /// unanswered (packet loss 100%).
    static func decide(isRunning: Bool, readings: Int, lastRoundLost: Bool) -> MonitorReadingState {
        if readings > 1 { return .chart }
        if !isRunning { return .idle }
        return lastRoundLost ? .unreachable : .measuring
    }
}

/// An address the Bandwidth Monitor times TCP connections to.
struct LatencyTarget: Equatable {
    let host: String
    let port: UInt16

    /// Tried in order: 1.1.1.1:80 is the usual one; the others are used only
    /// when it gets no answer and they do.
    static let all = [LatencyTarget(host: "1.1.1.1", port: 80),
                      LatencyTarget(host: "1.1.1.1", port: 443),
                      LatencyTarget(host: "8.8.8.8", port: 443)]
}

/// The Bandwidth Monitor's latency round: a few TCP connects in a row, each
/// timed. Blocking; run off the main thread.
enum LatencyProbe {
    static let probesPerRound = 4
    static let timeout: TimeInterval = 3
    /// A round stops early when this many probes in a row go unanswered
    /// from the start, so a blocked address is found in about 6 s, not 12.
    static let giveUpAfter = 2
    /// While measuring to a backup address, every this many rounds (about
    /// a minute) SNAP checks whether the usual one answers again.
    static let retryUsualEvery = 20

    /// Connect times in ms for the probes that got an answer.
    static func round(to target: LatencyTarget, giveUpAfter: Int = probesPerRound) -> (times: [Double], lost: Int) {
        round(giveUpAfter: giveUpAfter) { connectTime(to: target) }
    }

    /// One round of `probe` (ms, or nil for no answer). If the first
    /// `giveUpAfter` probes all go unanswered the round ends there and
    /// counts as fully lost.
    static func round(giveUpAfter: Int, probe: () -> Double?) -> (times: [Double], lost: Int) {
        var times: [Double] = []
        for i in 0..<probesPerRound {
            if let ms = probe() { times.append(ms) }
            if times.isEmpty && i + 1 >= giveUpAfter { break }
        }
        return (times, probesPerRound - times.count)
    }

    /// Where the next round measures: the usual address again when it's
    /// time to check and it answers, otherwise `current`.
    static func nextTarget(current: LatencyTarget, round: Int,
                           usualAnswers: () -> Bool) -> LatencyTarget {
        let usual = LatencyTarget.all[0]
        guard current != usual, round > 0, round % retryUsualEvery == 0 else { return current }
        return usualAnswers() ? usual : current
    }

    /// The first of `targets` (in order) that answers one probe, checked
    /// all at once.
    static func firstAnswering(_ targets: [LatencyTarget]) -> LatencyTarget? {
        guard !targets.isEmpty else { return nil }
        var answered = [Bool](repeating: false, count: targets.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: targets.count) { i in
            let ok = connectTime(to: targets[i]) != nil
            lock.lock(); answered[i] = ok; lock.unlock()
        }
        return zip(targets, answered).first { $0.1 }?.0
    }

    /// Loss, average and jitter for one round.
    static func stats(times: [Double], probes: Int) -> (loss: Double, avg: Double, jitter: Double) {
        guard !times.isEmpty, probes > 0 else { return (100, 0, 0) }
        let loss = Double(probes - times.count) / Double(probes) * 100
        let avg = times.reduce(0, +) / Double(times.count)
        let jitter = times.count > 1
            ? times.map { abs($0 - avg) }.reduce(0, +) / Double(times.count)
            : 0
        return (loss, avg, jitter)
    }

    /// Whether a connection state is an answer (true), no answer (false),
    /// or not decided yet (nil). A refused connection is an answer: the
    /// host sent it back, so the round trip is real. It arrives as
    /// `.waiting`, which the old code never counted.
    static func answered(_ state: NWConnection.State) -> Bool? {
        if case .cancelled = state { return false }
        guard let status = PortScan.status(for: state) else { return nil }
        return status != .filtered
    }

    /// Milliseconds to an answer, or nil if none came within `timeout`.
    static func connectTime(to target: LatencyTarget) -> Double? {
        guard let port = NWEndpoint.Port(rawValue: target.port) else { return nil }
        let conn = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: .tcp)
        let lock = NSLock()
        var result: Double?
        var done = false
        let sema = DispatchSemaphore(value: 0)
        let t0 = Date()
        conn.stateUpdateHandler = { state in
            guard let ok = answered(state) else { return }
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            if ok { result = Date().timeIntervalSince(t0) * 1000 }
            lock.unlock()
            sema.signal()
        }
        conn.start(queue: .global())
        if sema.wait(timeout: .now() + timeout) == .timedOut {
            lock.lock(); done = true; lock.unlock()
        }
        // Required teardown, answered or not; a connection left open leaked
        // for the whole session
        conn.cancel()
        lock.lock(); defer { lock.unlock() }
        return result
    }
}

/// The Bandwidth Monitor's DNS reading: one lookup sent straight to the
/// Mac's DNS server, timed. Going through macOS (getaddrinfo) mostly timed
/// macOS's own saved answer, a few ms, not the network. Blocking; run off
/// the main thread.
enum DNSLatencyProbe {
    static let name = "one.one.one.one"
    static let timeout: TimeInterval = 3

    enum Reading: Equatable {
        case answered(ms: Double, server: String?)
        /// No answer, or an error answer. Shown as "Failed", not as no data.
        case failed(server: String?)
    }

    /// The first IPv4 DNS server, which is the one SNAP can send to directly.
    static func server(from resolvers: [String]) -> String? {
        resolvers.first { IPv4Address($0) != nil }
    }

    /// Asks `server` when there's one; with none (no IPv4 DNS server), falls
    /// back to `system`, macOS's own lookup. Each returns ms, or nil for a failure.
    static func measure(resolvers: [String], ask: (String) -> Double?,
                        system: () -> Double?) -> Reading {
        let server = server(from: resolvers)
        let ms = server.map(ask) ?? system()
        guard let ms else { return .failed(server: server) }
        return .answered(ms: ms, server: server)
    }

    static func ask(_ server: String) -> Double? {
        (try? DNSWire.query(server: server, name: name, type: .a, timeout: timeout))?.elapsedMs
    }

    static func systemLookup() -> Double? {
        let t0 = Date()
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, "80", &hints, &res) == 0 else { return nil }
        freeaddrinfo(res)
        return Date().timeIntervalSince(t0) * 1000
    }
}

// MARK: - Monitor

final class BandwidthMonitor: ObservableObject {
    // Bandwidth
    @Published var samples: [BandwidthSample] = []
    @Published var currentRx: Double = 0
    @Published var currentTx: Double = 0
    @Published var peakRx: Double = 0
    @Published var peakTx: Double = 0
    @Published var totalRx: Double = 0
    @Published var totalTx: Double = 0
    @Published var selectedInterface = BandwidthMonitor.initialInterface(
        defaultRoute: RouteInfo.defaultInterface(), available: BandwidthMonitor.availableInterfaces())
    @Published var isRunning = false

    /// The interface picker is locked while the monitor runs, so Peak, Total
    /// and the chart never mix two interfaces. Stop to choose another one.
    var canChooseInterface: Bool { !isRunning }
    static let interfaceLockedHelp = "Stop the monitor to choose another interface"
    // Latency & quality
    @Published var latencyMs: Double = 0
    @Published var jitterMs: Double = 0
    @Published var packetLoss: Double = 0
    @Published var latencyHistory: [Double] = []
    @Published var packetLossHistory: [Double] = []
    @Published var sessionSeconds: Int = 0
    // Quality score 0–100
    @Published var qualityScore: Int = 100
    @Published var qualityLabel: String = "Excellent"
    // v1.2 additions
    @Published var retransmitRate: Double = 0      // % of segments retransmitted
    @Published var tcpRetransmits: UInt32 = 0      // cumulative count this session
    @Published var dnsLatencyMs: Double = 0        // DNS resolution time
    /// The last DNS lookup got no answer or an error answer.
    @Published var dnsFailed = false
    /// The DNS server timed, or nil when macOS's own lookup was used.
    @Published var dnsServer: String?
    /// Enough packets have been sent this session for the retransmit rate
    /// to mean something (see `retransmitRate(retransmits:sent:)`).
    @Published var retransmitMeasured = false
    @Published var ispName: String = "—"           // ISP / org name
    @Published var asnInfo: String = "—"           // ASN string
    @Published var externalIP: String = "—"

    private var timer: Timer?
    private var latencyTimer: Timer?
    private var sessionTimer: Timer?
    private var ispTimer: Timer?
    private var rates = InterfaceRateTracker()
    private var lastTime = Date()
    private var lastPingTimes: [Double] = []
    private var baseRetransmits: UInt32 = 0        // snapshot at session start
    private var baseTCPSent: UInt32 = 0
    private let maxSamples = 120
    /// Where latency is measured. Starts at `LatencyTarget.all[0]` and
    /// moves to the next one only when the current one stops answering but
    /// another does (a firewall blocking 1.1.1.1:80 used to read as 100%
    /// packet loss and "Critical" on a working connection).
    @Published private(set) var latencyTarget = LatencyTarget.all[0]
    /// A latency round is running. Rounds can take up to 12 s when probes go
    /// unanswered, and the timer fires every 3 s; without this they piled up.
    private var latencyRoundRunning = false
    /// Rounds measured this session, for the periodic check of the usual
    /// address while on a backup one
    private var latencyRounds = 0
    /// Bumped by start() and stop() so a round from an earlier session
    /// doesn't land in this one.
    private var latencySession = 0
    /// A DNS lookup is running, so a slow one doesn't overlap the next.
    private var dnsRunning = false

    func start() {
        isRunning = true
        latencySession += 1
        latencyRoundRunning = false
        latencyRounds = 0
        latencyTarget = LatencyTarget.all[0]
        latencyHistory = []; packetLossHistory = []
        latencyMs = 0; jitterMs = 0; packetLoss = 0
        retransmitRate = 0; tcpRetransmits = 0; retransmitMeasured = false
        dnsLatencyMs = 0; dnsFailed = false; dnsRunning = false
        restartBandwidth()
        // Snapshot TCP stats at session start so retransmit rate is session-relative
        let (rt, sent) = Self.readTCPStats()
        baseRetransmits = rt; baseTCPSent = sent

        // Bandwidth — every 1s
        let bwt = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.sampleBandwidth() }
        RunLoop.main.add(bwt, forMode: .common); timer = bwt

        // Latency + jitter + packet loss + TCP retransmits — every 3s
        let lt = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in self?.measureLatency() }
        RunLoop.main.add(lt, forMode: .common); latencyTimer = lt

        // DNS latency — every 10s
        let dt = Timer(timeInterval: 10.0, repeats: true) { [weak self] _ in self?.measureDNS() }
        RunLoop.main.add(dt, forMode: .common); ispTimer = dt
        measureDNS()  // immediate first reading

        // Session clock
        let st = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.sessionSeconds += 1 }
        }
        RunLoop.main.add(st, forMode: .common); sessionTimer = st

        // ISP info — once at start
        fetchISPInfo()
    }

    /// Clears the download and upload readings and starts counting again
    /// from the selected interface's current byte counters. Also restarts
    /// the session clock, since Total is "this session".
    private func restartBandwidth() {
        samples = []
        currentRx = 0; currentTx = 0
        peakRx = 0; peakTx = 0
        totalRx = 0; totalTx = 0
        sessionSeconds = 0
        rates.reset()
        lastTime = Date()
        _ = rates.rate(interface: selectedInterface, counters: getBytes(), at: lastTime)
    }

    func stop() {
        timer?.invalidate(); latencyTimer?.invalidate()
        sessionTimer?.invalidate(); ispTimer?.invalidate()
        timer = nil; latencyTimer = nil; sessionTimer = nil; ispTimer = nil
        latencySession += 1
        latencyRoundRunning = false
        dnsRunning = false
        isRunning = false
    }

    // MARK: Bandwidth sampling

    private func sampleBandwidth() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastTime)
        lastTime = now
        let iface = selectedInterface
        // nil: the interface changed or its counters reset. Skip the sample
        // rather than record a zero or a huge rate.
        guard elapsed > 0,
              let r = rates.rate(interface: iface, counters: getBytes(), at: now)
        else { return }
        let rxRate = r.rx, txRate = r.tx

        DispatchQueue.main.async { [weak self] in
            // Measured after Stop, or on an interface that's no longer
            // selected (the picker is locked while running): drop it
            guard let s = self, s.isRunning, s.selectedInterface == iface else { return }
            s.currentRx = rxRate; s.currentTx = txRate
            s.peakRx = Swift.max(s.peakRx, rxRate)
            s.peakTx = Swift.max(s.peakTx, txRate)
            s.totalRx += rxRate * elapsed
            s.totalTx += txRate * elapsed
            let sample = BandwidthSample(time: now, rxBps: rxRate, txBps: txRate, interface: iface)
            if s.samples.count >= s.maxSamples { s.samples.removeFirst() }
            s.samples.append(sample)
            s.updateQuality()
            // Persist to SQLite for the time-range view. The store dispatches
            // the actual write off-thread; we just hand it the snapshot.
            BandwidthHistoryStore.shared.insert(HistorySample(
                ts: now,
                iface: iface,
                rxBps: rxRate,
                txBps: txRate,
                latencyMs:     s.latencyMs > 0     ? s.latencyMs     : nil,
                jitterMs:      s.jitterMs > 0      ? s.jitterMs      : nil,
                lossPct:       s.packetLoss,
                retransmitPct: s.retransmitRate > 0 ? s.retransmitRate : nil,
                dnsLatencyMs:  s.dnsLatencyMs > 0  ? s.dnsLatencyMs   : nil,
                quality:       s.qualityScore
            ))
        }
    }

    // MARK: Latency + jitter + packet loss via TCP connect

    private func measureLatency() {
        // Main thread (the timer runs on the main run loop)
        guard !latencyRoundRunning else { return }
        latencyRoundRunning = true
        latencyRounds += 1
        let session = latencySession
        let roundNumber = latencyRounds
        let current = latencyTarget

        DispatchQueue.global(qos: .utility).async { [weak self] in
            // Back to the usual address once it answers again
            let target = LatencyProbe.nextTarget(current: current, round: roundNumber) {
                LatencyProbe.connectTime(to: LatencyTarget.all[0]) != nil
            }
            var used = target
            var round = LatencyProbe.round(to: target, giveUpAfter: LatencyProbe.giveUpAfter)
            if round.times.isEmpty {
                // Nothing answered. Is it this address or the connection?
                // If another target answers, measure there instead of
                // reporting a blocked port as packet loss.
                if let alt = LatencyProbe.firstAnswering(LatencyTarget.all.filter { $0 != target }) {
                    used = alt
                    round = LatencyProbe.round(to: alt)
                }
            }
            let stats = LatencyProbe.stats(times: round.times, probes: LatencyProbe.probesPerRound)

            DispatchQueue.main.async { [weak self] in
                guard let s = self, s.latencySession == session else { return }
                s.latencyRoundRunning = false
                if used != s.latencyTarget { s.latencyTarget = used }
                s.latencyMs   = stats.avg
                s.jitterMs    = stats.jitter
                s.packetLoss  = stats.loss
                if stats.avg > 0 {
                    s.latencyHistory.append(stats.avg)
                    if s.latencyHistory.count > 60 { s.latencyHistory.removeFirst() }
                }
                // Always record loss (0% is valid data)
                s.packetLossHistory.append(stats.loss)
                if s.packetLossHistory.count > 60 { s.packetLossHistory.removeFirst() }
                s.sampleTCPRetransmits()
                s.updateQuality()
                // Until enough packets are sent the retransmit rate isn't
                // checked; leaving it out keeps its count where it was
                s.evaluateAlerts(BandwidthMonitor.latencyRoundMetrics.filter {
                    $0 != .retransmitRate || s.retransmitMeasured
                })
            }
        }
    }

    // MARK: TCP retransmit rate via sysctl (no netstat, no process spawning)

    // sysctl net.inet.tcp.stats returns a tcpstat struct with cumulative counters.
    // We snapshot at session start and compute the delta rate each cycle.
    static func readTCPStats() -> (retransmits: UInt32, sent: UInt32) {
        var name: [Int32] = [CTL_NET, AF_INET, IPPROTO_TCP, TCPCTL_STATS]
        var size = MemoryLayout<tcpstat>.size
        var stats = tcpstat()
        guard sysctl(&name, 4, &stats, &size, nil, 0) == 0 else { return (0, 0) }
        return (stats.tcps_sndrexmitpack, stats.tcps_sndtotal)
    }

    private func sampleTCPRetransmits() {
        let (rt, sent) = Self.readTCPStats()
        let sessionRt   = rt   >= baseRetransmits ? rt   - baseRetransmits : 0
        let sessionSent = sent >= baseTCPSent     ? sent - baseTCPSent     : 0
        let rate = Self.retransmitRate(retransmits: sessionRt, sent: sessionSent)
        // Set right away (this runs on the main thread) so the alert check
        // that follows a latency round sees this round's rate
        tcpRetransmits = sessionRt
        retransmitMeasured = rate != nil
        retransmitRate = rate ?? 0
    }

    /// Below this many packets sent this session there's no rate: in the
    /// first seconds one retransmit out of a few dozen packets read as
    /// several percent and set off the 2% alert.
    static let minimumSentForRetransmitRate: UInt32 = 1_000

    /// Percent of sent packets that were retransmits, or nil when too few
    /// have been sent to tell.
    static func retransmitRate(retransmits: UInt32, sent: UInt32) -> Double? {
        guard sent >= minimumSentForRetransmitRate else { return nil }
        return Swift.min(Double(retransmits) / Double(sent) * 100.0, 100.0)
    }

    // MARK: DNS latency: time for the Mac's DNS server to answer

    private func measureDNS() {
        // Main thread (the timer runs on the main run loop)
        guard !dnsRunning else { return }
        dnsRunning = true
        let session = latencySession
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let reading = DNSLatencyProbe.measure(resolvers: DNSInfo.systemResolvers(),
                                                  ask: DNSLatencyProbe.ask,
                                                  system: DNSLatencyProbe.systemLookup)
            DispatchQueue.main.async { [weak self] in
                guard let s = self, s.isRunning, s.latencySession == session else { return }
                s.dnsRunning = false
                switch reading {
                case .answered(let ms, let server):
                    s.dnsLatencyMs = ms; s.dnsFailed = false; s.dnsServer = server
                    s.evaluateAlerts(BandwidthMonitor.dnsMetrics)
                case .failed(let server):
                    // Not checked against the DNS limit: there's no time to compare
                    s.dnsLatencyMs = 0; s.dnsFailed = true; s.dnsServer = server
                }
            }
        }
    }

    // MARK: ISP info via ipinfo.io

    private func fetchISPInfo() {
        Task.detached {
            guard let url = URL(string: "https://ipinfo.io/json") else { return }
            var req = URLRequest(url: url)
            req.timeoutInterval = 8
            guard let (data, _) = try? await URLSession.shared.data(for: req),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            let ip   = json["ip"]   as? String ?? "—"
            let org  = json["org"]  as? String ?? "—"   // e.g. "AS7922 Comcast Cable"
            let city = json["city"] as? String ?? ""
            let region = json["region"] as? String ?? ""

            // Split ASN and org name: "AS7922 Comcast Cable" → ASN = "AS7922", name = "Comcast Cable"
            let parts = org.split(separator: " ", maxSplits: 1).map(String.init)
            let asn  = parts.first ?? "—"
            let isp  = parts.count > 1 ? parts[1] : org
            let loc  = [city, region].filter { !$0.isEmpty }.joined(separator: ", ")

            await MainActor.run { [weak self] in
                self?.externalIP = ip
                self?.ispName    = isp.isEmpty ? "—" : isp
                self?.asnInfo    = asn == "—" ? "—" : "\(asn) · \(loc)"
            }
        }
    }

    // MARK: Quality score (updated to include retransmit rate)

    private func updateQuality() {
        var score = 100

        if latencyMs > 300 { score -= 40 }
        else if latencyMs > 150 { score -= 25 }
        else if latencyMs > 80  { score -= 10 }

        if jitterMs > 50  { score -= 20 }
        else if jitterMs > 20 { score -= 10 }
        else if jitterMs > 10 { score -= 5  }

        if packetLoss > 10 { score -= 30 }
        else if packetLoss > 5  { score -= 20 }
        else if packetLoss > 1  { score -= 10 }

        // TCP retransmit penalty — even 2% retransmits indicates congestion
        if retransmitRate > 10 { score -= 25 }
        else if retransmitRate > 5  { score -= 15 }
        else if retransmitRate > 2  { score -= 8  }

        score = Swift.max(0, Swift.min(100, score))
        qualityScore = score
        qualityLabel = score >= 90 ? "Excellent"
                     : score >= 70 ? "Good"
                     : score >= 50 ? "Fair"
                     : score >= 25 ? "Poor"
                     : "Critical"
    }

    // MARK: Alerts

    /// Metrics that get a new reading after each latency round (every 3 s).
    static let latencyRoundMetrics: [AlertMetric] = [.latencyMs, .jitterMs, .packetLoss, .retransmitRate]
    /// Metrics that get a new reading after each DNS lookup (every 10 s).
    static let dnsMetrics: [AlertMetric] = [.dnsLatencyMs]

    /// Hands the alert manager only the metrics just measured, so each
    /// reading counts once toward "N samples in a row". Checking every
    /// metric on the 1 s bandwidth tick counted one latency reading 3 times.
    private func evaluateAlerts(_ metrics: [AlertMetric]) {
        let snapshot = Self.alertSnapshot(metrics, latencyMs: latencyMs, jitterMs: jitterMs,
                                          packetLoss: packetLoss, retransmitRate: retransmitRate,
                                          dnsLatencyMs: dnsLatencyMs)
        Task { @MainActor in AlertManager.shared.evaluate(snapshot) }
    }

    static func alertSnapshot(_ metrics: [AlertMetric], latencyMs: Double, jitterMs: Double,
                              packetLoss: Double, retransmitRate: Double,
                              dnsLatencyMs: Double) -> [AlertMetric: Double] {
        var snapshot: [AlertMetric: Double] = [:]
        for m in metrics {
            switch m {
            case .latencyMs:      snapshot[m] = latencyMs
            case .jitterMs:       snapshot[m] = jitterMs
            case .packetLoss:     snapshot[m] = packetLoss
            case .retransmitRate: snapshot[m] = retransmitRate
            case .dnsLatencyMs:   snapshot[m] = dnsLatencyMs
            }
        }
        return snapshot
    }

    // MARK: Interface bytes (64-bit counters)

    /// nil when the selected interface doesn't exist.
    private func getBytes() -> (rx: UInt64, tx: UInt64)? {
        InterfaceCounters.bytes(selectedInterface)
    }

    /// The interface the monitor starts on: the one carrying the default
    /// route when the picker lists it, else en0, else the first listed.
    static func initialInterface(defaultRoute: String?, available: [String]) -> String {
        if let d = defaultRoute, available.contains(d) { return d }
        if available.contains("en0") || available.isEmpty { return "en0" }
        return available[0]
    }

    /// What the interface picker lists: `available`, plus the selected
    /// interface when it has gone away, so the picker still shows it.
    static func pickerInterfaces(available: [String], selected: String) -> [String] {
        available.contains(selected) ? available : available + [selected]
    }

    static func availableInterfaces() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return ["en0"] }
        defer { freeifaddrs(ifaddr) }
        var seen = Set<String>(); var result: [String] = []
        var ptr = ifaddr
        while let ifa = ptr {
            let name = String(cString: ifa.pointee.ifa_name)
            if let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_LINK),
               !seen.contains(name),
               !name.hasPrefix("lo"), !name.hasPrefix("utun"),
               !name.hasPrefix("gif"), !name.hasPrefix("stf") {
                seen.insert(name); result.append(name)
            }
            ptr = ifa.pointee.ifa_next
        }
        return result.isEmpty ? ["en0"] : result
    }
}

// MARK: - Interface list

/// Keeps the interface picker's list current. It was read once when the
/// tab opened, so an adapter or VPN connected later didn't appear.
final class InterfaceListWatcher: ObservableObject {
    @Published private(set) var names: [String] = BandwidthMonitor.availableInterfaces()
    private var pathMonitor: NWPathMonitor?

    /// Re-reads the list now and whenever the network changes.
    func start() {
        reload()
        guard pathMonitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.reload() }
        }
        m.start(queue: .global(qos: .utility))
        pathMonitor = m
    }

    func stop() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    func reload() {
        let now = BandwidthMonitor.availableInterfaces()
        if now != names { names = now }
    }

    deinit { pathMonitor?.cancel() }
}

// MARK: - View

struct BandwidthMonitorView: View {
    @StateObject private var monitor = BandwidthMonitor()
    @StateObject private var interfaceList = InterfaceListWatcher()

    // v1.2.3: historical view from SQLite-backed BandwidthHistoryStore.
    @State private var range: HistoryRange = .live
    @State private var historySamples: [BandwidthSample] = []
    @State private var historyRowCount: Int = 0
    @State private var isLoadingHistory: Bool = false
    /// Bumped by each history reload; only the latest one's result is shown.
    @State private var historyRequest = 0
    /// Why history isn't being saved, or nil when it is.
    @State private var historyWriteProblem: String?
    @State private var confirmClearAll = false
    @ObservedObject private var alerts = AlertManager.shared

    private let green  = NS.green
    private let blue   = NS.blue
    private let amber  = Color(red: 1.0,   green: 0.584, blue: 0.0)
    private let purple = Color(red: 0.686, green: 0.322, blue: 1.0)

    /// Samples actually rendered. For .live we use the in-memory rolling
    /// buffer; for any other range we use what we fetched from SQLite.
    private var displayedSamples: [BandwidthSample] {
        range == .live ? monitor.samples : historySamples
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            alertsBar
            Divider()
            rangeBar
            Divider()
            content
        }
        .tabNavigationTitle(.bandwidth)
        .onAppear {
            refreshRowCount()
            interfaceList.start()
            BandwidthHistoryStore.shared.currentWriteProblem { historyWriteProblem = $0 }
        }
        .onDisappear { monitor.stop(); interfaceList.stop() }
        .onReceive(NotificationCenter.default.publisher(for: BandwidthHistoryStore.writeProblemChanged)) {
            historyWriteProblem = $0.object as? String
        }
        .onChange(of: range) { reloadHistory() }
        .onChange(of: monitor.selectedInterface) { if range != .live { reloadHistory() } }
        .confirmationDialog("Clear all bandwidth history?", isPresented: $confirmClearAll) {
            Button("Clear History", role: .destructive) {
                BandwidthHistoryStore.shared.clearAll()
                historySamples = []
                historyRowCount = 0
            }
        } message: {
            Text("This deletes the saved bandwidth history for every interface. It can't be undone.")
        }
    }

    @ViewBuilder
    private var content: some View {
        if range == .live && monitor.samples.isEmpty {
            EmptyStateView(title: "No Data", systemImage: "chart.bar",
                           description: "Press Start to begin monitoring bandwidth, or pick a historical range above (\(historyRowCount) samples in store).")
        } else if range != .live && historySamples.isEmpty {
            EmptyStateView(title: isLoadingHistory ? "Loading…" : "No History",
                           systemImage: "clock.arrow.circlepath",
                           description: isLoadingHistory
                             ? "Fetching samples from SQLite…"
                             : "No samples in this range for \(monitor.selectedInterface). Start the monitor and let it run, or pick a wider range.")
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    // The stats, quality, latency and loss sections read the
                    // running monitor, so in a history range they'd show live
                    // or stale values beside saved charts. Only Live has them.
                    if range.isLive {
                        statsRow
                        Divider()
                        qualityRow
                    } else {
                        historyNote
                    }
                    Divider()
                    bandwidthChart(samples: displayedSamples, valueKey: \.rxBps,
                                   color: green, label: "Download (RX)")
                    Divider()
                    bandwidthChart(samples: displayedSamples, valueKey: \.txBps,
                                   color: blue, label: "Upload (TX)")
                    if range.isLive {
                        Divider()
                        latencySection
                        Divider()
                        packetLossSection
                    }
                }
            }
        }
    }

    // MARK: Time-range bar

    private var rangeBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 11))
                .foregroundStyle(NS.text3)
            Text("Range")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(NS.text3)
            Picker("", selection: $range) {
                ForEach(HistoryRange.allCases) { r in
                    Text(r.rawValue).tag(r)
                }
            }
            .pickerStyle(.segmented)
            .fixedSize()

            if range != .live, !historySamples.isEmpty {
                Text("\(historySamples.count) bucket\(historySamples.count == 1 ? "" : "s")")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(NS.text3)
            }

            Spacer()

            if let problem = historyWriteProblem {
                Label("History isn't being saved: \(problem).", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(NS.amber)
                    .lineLimit(1)
                    .help("SNAP couldn't save the latest bandwidth readings: \(problem). It keeps trying while the monitor runs.")
            } else {
                Text("\(historyRowCount) total samples in store")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(NS.text3)
            }

            Menu {
                Button("Refresh", action: reloadHistory)
                Button("Clear all history…", role: .destructive) { confirmClearAll = true }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(NS.bg1)
    }

    private func reloadHistory() {
        let iface = monitor.selectedInterface
        let r = range
        historyRequest += 1
        let request = historyRequest
        guard r != .live else { historySamples = []; isLoadingHistory = false; return }
        isLoadingHistory = true
        Task.detached(priority: .utility) {
            let raw = BandwidthHistoryStore.shared.samples(iface: iface, range: r)
            let mapped = raw.map { h in
                BandwidthSample(time: h.ts, rxBps: h.rxBps, txBps: h.txBps, interface: h.iface)
            }
            await MainActor.run {
                // A slower, older reload (a 7 d query) must not replace a newer one
                guard self.historyRequest == request else { return }
                self.historySamples = mapped
                self.isLoadingHistory = false
                self.refreshRowCount()
            }
        }
    }

    /// The count is a full scan of the table, so it runs off the main thread.
    private func refreshRowCount() {
        BandwidthHistoryStore.shared.rowCount { historyRowCount = $0 }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 12) {
            Image(systemName: "chart.bar").foregroundStyle(.blue)
            Picker("Interface", selection: $monitor.selectedInterface) {
                ForEach(BandwidthMonitor.pickerInterfaces(available: interfaceList.names,
                                                          selected: monitor.selectedInterface),
                        id: \.self) { i in Text(i).tag(i) }
            }
            .fixedSize()
            .disabled(!monitor.canChooseInterface)
            .help(monitor.canChooseInterface ? "" : BandwidthMonitor.interfaceLockedHelp)
            if monitor.isRunning {
                Text(sessionString).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Spacer()
            if monitor.isRunning {
                Button("Stop") { monitor.stop() }.buttonStyle(.bordered).tint(.red)
                Circle().fill(.green).frame(width: 8).opacity(0.8)
                Text("Live").font(.caption).foregroundStyle(.green)
            } else {
                Button("Start") { interfaceList.reload(); monitor.start() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(NS.bg0)
    }

    // MARK: Alerts

    /// Alert limits live in Settings > Alerts (they were a panel here before 1.6.0).
    private var alertsBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "bell.fill").foregroundStyle(NS.amber)
            Text("Alerts").font(.system(size: 12, weight: .semibold)).foregroundStyle(NS.text1)
            Text(alertsSummary)
                .font(.system(size: 11))
                .foregroundStyle(NS.text3)
            Spacer()
            OpenSettingsButton(title: "Alert Settings…", pane: .alerts)
                .controlSize(.small)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(NS.bg1)
    }

    private var alertsSummary: String {
        guard alerts.notificationsEnabled else { return "Off" }
        let n = alerts.thresholds.filter(\.enabled).count
        return "On, \(n) \(n == 1 ? "limit" : "limits")"
    }

    private var sessionString: String {
        let s = monitor.sessionSeconds
        if s < 60 { return String(format: "%ds", s) }
        if s < 3600 { return String(format: "%dm %ds", s/60, s%60) }
        return String(format: "%dh %dm", s/3600, (s%3600)/60)
    }

    // MARK: Stats row

    private var statsRow: some View {
        HStack(spacing: 0) {
            statCell("CURRENT RX", formatBps(monitor.currentRx), color: green)
            statDivider()
            statCell("CURRENT TX", formatBps(monitor.currentTx), color: blue)
            statDivider()
            statCell("PEAK RX",    formatBps(monitor.peakRx),    color: green.opacity(0.7))
            statDivider()
            statCell("PEAK TX",    formatBps(monitor.peakTx),    color: blue.opacity(0.7))
            statDivider()
            statCell("TOTAL RX",   formatBytes(monitor.totalRx), color: .teal)
            statDivider()
            statCell("TOTAL TX",   formatBytes(monitor.totalTx), color: .cyan)
        }
        .padding(.vertical, 10)
        .background(NS.bg3)
    }

    // MARK: History note

    private var historyNote: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(NS.blue)
            Text("Saved history shows download and upload. Current speed, totals, latency, packet loss and connection quality are live readings, so they're in the Live range.")
                .font(.caption).foregroundStyle(NS.text2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(NS.bg3)
    }

    // MARK: Quality row

    private var qualityRow: some View {
        VStack(spacing: 0) {
            // Row 1: latency, jitter, packet loss, retransmit rate
            HStack(spacing: 0) {
                statCell("LATENCY",
                         monitor.latencyMs > 0 ? String(format: "%.1f ms", monitor.latencyMs) : "—",
                         color: latencyColor)
                statDivider()
                statCell("JITTER",
                         monitor.jitterMs > 0 ? String(format: "%.1f ms", monitor.jitterMs) : "—",
                         color: jitterColor)
                statDivider()
                statCell("PACKET LOSS",
                         String(format: "%.0f%%", monitor.packetLoss),
                         color: lossColor)
                statDivider()
                statCell("TCP RETX",
                         !monitor.retransmitMeasured && monitor.isRunning ? "Measuring…"
                             : monitor.retransmitRate > 0
                             ? String(format: "%.1f%%", monitor.retransmitRate)
                             : "0%",
                         color: retxColor)
                .help("Share of packets this Mac sent this session that had to be sent again. Shown once 1,000 packets have been sent.")
                statDivider()
                statCell("DNS LATENCY",
                         monitor.dnsFailed ? "Failed"
                             : monitor.dnsLatencyMs > 0
                             ? String(format: "%.0f ms", monitor.dnsLatencyMs)
                             : "—",
                         color: dnsColor)
                .help(dnsHelp)
            }
            .padding(.vertical, 8)

            Divider().background(NS.text1.opacity(0.05))

            // Row 2: quality score + ISP info
            HStack(spacing: 0) {
                // Quality score
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("CONNECTION QUALITY")
                            .font(.system(size: 8)).foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Text(monitor.qualityLabel)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(qualityColor)
                            Text("\(monitor.qualityScore)/100")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(qualityColor.opacity(0.6))
                        }
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2).fill(NS.text1.opacity(0.08))
                            RoundedRectangle(cornerRadius: 2).fill(qualityColor)
                                .frame(width: geo.size.width * CGFloat(monitor.qualityScore) / 100)
                                .animation(.easeInOut(duration: 0.5), value: monitor.qualityScore)
                        }
                    }
                    .frame(width: 70, height: 4)
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, alignment: .leading)

                statDivider()

                // ISP info
                VStack(alignment: .leading, spacing: 2) {
                    Text("ISP / CARRIER")
                        .font(.system(size: 8)).foregroundStyle(.secondary)
                    Text(monitor.ispName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(monitor.asnInfo)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, alignment: .leading)

                statDivider()

                // External IP
                VStack(alignment: .leading, spacing: 2) {
                    Text("EXTERNAL IP")
                        .font(.system(size: 8)).foregroundStyle(.secondary)
                    Text(monitor.externalIP)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 8)
        }
        .background(NS.bg2)
    }

    // MARK: Latency section

    private var latencyState: MonitorReadingState {
        .decide(isRunning: monitor.isRunning, readings: monitor.latencyHistory.count,
                lastRoundLost: monitor.packetLossHistory.last == 100)
    }

    private var latencyNow: String {
        if monitor.latencyMs > 0 { return String(format: "%.1f ms now", monitor.latencyMs) }
        if !monitor.isRunning { return "Not running" }
        return monitor.packetLossHistory.last == 100 ? "No reply" : "Measuring…"
    }

    private var latencySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2).fill(amber)
                    .frame(width: 16, height: 3)
                Text("Latency (ms)")
                    .font(.caption.bold()).foregroundStyle(.secondary)
                Spacer()
                Text(latencyNow)
                    .font(.caption.bold().monospaced()).foregroundStyle(latencyColor)
                Text("· sampled every 3s").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 4)

            switch latencyState {
            case .measuring:
                measuringPlaceholder("Measuring latency to \(monitor.latencyTarget.host)…")
            case .unreachable:
                readingMessage("Can't reach 1.1.1.1 or 8.8.8.8 to measure latency. You may be offline, or a firewall or VPN may be blocking them. The bandwidth figures above are still accurate.")
            case .idle:
                readingMessage("Latency is measured every 3 seconds while the monitor runs. Click Start to measure it.")
            case .chart:
                Chart {
                    ForEach(Array(monitor.latencyHistory.enumerated()), id: \.offset) { i, v in
                        let segColor = Self.latencyPointColor(v)

                        AreaMark(x: .value("Sample", i), y: .value("ms", v))
                            .foregroundStyle(amber.opacity(0.1))
                            .interpolationMethod(.catmullRom)

                        // One line through every reading. Splitting it into
                        // good/fair/poor series joined only same-colour
                        // points, so lines jumped over the others.
                        LineMark(x: .value("Sample", i), y: .value("ms", v))
                            .foregroundStyle(amber)
                            .interpolationMethod(.catmullRom)
                            .lineStyle(StrokeStyle(lineWidth: 2))

                        // Each reading's dot shows its good/fair/poor colour
                        PointMark(x: .value("Sample", i), y: .value("ms", v))
                            .foregroundStyle(segColor)
                            .symbolSize(20)
                    }
                }
                .chartYAxisLabel { Text("ms").foregroundStyle(ChartAxis.text) }
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [4,4]))
                            .foregroundStyle(Color.secondary.opacity(0.3))
                        AxisTick()
                        AxisValueLabel {
                            if let v = value.as(Double.self) {
                                Text(String(format: "%.0f", v)).font(.caption2).foregroundStyle(ChartAxis.text)
                            }
                        }
                    }
                }
                .frame(height: 140)
                .padding(.horizontal, 12).padding(.bottom, 12)

                // Latency legend
                HStack(spacing: 16) {
                    legendPill(color: .green,  label: "Good (<80ms)")
                    legendPill(color: .yellow, label: "Fair (80–150ms)")
                    legendPill(color: .red,    label: "Poor (>150ms)")
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
    }

    static func latencyPointColor(_ ms: Double) -> Color {
        ms > 150 ? .red : ms > 80 ? .yellow : .green
    }

    private func measuringPlaceholder(_ text: String) -> some View {
        HStack {
            ProgressView().scaleEffect(0.7)
            Text(text)
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(height: 60)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 12)
    }

    /// In place of a chart that has nothing to show, and no spinner, since
    /// nothing is on the way.
    private func readingMessage(_ text: String) -> some View {
        Text(text)
            .font(.caption).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: 60)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16).padding(.bottom, 12)
    }

    // MARK: Packet loss section

    private var packetLossSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2).fill(Color.red.opacity(0.8))
                    .frame(width: 16, height: 3)
                Text("Packet Loss (%)")
                    .font(.caption.bold()).foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.0f%% now", monitor.packetLoss))
                    .font(.caption.bold().monospaced()).foregroundStyle(lossColor)
                Text("· sampled every 3s").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 4)

            switch MonitorReadingState.decide(isRunning: monitor.isRunning,
                                              readings: monitor.packetLossHistory.count,
                                              lastRoundLost: false) {
            case .measuring, .unreachable:
                measuringPlaceholder("Measuring packet loss…")
            case .idle:
                readingMessage("Packet loss is measured every 3 seconds while the monitor runs. Click Start to measure it.")
            case .chart:
                Chart {
                    // Reference lines — labels on y-axis, no trailing annotations
                    RuleMark(y: .value("Threshold", 1.0))
                        .foregroundStyle(Color.orange.opacity(0.4))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    RuleMark(y: .value("Threshold", 5.0))
                        .foregroundStyle(Color.red.opacity(0.4))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))

                    ForEach(Array(monitor.packetLossHistory.enumerated()), id: \.offset) { i, v in
                        AreaMark(x: .value("Sample", i), y: .value("%", v))
                            .foregroundStyle(
                                v > 5 ? Color.red.opacity(0.2)
                                      : v > 1 ? Color.orange.opacity(0.15)
                                              : Color.green.opacity(0.08)
                            )
                            .interpolationMethod(.stepEnd)

                        LineMark(x: .value("Sample", i), y: .value("%", v))
                            .foregroundStyle(
                                v > 5 ? Color.red
                                      : v > 1 ? Color.orange
                                              : Color.green.opacity(0.6)
                            )
                            .interpolationMethod(.stepEnd)
                            .lineStyle(StrokeStyle(lineWidth: 2))

                        if v > 0 {
                            PointMark(x: .value("Sample", i), y: .value("%", v))
                                .foregroundStyle(v > 5 ? Color.red : Color.orange)
                                .symbolSize(30)
                        }
                    }
                }
                .chartYAxisLabel { Text("%").foregroundStyle(ChartAxis.text) }
                .chartXAxis(.hidden)
                .chartYScale(domain: 0...(Swift.max(10, (monitor.packetLossHistory.max() ?? 0) * 1.3)))
                .chartPlotStyle { plot in plot.padding(.trailing, 0) }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [4, 4]))
                            .foregroundStyle(Color.secondary.opacity(0.3))
                        AxisTick()
                        AxisValueLabel {
                            if let v = value.as(Double.self) {
                                Text(String(format: "%.0f%%", v)).font(.caption2).foregroundStyle(ChartAxis.text)
                            }
                        }
                    }
                }
                .frame(height: 130)
                .padding(.horizontal, 12).padding(.bottom, 8)

                HStack(spacing: 16) {
                    legendPill(color: .green,  label: "No loss (0%)")
                    legendPill(color: .orange, label: "Degraded (1–5%)")
                    legendPill(color: .red,    label: "Critical (>5%)")
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
    }

    // MARK: Reusable chart

    @ViewBuilder
    private func bandwidthChart(samples: [BandwidthSample],
                                 valueKey: KeyPath<BandwidthSample, Double>,
                                 color: Color, label: String) -> some View {
        let values = samples.map { $0[keyPath: valueKey] }
        let peakBps = values.max() ?? 1
        let axis = BandwidthTimeAxis.forSamples(samples)
        let (divisor, unit): (Double, String) = {
            if peakBps >= 1_000_000_000 { return (1_000_000_000, "GB/s") }
            if peakBps >= 1_000_000     { return (1_000_000,     "MB/s") }
            if peakBps >= 1_000         { return (1_000,         "KB/s") }
            return (1, "B/s")
        }()
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 16, height: 3)
                Text(label).font(.caption.bold()).foregroundStyle(.secondary)
                Spacer()
                Text(formatBps(values.last ?? 0))
                    .font(.caption.bold().monospaced()).foregroundStyle(color)
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 4)
            Chart {
                ForEach(samples) { s in
                    LineMark(x: .value("Time", s.time),
                             y: .value(label, s[keyPath: valueKey] / divisor))
                        .foregroundStyle(color).interpolationMethod(.catmullRom)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
                ForEach(samples) { s in
                    AreaMark(x: .value("Time", s.time),
                             y: .value(label, s[keyPath: valueKey] / divisor))
                        .foregroundStyle(color.opacity(0.1)).interpolationMethod(.catmullRom)
                }
            }
            .chartYAxisLabel { Text(unit).foregroundStyle(ChartAxis.text) }
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [4,4]))
                        .foregroundStyle(Color.secondary.opacity(0.3))
                    AxisTick()
                    AxisValueLabel {
                        if let v = value.as(Double.self) {
                            Text(String(format: v >= 100 ? "%.0f" : "%.1f", v)).font(.caption2).foregroundStyle(ChartAxis.text)
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: axis.component, count: axis.count)) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [4,4]))
                        .foregroundStyle(Color.secondary.opacity(0.3))
                    AxisTick()
                    AxisValueLabel(format: axis.format).foregroundStyle(ChartAxis.text)
                }
            }
            .frame(height: 160)
            .padding(.horizontal, 12).padding(.bottom, 12)
        }
    }

    // MARK: Sub-views

    private func statCell(_ label: String, _ value: String, color: Color) -> some View {
        VStack(spacing: 3) {
            Text(label).font(.system(size: 8)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
    }

    private func statDivider() -> some View {
        Rectangle().fill(NS.text1.opacity(0.06)).frame(width: 0.5)
    }

    private func legendPill(color: Color, label: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }

    // MARK: Colour helpers

    private var latencyColor: Color {
        guard monitor.latencyMs > 0 else { return .secondary }
        if monitor.latencyMs > 150 { return .red }
        if monitor.latencyMs > 80  { return .yellow }
        return green
    }
    private var jitterColor: Color {
        if monitor.jitterMs > 50  { return .red }
        if monitor.jitterMs > 20  { return .orange }
        if monitor.jitterMs > 0   { return green }
        return .secondary
    }
    private var lossColor: Color {
        if monitor.packetLoss > 5  { return .red }
        if monitor.packetLoss > 1  { return .orange }
        return green
    }
    private var retxColor: Color {
        guard monitor.retransmitMeasured else { return .secondary }
        if monitor.retransmitRate > 10 { return .red }
        if monitor.retransmitRate > 2  { return .orange }
        return green
    }
    private var dnsHelp: String {
        let what = monitor.dnsServer.map { "your DNS server (\($0))" } ?? "macOS"
        let fail = monitor.dnsFailed ? " The last lookup got no answer or an error." : ""
        return "How long \(what) takes to look up \(DNSLatencyProbe.name), checked every 10 seconds.\(fail)"
    }
    private var dnsColor: Color {
        if monitor.dnsFailed { return .red }
        guard monitor.dnsLatencyMs > 0 else { return .secondary }
        if monitor.dnsLatencyMs > 200 { return .red }
        if monitor.dnsLatencyMs > 80  { return .orange }
        return green
    }
    private var qualityColor: Color {
        if monitor.qualityScore >= 90 { return green }
        if monitor.qualityScore >= 70 { return .yellow }
        if monitor.qualityScore >= 50 { return .orange }
        return .red
    }

    // MARK: Formatters

    func formatBps(_ bps: Double) -> String {
        if bps < 1_000        { return String(format: "%.0f B/s",  bps) }
        if bps < 1_000_000    { return String(format: "%.1f KB/s", bps/1_000) }
        return                         String(format: "%.2f MB/s", bps/1_000_000)
    }
    func formatBytes(_ b: Double) -> String {
        if b < 1_000          { return String(format: "%.0f B",    b) }
        if b < 1_000_000      { return String(format: "%.1f KB",   b/1_000) }
        if b < 1_000_000_000  { return String(format: "%.2f MB",   b/1_000_000) }
        return                         String(format: "%.2f GB",   b/1_000_000_000)
    }
}
