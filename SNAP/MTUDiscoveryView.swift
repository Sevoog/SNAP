// MTUDiscoveryView.swift
// SNAP — Path MTU Discovery
// Created by Sevag Bardakjian
// Copyright © 2025 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Binary-searches the largest ICMP echo payload that traverses the path with
// the Don't-Fragment bit set. The path MTU is payload + 28 (IPv4 + ICMP
// headers). Useful for diagnosing VPN/tunnel issues and odd MSS clamping.

import SwiftUI

struct MTUDiscoveryView: View {
    @State private var host: String = "1.1.1.1"
    @State private var lowerBound: Int = 1200   // payload bytes (conservative starting low)
    @State private var upperBound: Int = 1472   // 1500 - 28
    @State private var steps: [MTUStep] = []
    @State private var isRunning = false
    @State private var bestPayload: Int? = nil
    @State private var error = ""
    @State private var runTask: Task<Void, Never>?
    // Identifies the current run, so a stopped run's last ping can't add a
    // step or a result to the next one
    @State private var runID = UUID()

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if !error.isEmpty { errorBar }
            Divider()
            HSplitView {
                // Minimums sum to under the narrowest tool area (650 pt)
                stepLog.frame(minWidth: 380)
                resultPanel.frame(minWidth: 260, idealWidth: 300)
            }
        }
        .tabNavigationTitle(.mtuDiscovery)
        // Runs when the window closes (tabs stay alive across switches), so
        // the search doesn't keep pinging with nothing left to stop it
        .onDisappear { stop() }
    }

    private var toolbar: some View {
        // One row when it fits; otherwise Discover and its tools wrap to a second row
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.left.and.right.square").foregroundStyle(.cyan)
                hostField.frame(width: 240)
                rangeFields
                Spacer()
                runControls
            }
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.left.and.right.square").foregroundStyle(.cyan)
                    hostField.frame(maxWidth: .infinity)
                    rangeFields
                }
                HStack(spacing: 12) {
                    Spacer()
                    runControls
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(NS.bg0)
    }

    private var hostField: some View {
        TextField("Host or IP", text: $host)
            .textFieldStyle(.roundedBorder)
            .onSubmit(submit)
    }

    private var rangeFields: some View {
        HStack(spacing: 4) {
            Text("Range").font(.caption).foregroundStyle(.secondary)
            TextField("", value: $lowerBound, format: .number)
                .textFieldStyle(.roundedBorder).frame(width: 60)
                .onSubmit(submit)
            Text("–").foregroundStyle(.secondary)
            TextField("", value: $upperBound, format: .number)
                .textFieldStyle(.roundedBorder).frame(width: 60)
                .onSubmit(submit)
        }
        .fixedSize()
    }

    // Copy/Export keep their slot while hidden, so the first step of a run
    // doesn't reflow the toolbar
    @ViewBuilder
    private var runControls: some View {
        ToolActionBar("MTU Discovery",
                      text: { exportText() })
            .opacity(steps.isEmpty ? 0 : 1)
            .disabled(steps.isEmpty)
            .accessibilityHidden(steps.isEmpty)
        if isRunning {
            Button("Stop") { stop() }
                .buttonStyle(.bordered).tint(.red)
                .fixedSize()
            ProgressView().controlSize(.small)
        } else {
            Button("Discover") { run() }
                .buttonStyle(.borderedProminent)
                .disabled(host.isEmpty)
                .keyboardShortcut(.return)
                .fixedSize()
        }
    }

    /// Return in a toolbar field: same conditions as the Discover button.
    private func submit() {
        if !isRunning && !host.isEmpty { run() }
    }

    private func stop() {
        runID = UUID()  // drop the stopped run's in-flight ping
        runTask?.cancel()
        runTask = nil
        isRunning = false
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

    private var stepLog: some View {
        Group {
            if steps.isEmpty && !isRunning {
                EmptyStateView(title: "Path MTU Discovery",
                               systemImage: "arrow.left.and.right.square",
                               description: "SNAP pings the host with the Don't-Fragment bit set and binary-searches for the largest payload that gets through. Useful for diagnosing VPN MTU issues.")
            } else {
                Table(steps) {
                    TableColumn("Step") { s in
                        Text("\(s.attempt)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }.width(50)
                    TableColumn("Payload") { s in
                        Text("\(s.payload) B")
                            .font(.system(size: 11, design: .monospaced))
                    }.width(90)
                    TableColumn("MTU") { s in
                        Text("\(s.payload + 28)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(NS.text3)
                    }.width(70)
                    TableColumn("Result") { s in
                        HStack(spacing: 6) {
                            Image(systemName: s.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(s.passed ? NS.green : NS.red)
                                .font(.system(size: 11))
                            Text(s.passed ? "PASSED" : "FRAGMENT/FAIL")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(s.passed ? NS.green : NS.red)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var resultPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Result").font(.headline)
            if let p = bestPayload {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Path MTU").font(.system(size: 11)).foregroundStyle(NS.text3)
                        Spacer()
                        Text("\(p + 28) bytes")
                            .font(.system(size: 18, weight: .semibold, design: .monospaced))
                            .foregroundStyle(NS.green)
                    }
                    HStack {
                        Text("Max payload").font(.system(size: 11)).foregroundStyle(NS.text3)
                        Spacer()
                        Text("\(p) bytes").font(.system(size: 12, design: .monospaced)).foregroundStyle(NS.text2)
                    }
                    Divider().background(NS.border)
                    Text(interpretation(p))
                        .font(.system(size: 11))
                        .foregroundStyle(NS.text2)
                }
                .padding(12)
                .background(NS.bg2)
                .cornerRadius(8)
            } else if isRunning {
                Text("Searching…").foregroundStyle(.secondary).font(.system(size: 11))
            } else {
                Text("No result yet").foregroundStyle(.tertiary).font(.system(size: 11))
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(NS.bg1)
    }

    private func interpretation(_ p: Int) -> String {
        let mtu = p + 28
        switch mtu {
        case 1500:        return "Standard Ethernet MTU — no encapsulation in the path."
        case 1492:        return "PPPoE encapsulation in the path (1500 − 8)."
        case 1480:        return "Likely IP-in-IP or 6in4 tunnel (1500 − 20)."
        case 1476...1478: return "Likely GRE tunnel."
        case 1380...1440: return "VPN encapsulation (WireGuard / IPsec) in the path."
        case 1280:        return "Possibly minimum IPv6 MTU."
        case ..<1280:     return "Unusually low. Check VPN MTU or MSS clamping upstream."
        default:          return "Non-standard. Inspect intermediate links."
        }
    }

    private func run() {
        steps = []
        bestPayload = nil
        error = ""

        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Self.rangeProblem(lower: lowerBound, upper: upperBound) {
            error = problem; return
        }
        let lo = lowerBound
        let hi = upperBound

        isRunning = true
        let id = UUID()
        runID = id
        // False once Stop is pressed or a newer run has started
        func current() -> Bool { !Task.isCancelled && runID == id }

        runTask = Task {
            // Binary search: largest payload that passes with DF set
            var low = lo
            var high = hi
            var best: Int? = nil
            var attempt = 0

            // First make sure the host answers at all. Any failed first ping
            // (unknown name, ICMP blocked, offline) used to be reported as
            // the lower bound fragmenting.
            let answers = await Self.pingDF(host: h, payload: Self.reachabilityPayload)
            guard current() else { return }
            if !answers {
                error = Self.noAnswerMessage(host: h)
                isRunning = false
                return
            }

            // Sanity check: lower bound first
            attempt += 1
            let loPassed = await Self.pingDF(host: h, payload: low)
            guard current() else { return }
            steps.append(MTUStep(attempt: attempt, payload: low, passed: loPassed))
            if !loPassed {
                error = "Lower bound \(low) already fragments. Try a smaller lower bound."
                isRunning = false
                return
            }
            best = low

            // Sanity check: upper bound
            attempt += 1
            let hiPassed = await Self.pingDF(host: h, payload: high)
            guard current() else { return }
            steps.append(MTUStep(attempt: attempt, payload: high, passed: hiPassed))
            if hiPassed {
                bestPayload = high
                isRunning = false
                return
            }

            // Standard binary search
            while high - low > 1 {
                attempt += 1
                let mid = (low + high) / 2
                let ok = await Self.pingDF(host: h, payload: mid)
                guard current() else { return }
                steps.append(MTUStep(attempt: attempt, payload: mid, passed: ok))
                if ok { best = mid; low = mid } else { high = mid }
            }

            bestPayload = best
            isRunning = false
        }
    }

    /// The largest payload ping can send over IPv4 (65535 minus the 28 bytes
    /// of IPv4 and ICMP headers). Bigger numbers used to overflow the search.
    nonisolated static let maxPayload = 65507

    /// What's wrong with the range, or nil when it can be searched.
    nonisolated static func rangeProblem(lower: Int, upper: Int) -> String? {
        if lower < 1 || upper < 1 || lower > maxPayload || upper > maxPayload {
            return "Enter sizes from 1 to \(maxPayload) bytes."
        }
        if upper <= lower { return "The first size must be smaller than the second." }
        return nil
    }

    /// Payload for the "does it answer at all" ping: small enough that it
    /// never needs fragmenting.
    nonisolated static let reachabilityPayload = 56

    nonisolated static func noAnswerMessage(host: String) -> String {
        "\(host) didn't answer a ping, so SNAP can't measure the path. Check the address, or try a host that answers ping, such as 1.1.1.1."
    }

    /// Echoes sent per size. One lost packet on a lossy path used to read
    /// as "too big"; now a size fails only when none of these come back.
    nonisolated static let probesPerSize = 3

    /// Arguments for testing one size: up to `probesPerSize` DF-set echoes,
    /// half a second apart, stopping at the first reply (-o).
    nonisolated static func pingDFArgs(host: String, payload: Int) -> [String] {
        ["-c", "\(probesPerSize)", "-o", "-i", "0.5", "-W", "2000", "-D", "-s", "\(payload)", host]
    }

    /// Sends DF-set ICMP echoes via system ping. Returns true if any gets through.
    fileprivate static func pingDF(host: String, payload: Int) async -> Bool {
        let out = await Shell.run("/sbin/ping", args: pingDFArgs(host: host, payload: payload))
        return pingPassed(out)
    }

    /// Reads one `pingDFArgs` run's output: true if any echo came back.
    nonisolated static func pingPassed(_ out: String) -> Bool {
        // Successful: "1 packets transmitted, 1 packets received"
        // Fail w/ DF: "Message too long" or "0 packets received"
        if out.contains("Message too long") { return false }
        if out.contains("sendto: ") { return false }
        if let range = out.range(of: #"(\d+)\s+packets received"#, options: .regularExpression) {
            let s = out[range]
            if let n = s.split(whereSeparator: { !$0.isNumber }).first.flatMap({ Int($0) }) {
                return n > 0
            }
        }
        return false
    }

    private func exportText() -> String {
        var out = "MTU Discovery — \(host)\n"
        out += String(repeating: "—", count: 60) + "\n"
        for s in steps {
            out += "step \(s.attempt): payload=\(s.payload)B  MTU=\(s.payload + 28)  \(s.passed ? "PASS" : "FAIL")\n"
        }
        if let p = bestPayload {
            out += "\nResult: Path MTU = \(p + 28) bytes (payload \(p))\n"
            out += "Interpretation: \(interpretation(p))\n"
        }
        return out
    }
}

private struct MTUStep: Identifiable {
    let id = UUID()
    let attempt: Int
    let payload: Int
    let passed: Bool
}
