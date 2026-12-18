// BulkDiscoveryView.swift
// SNAP — Bulk subnet sweep + asset inventory
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// "Network Map but exhaustive": take a CIDR, sweep every host, then for
// each live host run port-scan + SNMP-public + reverse DNS + OUI in
// parallel. Builds an exportable asset inventory.
//
// Pipeline per /24:
//
//   1. Aliveness check — concurrent TCP-connect to common mgmt ports.
//      First ready/refused = alive (many enterprise gateways ignore
//      ICMP but accept TCP). ~1.5s for 256 hosts at 64-way concurrency.
//
//   2. Per-live-host probes in parallel (bounded 10-way concurrency):
//      • Reverse DNS via getnameinfo
//      • Port scan against the Network Equipment preset
//      • SNMP v2c GET of sysDescr / sysObjectID / sysName ("public")
//      • MAC + vendor from the system ARP cache
//
//   3. Vendor classifier (shared with FingerprintView) fuses every
//      signal into a single best-guess vendor + model + role.

import SwiftUI
import Network
import Darwin

// MARK: - Discovered asset

struct DiscoveredAsset: Identifiable, Hashable {
    let id: String                  // IPv4 address (unique per scan)
    var ip: String
    var mac: String?
    var hostname: String?
    var vendor: String?
    var model: String?
    var role: DeviceRole
    var openPorts: [Int]
    var sysName: String?
    var sysDescr: String?
    var sysObjectID: String?
    var lastSeen: Date
}

// MARK: - Model

@MainActor
final class BulkDiscoveryModel: ObservableObject {

    @Published var cidr: String = ""
    @Published var probeSNMP: Bool = true
    @Published var community: String = "public"
    @Published var includePortScan: Bool = true

    @Published var assets: [DiscoveredAsset] = []
    @Published var alive: Int = 0
    @Published var scanned: Int = 0
    @Published var total: Int = 0
    @Published var isRunning: Bool = false
    @Published var status: String = ""
    @Published var errorMessage: String?
    /// macOS gave no ARP entries, so assets have no MAC or OUI vendor
    @Published var macsWithheld = false
    /// The range as it was when the last scan started; exports use this, so
    /// editing the field afterwards doesn't relabel the results.
    @Published private(set) var scannedRange: String = ""

    private var task: Task<Void, Never>?
    // Identifies the current run. A cancelled run keeps going until its
    // in-flight probes return, so every state write checks this first;
    // otherwise Stop then Start let the old run mark the new one Done.
    private var runID = UUID()

    /// Bulk Discovery does far more per host than the Network Map (optional
    /// port scan + SNMP), so it keeps a lower ceiling: 8,192 addresses (a /19).
    nonisolated static let maxHosts = 8_192

    init() {
        // Default = this Mac's subnet, or its /24 if the subnet is bigger
        // (per-host work here is heavy). Deferred off the initializer so we
        // never publish `cidr` during the view-creation pass (the
        // "Publishing changes from within view updates" warning class).
        DispatchQueue.main.async { [weak self] in
            guard let self, self.cidr.isEmpty, let net = ScanRange.localNetwork() else { return }
            let prefix = Int(net.cidr.split(separator: "/").last ?? "") ?? 0
            self.cidr = prefix >= 24 ? net.cidr : net.slash24
        }
    }

    func start() {
        guard !isRunning else { return }
        errorMessage = nil
        macsWithheld = false
        assets.removeAll()
        alive = 0
        scanned = 0
        // Same parser as the Network Map: CIDR, ranges, /24 shorthand, lists.
        let hosts: [String]
        switch ScanRange.parse(cidr, maxHosts: Self.maxHosts) {
        case .success(let range): hosts = range.addresses()
        case .failure(let e):
            errorMessage = e.message
            return
        }
        total = hosts.count
        scannedRange = cidr.trimmingCharacters(in: .whitespacesAndNewlines)
        isRunning = true
        status = "Sweeping \(total) hosts…"
        let snmp = probeSNMP
        let community = self.community
        let ports = includePortScan
        let id = UUID()
        runID = id

        task = Task { [weak self] in
            guard let self = self else { return }
            await self.run(hosts: hosts, doSNMP: snmp, community: community, doPorts: ports, id: id)
        }
    }

