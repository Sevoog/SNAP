// DNSBenchmarkView.swift
// SNAP — DNS Resolver Benchmark
// Created by Sevag Bardakjian
// Copyright © 2025 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Races a configurable set of public resolvers across N queries to a basket
// of domains. Reports per-resolver mean / median / p95 / failure rate so you
// can pick the fastest resolver from your network's vantage point.

import SwiftUI

struct DNSBenchmarkView: View {
    @State private var samplesPerResolver: Int = 8
    @State private var domainBasket: String = "google.com\napple.com\ncloudflare.com\nwikipedia.org\namazon.com"
    @State private var includeSystem = true
    @State private var rows: [BenchmarkRow] = []
    @State private var progress: Double = 0
    @State private var isRunning = false
    @State private var error = ""
    @State private var runTask: Task<Void, Never>?
    /// New for every run, so an earlier run's late results are dropped
    @State private var runID = UUID()

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if !error.isEmpty { errorBar }
            Divider()
            HSplitView {
                // Both minimums must fit the 650 pt tool area (the table scrolls sideways)
                resultTable.frame(minWidth: 400)
                configPane.frame(minWidth: 220, idealWidth: 260)
            }
        }
        .tabNavigationTitle(.dnsBenchmark)
        // Closing the main window stops the run, as it does for Ping
        .onDisappear { stop() }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Image(systemName: "stopwatch").foregroundStyle(.purple)
            Text("Resolver Benchmark")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(NS.text1)
                .fixedSize()
            if isRunning {
                // Up to 160 pt; the bar is what shrinks on narrow windows
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .frame(minWidth: 60, maxWidth: 160)
                    .layoutPriority(1)
            }
            Spacer()
            if !rows.isEmpty {
                ToolActionBar("DNS Benchmark",
                              text: { exportText() },
                              csv:  { exportCSV() },
                              json: { exportJSON() })
                    .fixedSize()
            }
            if isRunning {
                Button("Stop") { stop() }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .fixedSize()
            } else {
                Button("Run Benchmark") { run() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(NS.bg0)
    }

    private var errorBar: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            Text(error).foregroundStyle(.red).font(.caption)
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(Color.red.opacity(0.05))
    }

    private var resultTable: some View {
        Group {
            if rows.isEmpty && !isRunning {
                EmptyStateView(title: "DNS Benchmark",
                               systemImage: "stopwatch",
                               description: "Race \(PublicResolvers.all.count) public resolvers, plus your Mac's own if included, against a basket of domains. Adjust the sample count and domain list on the right, then press Run Benchmark.")
            } else {
                Table(rows.sorted { sortRows($0, $1) }) {
                    TableColumn("Rank") { r in
                        Text("\(rankOf(r))")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(rankColor(rankOf(r)))
                    }.width(40)
                    TableColumn("Resolver") { r in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(r.name).font(.system(size: 12, weight: .medium))
                            Text(r.ip).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        }
                    }.width(min: 170, ideal: 200)
                    TableColumn("Mean") { r in
                        Text(r.meanMs.map { String(format: "%.1f ms", $0) } ?? "—")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(latencyColor(r.meanMs))
                    }.width(80)
                    TableColumn("Median") { r in
                        Text(r.medianMs.map { String(format: "%.1f ms", $0) } ?? "—")
                            .font(.system(size: 11, design: .monospaced))
                    }.width(80)
                    TableColumn("p95") { r in
                        Text(r.p95Ms.map { String(format: "%.1f ms", $0) } ?? "—")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(NS.text3)
                    }.width(80)
                    TableColumn("Loss") { r in
                        // No results yet: "…" (still waiting), not a green "0%"
                        if let lossPct = Self.lossPercent(failures: r.failures, attempts: r.totalAttempts) {
                            Text("\(lossPct)%")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(lossPct == 0 ? NS.green : (lossPct < 20 ? NS.amber : NS.red))
                        } else {
                            Text("…")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(NS.text3)
                        }
                    }.width(60)
                    TableColumn("Samples") { r in
                        Text(r.totalAttempts == 0 ? "…" : "\(r.totalAttempts - r.failures)/\(r.totalAttempts)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }.width(80)
                }
            }
        }
    }

    private var configPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Configuration").font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("Queries per resolver")
                    .font(.system(size: 11))
                    .foregroundStyle(NS.text3)
                Stepper("\(samplesPerResolver)", value: $samplesPerResolver, in: 3...30)
                    .frame(maxWidth: 140)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Domain basket (one per line)")
                    .font(.system(size: 11))
                    .foregroundStyle(NS.text3)
                TextEditor(text: $domainBasket)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(minHeight: 120)
                    .background(NS.bg2)
                    .cornerRadius(4)
            }

            Toggle(isOn: $includeSystem) {
                Text("Include system resolver")
                    .font(.system(size: 11))
                    .foregroundStyle(NS.text2)
            }
            .toggleStyle(.checkbox)

            Text("Resolvers are queried via UDP/53. Each receives \(samplesPerResolver) queries × \(domains.count) domains = \(samplesPerResolver * domains.count) total.")
                .font(.system(size: 10))
                .foregroundStyle(NS.text3)

            Spacer()
        }
        .padding(16)
        .background(NS.bg1)
    }

    // MARK: Run

    private var domains: [String] {
        domainBasket.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func run() {
        let basket = domains
        guard !basket.isEmpty else { error = "Domain basket is empty"; return }
        error = ""

        let resolvers = Self.resolvers(includeSystem: includeSystem, system: DNSInfo.systemResolvers())
        if includeSystem && resolvers.count == PublicResolvers.all.count {
            error = "Your Mac has no IPv4 DNS server to test, so only the public resolvers are included."
        }
        rows = resolvers.map {
            BenchmarkRow(id: $0.id, name: $0.name, ip: $0.ip, samples: [], failures: 0, totalAttempts: 0)
        }
        isRunning = true
        progress = 0

        let perResolver = samplesPerResolver
        // The bar moves once per query, not once per finished resolver
        let step = 1.0 / Double(max(1, resolvers.count * perResolver * basket.count))
        let id = UUID()
        runID = id

        runTask = Task.detached {
            var missingByResolver: [Set<String>] = []
            await withTaskGroup(of: (BenchmarkRow, Set<String>).self) { group in
                for r in resolvers {
                    group.addTask {
                        var samples: [Double] = []
                        var failures = 0
                        var attempts = 0
                        var missing = Set<String>()
                        rounds: for _ in 0..<perResolver {
                            for d in basket {
                                // Stop: keep what this resolver measured so far
                                if Task.isCancelled { break rounds }
                                attempts += 1
                                switch await Self.timedQuery(server: r.ip, name: d) {
                                case .answered(let ms):
                                    samples.append(ms)
                                case .noSuchName(let ms):
                                    // The resolver answered, so it counts as
                                    // a timed reply, not a loss
                                    samples.append(ms)
                                    missing.insert(d)
                                case .failed:
                                    failures += 1
                                }
                                await MainActor.run {
                                    guard runID == id else { return }
                                    progress = min(1.0, progress + step)
                                }
                            }
                        }
                        return (BenchmarkRow(
                            id: r.id, name: r.name, ip: r.ip,
                            samples: samples,
                            failures: failures,
                            totalAttempts: attempts
                        ), missing)
                    }
                }
                for await (finalRow, missing) in group {
                    missingByResolver.append(missing)
                    await MainActor.run {
                        guard runID == id else { return }
                        if let i = rows.firstIndex(where: { $0.id == finalRow.id }) {
                            rows[i] = finalRow
                        }
                    }
                }
            }
            let missingNames = Self.missingNames(basket: basket, missingByResolver: missingByResolver)
            await MainActor.run {
                guard runID == id else { return }
                if let note = Self.missingNamesText(missingNames) {
                    error = error.isEmpty ? note : error + " " + note
                }
                isRunning = false
                progress = 1.0
                runTask = nil
            }
        }
    }

    /// Stops a run. Queries already sent finish within their 2 s timeout;
    /// each resolver's row keeps the results it had.
    private func stop() {
        guard isRunning else { return }
        runTask?.cancel()
        runTask = nil
        isRunning = false
    }

    /// Names in the basket that most resolvers said don't exist (NXDOMAIN),
    /// in basket order: almost always a typo in the domain list.
    nonisolated static func missingNames(basket: [String], missingByResolver: [Set<String>]) -> [String] {
        guard !missingByResolver.isEmpty else { return [] }
        return basket.filter { name in
            missingByResolver.filter { $0.contains(name) }.count * 2 > missingByResolver.count
        }
    }

    nonisolated static func missingNamesText(_ names: [String]) -> String? {
        switch names.count {
        case 0:  return nil
        case 1:  return "\(names[0]) doesn't exist. Check the spelling in the domain list."
        default: return "These names don't exist: \(names.joined(separator: ", ")). Check the spelling in the domain list."
        }
    }

    /// The resolvers to race: the public list, with this Mac's own resolvers
    /// first when "Include system resolver" is on. DNSWire only speaks IPv4,
    /// so IPv6 system resolvers are left out.
    static func resolvers(includeSystem: Bool, system: [String]) -> [DNSResolver] {
        guard includeSystem else { return PublicResolvers.all }
        let mine = system.filter(isIPv4).map {
            DNSResolver(id: "system-\($0)", ip: $0, name: "System resolver", region: "This Mac")
        }
        return mine + PublicResolvers.all
    }

    private static func isIPv4(_ s: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, s, &addr) == 1
    }

    enum QueryOutcome: Equatable {
        case answered(Double)
        /// NXDOMAIN: the resolver answered quickly that the name doesn't exist
        case noSuchName(Double)
        case failed
    }

    /// How one query went. `query` is swappable for tests.
    nonisolated static func outcome(server: String, name: String,
                                    query: (String, String) throws -> DNSResult = {
                                        try DNSWire.query(server: $0, name: $1, type: .a, timeout: 2.0)
                                    }) -> QueryOutcome {
        let t0 = Date()
        do {
            return .answered(try query(server, name).elapsedMs)
        } catch DNSWireError.rcode(3) {
            return .noSuchName(Date().timeIntervalSince(t0) * 1000)
        } catch {
            return .failed
        }
    }

    private static func timedQuery(server: String, name: String) async -> QueryOutcome {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: outcome(server: server, name: name))
            }
        }
    }

    // MARK: Sorting / Display

    private func sortRows(_ a: BenchmarkRow, _ b: BenchmarkRow) -> Bool {
        let aScore = Self.rankScore(samples: a.samples, failures: a.failures)
        let bScore = Self.rankScore(samples: b.samples, failures: b.failures)
        if aScore != bScore { return aScore < bScore }
        // Same score: fewer losses first
        return a.failures < b.failures
    }

    /// What the ranking sorts by: the median reply time plus the loss rate
    /// times the 2 s timeout, so each lost query costs its share of a full
    /// wait. One loss in 150 adds about 13 ms; losing 10% adds 200 ms. A
    /// resolver that lost every query ranks after all that answered, and
    /// one with no results yet ranks last.
    nonisolated static func rankScore(samples: [Double], failures: Int, timeoutMs: Double = 2000) -> Double {
        let attempts = samples.count + max(0, failures)
        guard attempts > 0 else { return .infinity }
        guard !samples.isEmpty else { return .greatestFiniteMagnitude }
        let sorted = samples.sorted()
        let n = sorted.count
        let median = n % 2 == 0 ? (sorted[n/2 - 1] + sorted[n/2]) / 2 : sorted[n/2]
        return median + Double(max(0, failures)) / Double(attempts) * timeoutMs
    }

    /// Whole-number loss percentage, or nil when nothing was sent yet.
    nonisolated static func lossPercent(failures: Int, attempts: Int) -> Int? {
        guard attempts > 0 else { return nil }
        return Int((Double(failures) / Double(attempts)) * 100)
    }

    private func rankOf(_ row: BenchmarkRow) -> Int {
        (rows.sorted { sortRows($0, $1) }.firstIndex { $0.id == row.id } ?? 0) + 1
    }

    private func rankColor(_ rank: Int) -> Color {
        switch rank {
        case 1: return NS.green
        case 2, 3: return NS.amber
        default: return NS.text3
        }
    }

    private func latencyColor(_ ms: Double?) -> Color {
        guard let ms = ms else { return NS.text3 }
        if ms < 25 { return NS.green }
        if ms < 80 { return NS.amber }
        return NS.red
    }

    // MARK: Export

    private func exportText() -> String {
        var out = "DNS Benchmark\n"
        out += String(repeating: "—", count: 60) + "\n"
        out += "Domains: \(domains.joined(separator: ", "))\n"
        out += "Samples/resolver: \(samplesPerResolver) × \(domains.count) = \(samplesPerResolver * domains.count)\n\n"
        for r in rows.sorted(by: sortRows) {
            let mean = r.meanMs.map { String(format: "%.1f", $0) } ?? "—"
            let med  = r.medianMs.map { String(format: "%.1f", $0) } ?? "—"
            let p95  = r.p95Ms.map { String(format: "%.1f", $0) } ?? "—"
            let loss = Self.lossPercent(failures: r.failures, attempts: r.totalAttempts).map { "\($0)%" } ?? "n/a"
            out += "\(r.name)  \(r.ip)\n"
            out += "    mean=\(mean)ms  median=\(med)ms  p95=\(p95)ms  loss=\(loss)\n"
        }
        return out
    }

    private func exportCSV() -> String {
        var out = "resolver_ip,resolver_name,mean_ms,median_ms,p95_ms,failures,attempts\n"
        for r in rows.sorted(by: sortRows) {
            let mean = r.meanMs.map { String(format: "%.2f", $0) } ?? ""
            let med  = r.medianMs.map { String(format: "%.2f", $0) } ?? ""
            let p95  = r.p95Ms.map { String(format: "%.2f", $0) } ?? ""
            out += "\(r.ip),\(r.name),\(mean),\(med),\(p95),\(r.failures),\(r.totalAttempts)\n"
        }
        return out
    }

    private func exportJSON() -> String {
        let arr: [[String: Any]] = rows.sorted(by: sortRows).map { r in
            [
                "resolver_ip": r.ip,
                "resolver_name": r.name,
                "mean_ms": r.meanMs as Any,
                "median_ms": r.medianMs as Any,
                "p95_ms": r.p95Ms as Any,
                "failures": r.failures,
                "attempts": r.totalAttempts
            ]
        }
        let payload: [String: Any] = [
            "tool": "DNS Benchmark",
            "domains": domains,
            "samples_per_resolver": samplesPerResolver,
            "exported_at": ISO8601DateFormatter().string(from: Date()),
            "results": arr
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: .prettyPrinted),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}

// MARK: - Row model

private struct BenchmarkRow: Identifiable {
    let id: String
    let name: String
    let ip: String
    let samples: [Double]
    let failures: Int
    let totalAttempts: Int

    var meanMs: Double? {
        guard !samples.isEmpty else { return nil }
        return samples.reduce(0, +) / Double(samples.count)
    }

    var medianMs: Double? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        let n = sorted.count
        return n % 2 == 0 ? (sorted[n/2 - 1] + sorted[n/2]) / 2 : sorted[n/2]
    }

    var p95Ms: Double? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        let idx = min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)
        return sorted[max(0, idx)]
    }
}
