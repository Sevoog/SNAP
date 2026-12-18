// SessionReporter.swift
// SNAP — Session Report exporter (single HTML file)
// Created by Sevag Bardakjian
// Copyright © 2025 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Captures a snapshot of the current network state (interfaces, external IP,
// gateway, DNS, recent alerts) and writes a self-contained HTML report. The
// report is intentionally a single file with inline CSS so it can be emailed
// or attached to a ticket without external assets.

import Foundation
import AppKit
import Darwin

@MainActor
enum SessionReporter {

    static func writeReport() {
        let panel = NSSavePanel()
        panel.title = "Save Session Report"
        panel.allowedContentTypes = [.html]
        let stamp = stamp()
        panel.nameFieldStringValue = "SNAP_Session_\(stamp).html"
        panel.canCreateDirectories = true
        // Off every time the panel opens. The choice isn't remembered, so a
        // report never includes these details unless asked for that save.
        let includeIdentity = NSButton(checkboxWithTitle: includeIdentityTitle,
                                       target: nil, action: nil)
        includeIdentity.state = .off
        includeIdentity.toolTip = "This Mac's name often includes your own name. Leave this off for reports you share."
        panel.accessoryView = accessoryView(for: includeIdentity)
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { return }
            let options = Options(includeIdentity: includeIdentity.state == .on)
            Task { @MainActor in
                let html = await build(options: options)
                do {
                    try html.write(to: url, atomically: true, encoding: .utf8)
                } catch {
                    showSaveError(error, url: url)
                    return
                }
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// The checkbox in the save panel.
    nonisolated static let includeIdentityTitle = "Include this Mac's name and public IP address"

    /// What a row shows when its detail was left out of the report.
    nonisolated static let notIncluded = "Not included"

    /// Choices made in the save panel.
    struct Options: Equatable {
        /// Include this Mac's name and its public IP address. Off by default.
        var includeIdentity = false
    }

    private static func accessoryView(for checkbox: NSButton) -> NSView {
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(checkbox)
        NSLayoutConstraint.activate([
            checkbox.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 20),
            checkbox.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20),
            checkbox.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            checkbox.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            checkbox.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
        ])
        container.frame.size = container.fittingSize
        return container
    }