    func cancel() {
        runID = UUID()
        task?.cancel()
        task = nil
        isRunning = false
        status = "Cancelled"
    }

    private func run(hosts: [String],
                     doSNMP: Bool,
                     community: String,
                     doPorts: Bool,
                     id: UUID) async {

        // Phase 1: aliveness sweep.
        let live = await aliveSweep(hosts, id: id)
        // Cancelled during the sweep: don't go on to probe the partial list
        guard !Task.isCancelled, runID == id else { return }

        await MainActor.run {
            self.alive = live.count
            self.status = "Probing \(live.count) live host\(live.count == 1 ? "" : "s")…"
        }

        // Phase 2: per-host probes, bounded concurrency.
        let arpMap = await readARPCache()
        let withheld = arpMap.isEmpty && !live.isEmpty
        await MainActor.run { self.macsWithheld = withheld }
        // Twelve hosts at a time, a new one starting as each finishes, so
        // results show up while the rest are still being probed.
        await Self.boundedForEach(live, limit: 12, work: { [weak self] ip in
            await self?.probe(ip: ip,
                              arpMap: arpMap,
                              doSNMP: doSNMP,
                              community: community,
                              doPorts: doPorts) ?? DiscoveredAsset(
                id: ip, ip: ip, mac: nil, hostname: nil, vendor: nil,
                model: nil, role: .unknown, openPorts: [],
                sysName: nil, sysDescr: nil, sysObjectID: nil,
                lastSeen: Date())
        }, handle: { a in
            guard !Task.isCancelled, self.runID == id else { return false }
            self.assets.append(a)
            self.assets.sort { ipLessThan($0.ip, $1.ip) }
            return true
        })

        guard !Task.isCancelled, runID == id else { return }
        await MainActor.run {
            self.isRunning = false
            self.status = "Done · \(self.assets.count) asset\(self.assets.count == 1 ? "" : "s") inventoried"
        }
    }

    // MARK: - Phase 1 (aliveness)

    private static let alivePorts: [UInt16] = [80, 22, 443, 8443, 161, 445, 23]

    /// Connections the aliveness sweep may have open at once. A Mac app
    /// starts with a limit of 256 open files, and the rest of the app needs
    /// some of them. Past the limit a connection fails at once, which reads
    /// as "no answer", so live hosts were reported as not there.
    nonisolated static let aliveSocketBudget = 168
    /// Hosts checked at once: every host opens one connection per port.
    static var aliveHostLimit: Int { max(1, aliveSocketBudget / alivePorts.count) }

    private func aliveSweep(_ hosts: [String], id: UUID) async -> [String] {
        var alive: [String] = []
        // Results are read as each host finishes (not after the last one is
        // started), so the Scanned counter moves during the sweep.
        await Self.boundedForEach(hosts, limit: Self.aliveHostLimit, work: { host in
            let isAlive = await Self.tcpAlive(host: host, ports: Self.alivePorts, timeout: 0.8)
            return isAlive ? host : nil
        }, handle: { result in
            guard !Task.isCancelled, self.runID == id else { return false }
            if let ip = result { alive.append(ip) }
            self.scanned += 1
            return true
        })
        return alive
    }

    /// Runs `work` on each item with at most `limit` running at once,
    /// starting the next item each time one finishes, and passes every
    /// result to `handle` as soon as it arrives. `handle` returns false to
    /// stop: nothing more is started and running work is cancelled.
    static func boundedForEach<Item: Sendable, Output: Sendable>(
        _ items: [Item],
        limit: Int,
        work: @escaping @Sendable (Item) async -> Output,
        handle: (Output) async -> Bool
    ) async {
        await withTaskGroup(of: Output.self) { group in
            var next = 0
            func startNext() {
                let item = items[next]
                next += 1
                group.addTask { await work(item) }
            }
            while next < min(max(1, limit), items.count), !Task.isCancelled { startNext() }
            while let result = await group.next() {
                guard await handle(result), !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                if next < items.count { startNext() }
            }
        }
    }

