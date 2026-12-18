// DHCPLeaseView.swift
// SNAP — DHCP Lease Inspector
// Created by Sevag Bardakjian
// Copyright © 2025 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Surfaces the current DHCP lease on each network interface using
// `ipconfig getpacket` — same data macOS itself uses. Useful for confirming
// DNS, gateway, lease times, and DHCP option fields without leaving SNAP.

import SwiftUI

struct DHCPLeaseView: View {
    @State private var leases: [DHCPLease] = []
    @State private var isLoading = false
    @State private var error = ""
    @State private var selectedIface: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if !error.isEmpty { errorBar }
            Divider()
            if leases.isEmpty && !isLoading {
                EmptyStateView(title: "No DHCP Leases",
                               systemImage: "doc.text.below.ecg",
                               description: "No active DHCP-assigned interfaces detected. Statically-configured interfaces won't appear here.")
            } else {
                HSplitView {
                    interfaceList.frame(minWidth: 200, idealWidth: 220)
                    leaseDetail.frame(minWidth: 360)
                }
            }
        }
        .tabNavigationTitle(.dhcpLease)
        .onAppear { reload() }
        .onTabVisibilityChange(shown: { reload() })   // fresh leases on return
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.text.below.ecg").foregroundStyle(.blue)
            Text("DHCP Lease Inspector")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(NS.text1)
            Spacer()
            if !leases.isEmpty {
                ToolActionBar("DHCP Leases",
                              text: { exportText() },
                              json: { exportJSON() })
            }
            Button(isLoading ? "Loading…" : "Refresh") { reload() }
                .buttonStyle(.bordered)
                .disabled(isLoading)
                .keyboardShortcut("r", modifiers: .command)
            if isLoading { ProgressView().controlSize(.small) }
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

    private var interfaceList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(leases) { lease in
                Button {
                    selectedIface = lease.iface
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: lease.hasLease ? "checkmark.circle.fill" : "questionmark.circle")
                            .foregroundStyle(lease.hasLease ? NS.green : NS.text3)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(lease.iface)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(NS.text1)
                            Text(lease.yiaddr ?? "no lease")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(NS.text3)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(selectedIface == lease.iface ? NS.amber.opacity(0.10) : Color.clear)
                }
                .buttonStyle(.plain)
                Divider().background(NS.borderMid)
            }
            Spacer()
        }
        .background(NS.bg1)
    }

    @ViewBuilder
    private var leaseDetail: some View {
        let lease = leases.first { $0.iface == selectedIface } ?? leases.first
        if let l = lease {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerCard(l)
                    optionGrid(l)
                    rawCard(l)
                }
                .padding(16)
            }
        } else {
            EmptyStateView(title: "Select an interface", systemImage: "arrow.left")
        }
    }

    private func headerCard(_ l: DHCPLease) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l.iface).font(.system(size: 16, weight: .semibold)).foregroundStyle(NS.text1)
            kvHost("Client IP",   l.yiaddr)
            kvHost("DHCP Server", l.serverIdentifier)
            kvHost("Router",      l.router)
            kv("Subnet Mask", l.subnetMask ?? "—")
            kv("Domain Name", l.domainName ?? "—")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NS.bg2)
        .cornerRadius(8)
    }

    private func optionGrid(_ l: DHCPLease) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("DHCP Options").font(.system(size: 12, weight: .semibold)).foregroundStyle(NS.text2)
            VStack(spacing: 0) {
                if !l.dnsServers.isEmpty {
                    kv("DNS Servers", l.dnsServers.joined(separator: ", "))
                }
                if let t = l.leaseTime { kv("Lease Time",     formatDuration(t)) }
                if let t = l.renewalTime { kv("Renewal (T1)", formatDuration(t)) }
                if let t = l.rebindingTime { kv("Rebind (T2)", formatDuration(t)) }
                if let t = l.leaseExpires { kv("Expires",     t.formatted()) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NS.bg2)
        .cornerRadius(8)
    }

    private func rawCard(_ l: DHCPLease) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Raw packet").font(.system(size: 12, weight: .semibold)).foregroundStyle(NS.text2)
            Text(l.raw)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(NS.text2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(NS.bg0)
                .cornerRadius(6)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NS.bg2)
        .cornerRadius(8)
    }

    private func kv(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) {
            Text(k).font(.system(size: 11)).foregroundStyle(NS.text3).frame(width: 110, alignment: .leading)
            Text(v).font(.system(size: 11, design: .monospaced)).foregroundStyle(NS.text2).textSelection(.enabled)
            Spacer()
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func kvHost(_ k: String, _ host: String?) -> some View {
        if let h = host {
            kv(k, h).hostMenu(h)
        } else {
            kv(k, "—")
        }
    }

    private func formatDuration(_ seconds: Int) -> String {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }

    // MARK: Reload

    private func reload() {
        isLoading = true
        error = ""
        Task {
            let result = await Self.fetchAll()
            await MainActor.run {
                self.leases = result
                selectedIface = DHCPHelper.leaseToShow(current: selectedIface,
                                                      available: result.map(\.iface),
                                                      primary: RouteInfo.defaultInterface())
                isLoading = false
            }
        }
    }

    private static func fetchAll() async -> [DHCPLease] {
        // Pull DHCP-eligible interfaces from getifaddrs (en*), then call
        // `ipconfig getpacket <iface>` for each. Returns only those with a lease.
        let candidates = listInterfaces().filter { $0.hasPrefix("en") || $0.hasPrefix("bridge") }
        var out: [DHCPLease] = []
        for iface in candidates {
            let raw = await Shell.run("/usr/sbin/ipconfig", args: ["getpacket", iface])
            if let lease = parseDHCPPacket(iface: iface, raw: raw) { out.append(lease) }
        }
        return out
    }

    private static func listInterfaces() -> [String] {
        var out = Set<String>()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return [] }
        defer { freeifaddrs(ifaddr) }
        var cur = ifaddr
        while let c = cur {
            out.insert(String(cString: c.pointee.ifa_name))
            cur = c.pointee.ifa_next
        }
        return out.sorted()
    }

    /// Nil when `ipconfig` reports no lease on `iface`. Parsing is shared
    /// with Network Info (DHCPPacket in NetworkUtilities.swift).
    private static func parseDHCPPacket(iface: String, raw: String) -> DHCPLease? {
        guard let p = DHCPPacket.parse(raw) else { return nil }
        var lease = DHCPLease(iface: iface,
                              raw: raw.trimmingCharacters(in: .whitespacesAndNewlines),
                              hasLease: true)
        lease.yiaddr           = p.yiaddr
        lease.serverIdentifier = p.serverIdentifier
        lease.router           = p.router
        lease.subnetMask       = p.subnetMask
        lease.domainName       = p.domainName
        lease.dnsServers       = p.dnsServers
        lease.leaseTime        = p.leaseSeconds
        lease.renewalTime      = p.renewalSeconds
        lease.rebindingTime    = p.rebindingSeconds
        lease.leaseExpires     = DHCPHelper.leaseExpiry(iface: iface, leaseSeconds: p.leaseSeconds)
        return lease
    }

    // MARK: Export

    private func exportText() -> String {
        var out = "DHCP Leases\n" + String(repeating: "—", count: 60) + "\n"
        for l in leases {
            out += "[\(l.iface)] \(l.yiaddr ?? "no lease")\n"
            if let s = l.serverIdentifier { out += "    DHCP server: \(s)\n" }
            if let r = l.router            { out += "    Router:      \(r)\n" }
            if let m = l.subnetMask        { out += "    Subnet:      \(m)\n" }
            if !l.dnsServers.isEmpty       { out += "    DNS:         \(l.dnsServers.joined(separator: ", "))\n" }
            if let d = l.domainName        { out += "    Domain:      \(d)\n" }
            if let t = l.leaseTime         { out += "    Lease:       \(formatDuration(t))\n" }
            if let e = l.leaseExpires      { out += "    Expires:     \(e.formatted())\n" }
            out += "\n"
        }
        return out
    }

    private func exportJSON() -> String {
        let arr: [[String: Any]] = leases.map { l in
            var d: [String: Any] = [
                "interface": l.iface,
                "client_ip": l.yiaddr as Any,
                "router": l.router as Any,
                "subnet_mask": l.subnetMask as Any,
                "dhcp_server": l.serverIdentifier as Any,
                "domain": l.domainName as Any,
                "dns_servers": l.dnsServers
            ]
            if let t = l.leaseTime { d["lease_seconds"] = t }
            if let e = l.leaseExpires { d["lease_expires_iso"] = ISO8601DateFormatter().string(from: e) }
            return d
        }
        let payload: [String: Any] = [
            "tool": "DHCP Leases",
            "exported_at": ISO8601DateFormatter().string(from: Date()),
            "leases": arr
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: .prettyPrinted),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}

// MARK: - Model

private struct DHCPLease: Identifiable {
    var id: String { iface }
    let iface: String
    let raw: String
    let hasLease: Bool
    var yiaddr: String? = nil
    var serverIdentifier: String? = nil
    var router: String? = nil
    var subnetMask: String? = nil
    var domainName: String? = nil
    var dnsServers: [String] = []
    var leaseTime: Int? = nil
    var renewalTime: Int? = nil
    var rebindingTime: Int? = nil
    var leaseExpires: Date? = nil
}
