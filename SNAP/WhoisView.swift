// WhoisView.swift
// SNAP — Whois Tab
// Created by Sevag Bardakjian
// Copyright © 2025-2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import SwiftUI

/// One Summary row. Fields like Name Server and Domain Status repeat, so a
/// row is identified by its position in the output, not by its field name.
struct WhoisSummaryRow: Identifiable, Equatable {
    let id: Int
    let key: String
    let value: String
}

struct WhoisView: View {
    @State private var query = ""
    @State private var result = ""
    @State private var isRunning = false
    @State private var parsed: [WhoisSummaryRow] = []
    /// The query the shown results came from (the field may have been
    /// edited since), for the Copy and Export header
    @State private var lookedUp = ""
    /// Why the query can't be looked up, shown under the controls
    @State private var inputError: String?
    /// The running lookup, so Stop can end it
    @State private var whoisTask: Task<Void, Never>?
    /// Identifies the current run; Stop and a new lookup change it, so an
    /// older run's output is dropped
    @State private var runID = UUID()

    /// The query without surrounding spaces or line breaks (a pasted
    /// "example.com " used to reach whois with the space).
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "person.text.rectangle").foregroundStyle(.blue)
                TextField("Domain, IP, or ASN", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
                    .onSubmit { if !trimmedQuery.isEmpty && !isRunning { startWhois() } }
                HistoryMenuButton(key: .whois) { query = $0 }
                Spacer()
                if !result.isEmpty {
                    ToolActionBar("Whois", text: { "Whois \(lookedUp)\n\n" + result })
                }
                if isRunning {
                    ProgressView().controlSize(.small)
                    Button("Stop") { stopWhois() }
                } else {
                    Button("Lookup") { startWhois() }
                        .buttonStyle(.borderedProminent)
                        .disabled(trimmedQuery.isEmpty)
                        .keyboardShortcut(.return)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(NS.bg0)

            if let inputError {
                ToolErrorBanner(message: inputError)
            }

            Divider()

            HSplitView {
                // Parsed fields
                VStack(alignment: .leading) {
                    Text("Summary").font(.headline).padding([.horizontal, .top])
                    if parsed.isEmpty {
                        Spacer()
                        Text("No data").foregroundStyle(.secondary).frame(maxWidth: .infinity)
                        Spacer()
                    } else {
                        List(parsed) { row in
                            HStack(alignment: .top) {
                                Text(row.key)
                                    .font(.caption.bold())
                                    .frame(width: 140, alignment: .trailing)
                                    .foregroundStyle(.secondary)
                                Text(row.value)
                                    .font(.caption)
                                    .textSelection(.enabled)
                                Spacer()
                            }
                        }
                    }
                }
                .frame(minWidth: 300, maxWidth: 380)

                // Raw output
                VStack(alignment: .leading) {
                    Text("Raw Whois").font(.headline).padding([.horizontal, .top])
                    ScrollView {
                        Text(result.isEmpty ? "Enter a domain or IP to look up" : result)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .background(NS.bg3)
                }
            }
        }
        .tabNavigationTitle(.whois)
        .consumeHandoff(for: .whois) { query = $0 }
    }

    private func startWhois() {
        let v = trimmedQuery
        guard !v.isEmpty else { return }
        if let problem = Self.queryProblem(v) {
            inputError = problem
            return
        }
        inputError = nil
        ToolHistory.shared.add(.whois, v)
        result = ""
        parsed = []
        lookedUp = v
        isRunning = true
        let run = UUID()
        runID = run

        whoisTask = Task {
            let output = await Shell.run("/usr/bin/whois", args: [v], stopsOnCancel: true)
            let stopped = Task.isCancelled
            await MainActor.run {
                guard runID == run else { return }
                result = stopped ? Self.stoppedText(output) : output
                parsed = Self.parseWhois(output)
                isRunning = false
                whoisTask = nil
            }
        }
    }

    /// Ends the running lookup. What whois printed so far is kept.
    private func stopWhois() {
        whoisTask?.cancel()
        isRunning = false
    }

    /// A problem with a (trimmed) query, or nil when it can go to whois.
    /// A leading dash would be read by whois as one of its own options.
    static func queryProblem(_ query: String) -> String? {
        if query.hasPrefix("-") { return "A domain, IP address or AS number can't start with a dash." }
        return nil
    }

    /// The output of a lookup that was stopped before it finished.
    static func stoppedText(_ output: String) -> String {
        let kept = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return kept.isEmpty ? "Stopped." : kept + "\n\nStopped before the lookup finished."
    }

    static func parseWhois(_ raw: String) -> [WhoisSummaryRow] {
        let interestingKeys = [
            "Domain Name", "Registrar", "Registrant Name", "Registrant Organization",
            "Registrant Email", "Creation Date", "Updated Date", "Expiry Date",
            "Name Server", "DNSSEC", "Status", "Registry Domain ID",
            "NetRange", "CIDR", "NetName", "Organization", "Country",
            "OrgName", "Address", "City", "StateProv", "PostalCode",
            "abuse-mailbox", "descr", "origin", "route", "aut-num"
        ]
        var results: [WhoisSummaryRow] = []
        var seen = Set<String>()

        for line in raw.components(separatedBy: "\n") {
            let parts = line.components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2 else { continue }
            let key = parts[0]
            let value = parts[1...].joined(separator: ":").trimmingCharacters(in: .whitespaces)
            guard !key.hasPrefix("#"), !key.hasPrefix("%"), !value.isEmpty else { continue }

            if interestingKeys.contains(where: { key.localizedCaseInsensitiveContains($0) }) {
                let dedupKey = key + value
                if !seen.contains(dedupKey) {
                    seen.insert(dedupKey)
                    results.append(WhoisSummaryRow(id: results.count, key: key, value: value))
                }
            }
        }
        return results
    }
}