    /// True if TCP-connect to *any* of the given ports gets an answer within
    /// `timeout`: either it connects or the host refuses it. Both prove the
    /// host is up. A refused connection arrives as `.waiting`, not `.failed`,
    /// so the old check here never saw it and missed hosts that refuse every
    /// port it tried; Port Scan's probe reads both.
    private static func tcpAlive(host: String,
                                 ports: [UInt16],
                                 timeout: TimeInterval) async -> Bool {
        await withTaskGroup(of: Bool.self) { group -> Bool in
            for port in ports {
                group.addTask {
                    answered(await PortScan.probe(host: host, port: Int(port), timeout: timeout))
                }
            }
            for await r in group {
                if r { group.cancelAll(); return true }
            }
            return false
        }
    }

    /// The host answered: the port is open, or the host refused it. Only no
    /// answer at all (filtered, unreachable, timed out) counts as not there.
    nonisolated static func answered(_ status: PortResult.PortStatus) -> Bool {
        status == .open || status == .closed
    }

    // MARK: - Phase 2 (per-host probe)

    private static let mgmtPortPreset: [Int] = [22, 23, 80, 161, 443, 514, 830, 902,
                                                4443, 8443, 9100]

    private func probe(ip: String,
                       arpMap: [String: String],
                       doSNMP: Bool,
                       community: String,
                       doPorts: Bool) async -> DiscoveredAsset {
        var asset = DiscoveredAsset(
            id: ip, ip: ip, mac: nil, hostname: nil, vendor: nil, model: nil,
            role: .unknown, openPorts: [], sysName: nil, sysDescr: nil,
            sysObjectID: nil, lastSeen: Date())

        // MAC + vendor + role from ARP cache + OUI registry.
        if let mac = arpMap[ip] {
            // arp drops leading zeros (0:1e:c2:...); show the padded form.
            asset.mac = (OUIDatabase.paddedMAC(mac) ?? mac).uppercased()
            if let hint = OUIDatabase.roleHint(mac) {
                asset.vendor = hint.vendor
                if hint.role != .unknown { asset.role = hint.role }
            }
        }

        // Reverse DNS, port scan, and SNMP run in parallel.
        async let revHost: String? = reverseDNS(ip)
        async let openPorts: [Int] = doPorts ? scanMgmtPorts(ip) : []
        async let snmp: (descr: String?, name: String?, oid: String?, vendor: String?, model: String?, role: DeviceRole?) =
            doSNMP ? snmpProbe(ip: ip, community: community) : (nil, nil, nil, nil, nil, nil)

        let (rev, ports, s) = await (revHost, openPorts, snmp)
        asset.hostname = rev
        asset.openPorts = ports
        asset.sysDescr = s.descr
        asset.sysName  = s.name
        asset.sysObjectID = s.oid
        // SNMP-derived vendor wins over OUI-only inference.
        if let v = s.vendor { asset.vendor = v }
        if let m = s.model  { asset.model = m }
        if let r = s.role, r != .unknown { asset.role = r }

        return asset
    }