    /// Says the save failed, instead of opening an older file with the same
    /// name or nothing at all.
    private static func showSaveError(_ error: Error, url: URL) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The session report couldn't be saved."
        alert.informativeText = "SNAP couldn't write \"\(url.lastPathComponent)\". \(error.localizedDescription) Try saving it to another folder."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private static func stamp() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd_HHmmss"
        return fmt.string(from: Date())
    }

    // MARK: Build

    /// How long the report waits for the public IP before it says "Unavailable".
    nonisolated static let publicIPTimeout: TimeInterval = 5

    /// The details a report is made from, gathered before it's written.
    struct Snapshot {
        var date: Date
        var hostName: String
        /// nil when the lookup failed or timed out.
        var publicIP: String?
        var gateway: String?
        var dns: [String]
        var osVersion: String
        var interfaces: [InterfaceInfo]
        var alerts: [AlertEvent]
    }

    static func build(options: Options) async -> String {
        render(await gather(options: options), options: options)
    }

    /// Reads the current network state. The public IP is only looked up
    /// when the report will include it, so a report without it sends
    /// nothing to api.ipify.org.
    static func gather(options: Options) async -> Snapshot {
        // Gathered off the main thread, together. The report waits for the
        // public IP (up to `publicIPTimeout`) instead of a fixed pause.
        async let interfacesResult = Task.detached(priority: .userInitiated) {
            NetworkInfoProvider.getInterfaces().ifaces
        }.value
        async let publicIP: String? = options.includeIdentity
            ? firstResult(within: publicIPTimeout) { await fetchPublicIP() }
            : nil
        let interfaces = await interfacesResult
        let externalIP = await publicIP

        return Snapshot(date: Date(),
                        hostName: LocalHostName.current(),
                        publicIP: externalIP,
                        gateway: await defaultGateway(),
                        dns: await systemDNS(),
                        osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                        interfaces: interfaces,
                        alerts: AlertManager.shared.recentEvents)
    }

    /// Writes the HTML for `snap`. Without `includeIdentity`, this Mac's
    /// name and public IP are replaced by "Not included".
    nonisolated static func render(_ snap: Snapshot, options: Options) -> String {
        let interfaces = snap.interfaces
        let alerts = snap.alerts
        let host = options.includeIdentity ? snap.hostName : notIncluded
        let externalIP = options.includeIdentity ? (snap.publicIP ?? "Unavailable") : notIncluded
        let gateway = snap.gateway
        let dns = snap.dns
        let os = snap.osVersion
        let now = snap.date.formatted(date: .complete, time: .complete)
        // The header line names the Mac only when the report includes it.
        let meta = options.includeIdentity ? [now, host, os] : [now, os]

        var html = ""
        html.append(header)

        html.append("<header><h1>SNAP Session Report</h1>")
        html.append("<p class='meta'>\(meta.map(escape).joined(separator: " · "))</p></header>")

        html.append(section(title: "Snapshot") {
            kvTable([
                ("Hostname",        host),
                ("External IP",     externalIP),
                ("Default Gateway", gateway ?? "—"),
                ("System DNS",      dns.isEmpty ? "—" : dns.joined(separator: ", ")),
                ("Generated by",    "SNAP — Sev's Network Analysis Platform v\(AppInfo.version)"),
            ])
        })

        html.append(section(title: "Interfaces (\(interfaces.count))") {
            var s = "<table class='wide'><thead><tr><th>Name</th><th>Friendly</th><th>IPv4</th><th>IPv6</th><th>Status</th></tr></thead><tbody>"
            for i in interfaces {
                s += "<tr>"
                s += "<td><code>\(escape(i.name))</code></td>"
                s += "<td>\(escape(i.displayName))</td>"
                s += "<td><code>\(escape(i.ipv4.joined(separator: ", ")))</code></td>"
                s += "<td><code>\(escape(i.ipv6.joined(separator: ", ")))</code></td>"
                s += "<td>\(i.isUp ? "<span class='up'>UP</span>" : "<span class='down'>DOWN</span>")</td>"
                s += "</tr>"
            }
            s += "</tbody></table>"
            return s
        })

        html.append(section(title: "Recent Alerts (\(alerts.count))") {
            if alerts.isEmpty {
                return "<p class='muted'>No threshold alerts have fired this session.</p>"
            }
            var s = "<table class='wide'><thead><tr><th>Time</th><th>Metric</th><th>Value</th><th>Message</th></tr></thead><tbody>"
            for ev in alerts.prefix(20) {
                s += "<tr>"
                s += "<td><code>\(escape(ev.date.formatted(date: .omitted, time: .standard)))</code></td>"
                s += "<td>\(escape(ev.metric.label))</td>"
                s += "<td><code>\(String(format: "%.1f", ev.value)) \(ev.metric.unit)</code></td>"
                s += "<td>\(escape(ev.body))</td>"
                s += "</tr>"
            }
            s += "</tbody></table>"
            return s
        })

        html.append(section(title: "Notes") {
            "<textarea rows='8' placeholder='Add observations, repro steps, or context. Notes appear when you print this page. Most browsers don't keep typed notes when you save it, so copy them somewhere if you need them.'></textarea>"
        })

        html.append(footer)
        return html
    }

    // MARK: HTML scaffolding

    nonisolated private static func section(title: String, _ body: () -> String) -> String {
        "<section><h2>\(escape(title))</h2>\(body())</section>"
    }

    nonisolated private static func kvTable(_ pairs: [(String, String)]) -> String {
        var s = "<table class='kv'>"
        for (k, v) in pairs {
            s += "<tr><th>\(escape(k))</th><td><code>\(escape(v))</code></td></tr>"
        }
        s += "</table>"
        return s
    }

    nonisolated private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: System inspection

    /// The public IPv4 address from api.ipify.org, or nil when the request
    /// fails or the reply isn't an IP address.
    nonisolated static func fetchPublicIP() async -> String? {
        guard let url = URL(string: "https://api.ipify.org") else { return nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: publicIPTimeout)
        guard let (data, response) = try? await URLSession.shared.data(for: request)
        else { return nil }
        return PublicIPReply.address(from: data, response: response)
    }

    /// Runs `work` and returns its result, or nil if it takes longer than
    /// `timeout` seconds. The slow work is cancelled.
    nonisolated static func firstResult(within timeout: TimeInterval,
                                        _ work: @escaping @Sendable () async -> String?) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func defaultGateway() async -> String? {
        RouteInfo.defaultGateway()
    }

    private static func systemDNS() async -> [String] {
        // SCDynamicStore's global DNS ServerAddresses — the effective
        // resolvers, without parsing `scutil --dns`.
        DNSInfo.systemResolvers().sorted()
    }

    // MARK: Inline styles

    nonisolated private static let header = """
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <title>SNAP Session Report</title>
    <style>
      :root {
        --bg: #0a0a0f;
        --bg2: #11111a;
        --text1: #f1f1f5;
        --text2: #aaaab0;
        --text3: #65656e;
        --amber: #ff9500;
        --green: #30d158;
        --red:   #ff3b30;
        --border: rgba(255,255,255,0.07);
      }
      * { box-sizing: border-box; }
      body {
        margin: 0; padding: 0;
        font: 14px/1.5 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
        background: var(--bg); color: var(--text1);
      }
      header {
        padding: 28px 32px; border-bottom: 1px solid var(--border);
      }
      header h1 {
        margin: 0; font-size: 22px; font-weight: 600;
        background: linear-gradient(90deg, var(--amber), #ffb74d);
        -webkit-background-clip: text; -webkit-text-fill-color: transparent;
      }
      header .meta { color: var(--text3); font-size: 12px; margin-top: 6px; font-family: ui-monospace, SFMono-Regular, monospace; }
      section { padding: 20px 32px; border-bottom: 1px solid var(--border); }
      section h2 { margin: 0 0 12px; font-size: 13px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.5px; color: var(--text3); }
      code { font-family: ui-monospace, SFMono-Regular, monospace; font-size: 12px; color: var(--text2); }
      table { border-collapse: collapse; }
      table.kv { width: 100%; }
      table.kv th { text-align: left; color: var(--text3); padding: 4px 12px 4px 0; font-weight: 500; font-size: 12px; width: 180px; }
      table.kv td { padding: 4px 0; }
      table.wide { width: 100%; }
      table.wide th { text-align: left; color: var(--text3); padding: 8px 12px; font-weight: 500; font-size: 11px; text-transform: uppercase; letter-spacing: 0.5px; border-bottom: 1px solid var(--border); }
      table.wide td { padding: 8px 12px; border-bottom: 1px solid var(--border); font-size: 12px; }
      .up    { color: var(--green); font-weight: 600; font-size: 11px; }
      .down  { color: var(--text3); font-size: 11px; }
      .muted { color: var(--text3); font-size: 12px; }
      textarea {
        width: 100%; background: var(--bg2); color: var(--text1); border: 1px solid var(--border);
        border-radius: 6px; padding: 10px; font: inherit; font-size: 13px;
      }
      footer { padding: 20px 32px; color: var(--text3); font-size: 11px; }
    </style>
    </head>
    <body>
    """

    nonisolated private static let footer = """
    <footer>SNAP — Sev's Network Analysis Platform · © 2025–2026 Sevag Bardakjian</footer>
    </body>
    </html>
    """
}

// MARK: - Notification name
extension Notification.Name {
    static let exportSessionReport = Notification.Name("exportSessionReport")
}