    private func reverseDNS(_ ip: String) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                var hints = addrinfo()
                hints.ai_family   = AF_INET
                hints.ai_socktype = SOCK_STREAM
                var res: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(ip, nil, &hints, &res) == 0, let r = res else {
                    cont.resume(returning: nil); return
                }
                defer { freeaddrinfo(r) }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let rc = getnameinfo(r.pointee.ai_addr, r.pointee.ai_addrlen,
                                     &host, socklen_t(host.count),
                                     nil, 0, NI_NAMEREQD)
                cont.resume(returning: rc == 0 ? String(cString: host) : nil)
            }
        }
    }

    private func scanMgmtPorts(_ ip: String) async -> [Int] {
        await withTaskGroup(of: Int?.self) { group in
            for port in Self.mgmtPortPreset {
                group.addTask {
                    // Only a completed connection is an open port; a refusal
                    // means the port is closed.
                    let status = await PortScan.probe(host: ip, port: port, timeout: 0.8)
                    return status == .open ? port : nil
                }
            }
            var open: [Int] = []
            for await r in group { if let p = r { open.append(p) } }
            return open.sorted()
        }
    }

    private func snmpProbe(ip: String, community: String) async -> (descr: String?, name: String?, oid: String?, vendor: String?, model: String?, role: DeviceRole?) {
        let client = SNMPClient(host: ip,
                                community: community,
                                version: .v2c,
                                timeout: 1.5,
                                retries: 0)
        do {
            let vbs = try await client.get([SNMPOID.sysDescr,
                                            SNMPOID.sysObjectID,
                                            SNMPOID.sysName])
            let byOID = Dictionary(vbs.map { ($0.oid, $0.value) }, uniquingKeysWith: { first, _ in first })
            let descr = Self.sysText(byOID[SNMPOID.sysDescr])
            let name  = Self.sysText(byOID[SNMPOID.sysName])
            var oidStr: String?
            var vendor: String?
            var model: String?
            var role: DeviceRole?
            if let v = byOID[SNMPOID.sysObjectID], case .oid(let o) = v {
                oidStr = o.description
                if let m = SysObjectIDDatabase.match(o) {
                    vendor = m.vendor
                    model = m.model
                    role = m.role
                }
            }
            return (descr, name, oidStr, vendor, model, role)
        } catch {
            return (nil, nil, nil, nil, nil, nil)
        }
    }

    /// sysDescr or sysName as text. A device that doesn't have the object
    /// (noSuchObject and the like) or leaves it blank gives nil, not the
    /// placeholder "(noSuchObject)".
    nonisolated static func sysText(_ v: SNMPValue?) -> String? {
        guard let v, !v.isException, v != .null else { return nil }
        let s = v.description.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    // MARK: - Export

    /// What the exports name as the range: the one that was scanned.
    private var exportRange: String { scannedRange.isEmpty ? cidr : scannedRange }

    func exportText() -> String {
        var s = "Bulk subnet discovery: \(exportRange)\n"
        s += "\(alive) live host\(alive == 1 ? "" : "s") of \(total) scanned · \(assets.count) inventoried\n\n"
        s += "ip\tmac\thostname\tvendor\tmodel\trole\tports\tsysName\n"
        for a in assets {
            s += "\(a.ip)\t\(a.mac ?? "—")\t\(a.hostname ?? "—")\t"
            s += "\(a.vendor ?? "—")\t\(a.model ?? "—")\t\(a.role.rawValue)\t"
            s += "\(a.openPorts.map(String.init).joined(separator: ","))\t"
            s += "\(a.sysName ?? "—")\n"
        }
        return s
    }

    func exportCSV() -> String {
        var s = "ip,mac,hostname,vendor,model,role,open_ports,sys_name,sys_descr,sys_object_id\n"
        for a in assets {
            let cells: [String] = [
                a.ip, a.mac ?? "", a.hostname ?? "", a.vendor ?? "",
                a.model ?? "", a.role.rawValue,
                a.openPorts.map(String.init).joined(separator: ";"),
                a.sysName ?? "", a.sysDescr ?? "", a.sysObjectID ?? "",
            ]
            s += cells.map { csvEscape($0) }.joined(separator: ",") + "\n"
        }
        return s
    }

    func exportJSON() -> String {
        let payload: [String: Any] = [
            "cidr": exportRange,
            "scanned": total,
            "alive": alive,
            "captured_at": ISO8601DateFormatter().string(from: Date()),
            "assets": assets.map { a in
                [
                    "ip": a.ip,
                    "mac": a.mac ?? "",
                    "hostname": a.hostname ?? "",
                    "vendor": a.vendor ?? "",
                    "model": a.model ?? "",
                    "role": a.role.rawValue,
                    "open_ports": a.openPorts,
                    "snmp_sys_name": a.sysName ?? "",
                    "snmp_sys_descr": a.sysDescr ?? "",
                    "snmp_sys_object_id": a.sysObjectID ?? "",
                ] as [String: Any]
            },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload,
                                                     options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}

// MARK: - Helpers
// (CIDR / range expansion lives in ScanRange.swift, shared with the Network Map.)

private func ipLessThan(_ a: String, _ b: String) -> Bool {
    let ao = a.split(separator: ".").compactMap { UInt32($0) }
    let bo = b.split(separator: ".").compactMap { UInt32($0) }
    guard ao.count == 4, bo.count == 4 else { return a < b }
    let ai = (ao[0] << 24) | (ao[1] << 16) | (ao[2] << 8) | ao[3]
    let bi = (bo[0] << 24) | (bo[1] << 16) | (bo[2] << 8) | bo[3]
    return ai < bi
}

/// Read the system ARP cache by spawning `arp -an`. Falls back to an
/// empty map if the call fails. (Tech-debt note: SystemConfiguration's
/// `SCDynamicStore` would be a pure-Swift alternative; flagged as a
/// follow-up across the codebase.)
private func readARPCache() async -> [String: String] {
    var map: [String: String] = [:]
    // Through launchd when macOS withholds the table from SNAP's own arp
    let text = await WithheldLists.arp(["-an"])
    for line in text.split(separator: "\n") {
        // Format: ? (192.168.1.1) at 8c:85:90:aa:bb:cc on en0 ifscope [ethernet]
        guard let lp = line.firstIndex(of: "("),
              let rp = line.firstIndex(of: ")"),
              let at = line.range(of: " at ") else { continue }
        let ip = String(line[line.index(after: lp)..<rp])
        let after = line[at.upperBound...]
        let mac = after.split(separator: " ").first.map(String.init) ?? ""
        if !mac.contains("incomplete") && !mac.isEmpty {
            map[ip] = mac
        }
    }
    return map
}


// MARK: - View

struct BulkDiscoveryView: View {
    @StateObject private var model = BulkDiscoveryModel()

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            configBar
            Divider().background(NS.borderMid)
            if let err = model.errorMessage { errorBanner(err) }
            if model.macsWithheld && !model.assets.isEmpty {
                WithheldNotice(text: WithheldLists.macNote)
            }
            progressBar
            results
        }
        .tabNavigationTitle(.bulkDiscovery)
        // Runs when the window closes (tabs now stay alive across switches) — cancel the
        // two-phase sweep instead of orphaning it
        .onDisappear { if model.isRunning { model.cancel() } }
    }

    private var toolbar: some View {
        // One row when it fits; narrow windows move the status line under the title
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                toolbarTitle
                statusText
                Spacer()
                toolbarActions
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    toolbarTitle
                    Spacer()
                    toolbarActions
                }
                statusText
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(NS.bg0)
    }

    @ViewBuilder
    private var toolbarTitle: some View {
        Image(systemName: "square.grid.3x3.fill.square").foregroundStyle(.cyan)
        Text("Bulk Subnet Discovery").font(.system(size: 13, weight: .semibold))
            .foregroundStyle(NS.text1)
            .fixedSize()
    }

    @ViewBuilder
    private var statusText: some View {
        if !model.status.isEmpty {
            Text(model.status).font(.system(size: 11, design: .monospaced))
                .foregroundStyle(NS.text3)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var toolbarActions: some View {
        if !model.assets.isEmpty {
            ToolActionBar("Bulk-Discovery",
                          text: { model.exportText() },
                          csv:  { model.exportCSV() },
                          json: { model.exportJSON() })
                .fixedSize()
        }
        if model.isRunning {
            Button("Stop") { model.cancel() }
                .buttonStyle(.bordered).tint(.red)
                .fixedSize()
            ProgressView().controlSize(.small)
        } else {
            Button("Start") { model.start() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return)
                .fixedSize()
        }
    }

    private var configBar: some View {
        // One row when it fits; narrow windows move the range hint to its own row
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                configControls
                Spacer()
                rangeHint
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    configControls
                    Spacer()
                }
                rangeHint
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(NS.bg1)
    }

    @ViewBuilder
    private var configControls: some View {
        Text("Range:").font(.system(size: 11)).foregroundStyle(NS.text3).fixedSize()
        TextField("192.168.1.0/24", text: $model.cidr)
            .textFieldStyle(.roundedBorder).frame(width: 200)
            .disabled(model.isRunning)
            .onSubmit { if !model.isRunning { model.start() } }
            .help("A subnet (10.0.0.0/22), a range (10.0.0.1-10.0.3.254 or 192.168.1.100-150), a /24 shorthand (192.168.1), or a single address — several separated by commas.")
        Toggle("Port scan", isOn: $model.includePortScan).toggleStyle(.checkbox).font(.system(size: 11))
            .fixedSize()
            .disabled(model.isRunning)
        Toggle("SNMP probe", isOn: $model.probeSNMP).toggleStyle(.checkbox).font(.system(size: 11))
            .fixedSize()
            .disabled(model.isRunning)
        if model.probeSNMP {
            SecureField("community", text: $model.community)
                .textFieldStyle(.roundedBorder).frame(width: 90)
                .disabled(model.isRunning)
                .onSubmit { if !model.isRunning { model.start() } }
                .help("The SNMP community string: a read-only password set on your devices. Many devices use public.")
        }
    }

    // Previously read "Max /22 (1024 hosts)" while the code allowed 8,192.
    private var rangeHint: some View {
        Text("Up to \(BulkDiscoveryModel.maxHosts.formatted()) addresses (a /19) — keep scans focused")
            .font(.system(size: 10)).foregroundStyle(NS.text3)
            .lineLimit(1)
    }

    private var progressBar: some View {
        Group {
            if model.isRunning {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Text("Scanned \(model.scanned)/\(model.total)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(NS.text3)
                        Text("· alive \(model.alive)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(NS.green)
                        Spacer()
                    }
                    .padding(.horizontal, 16).padding(.vertical, 4)
                    ProgressView(value: model.total > 0 ? Double(model.scanned) / Double(model.total) : 0)
                        .progressViewStyle(.linear)
                        .tint(NS.amber)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }
                .background(NS.bg0)
                Divider().background(NS.borderMid)
            }
        }
    }

    private func errorBanner(_ s: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(NS.red)
            Text(s).font(.system(size: 11, design: .monospaced))
                .foregroundStyle(NS.text1).textSelection(.enabled)
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(NS.red.opacity(0.08))
    }

    @ViewBuilder
    private var results: some View {
        if model.assets.isEmpty && !model.isRunning {
            VStack(spacing: 10) {
                Image(systemName: "square.grid.3x3.fill.square")
                    .font(.system(size: 40)).foregroundStyle(NS.text3)
                Text("Enter a CIDR and press Start to inventory the subnet.")
                    .font(.system(size: 12)).foregroundStyle(NS.text2)
                    .multilineTextAlignment(.center).frame(maxWidth: 380)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Table(model.assets) {
                TableColumn("IP") { a in
                    Text(a.ip).font(.system(.body, design: .monospaced))
                        .hostMenu(a.ip)
                }
                .width(min: 110, ideal: 130)
                TableColumn("MAC") { Text($0.mac ?? "—").font(.system(.body, design: .monospaced)) }
                    .width(min: 130, ideal: 150)
                TableColumn("Hostname") { Text($0.hostname ?? "—") }
                    .width(min: 130, ideal: 180)
                TableColumn("Vendor") { Text($0.vendor ?? "—") }
                    .width(min: 110, ideal: 140)
                TableColumn("Model") { Text($0.model ?? "—") }.width(100)
                TableColumn("Role") { a in
                    HStack(spacing: 4) {
                        Image(systemName: a.role.icon).foregroundStyle(NS.amber).frame(width: 12)
                        Text(a.role.rawValue).font(.system(size: 11))
                    }
                }
                .width(120)
                TableColumn("Open ports") { a in
                    Text(a.openPorts.isEmpty ? "—" : a.openPorts.map(String.init).joined(separator: ", "))
                        .font(.system(.body, design: .monospaced))
                }
            }
        }
    }
}
