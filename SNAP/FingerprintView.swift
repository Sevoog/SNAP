// FingerprintView.swift
// SNAP — Network Fingerprint
// Created by Sevag Bardakjian
// Copyright © 2025-2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// v1.3: extended with enterprise probes — SNMP-public probe (uses the
// SNMP v2c client) and a vendor classifier that fuses SSH banner, HTTP
// Server header, SNMP sysDescr/sysObjectID, and the OUI registry into
// a single "this is probably …" verdict shown at the top of results.

import SwiftUI
import Network

struct FingerprintClassification {
    var vendor: String?
    var model: String?
    var role: DeviceRole = .unknown
    var basis: [String] = []        // human-readable reasons we landed here

    var isEmpty: Bool { vendor == nil && model == nil && role == .unknown }
    var displayLine: String {
        var parts: [String] = []
        if let v = vendor { parts.append(v) }
        if let m = model  { parts.append(m) }
        if role != .unknown { parts.append("(\(role.rawValue))") }
        return parts.joined(separator: " · ")
    }
}

struct FingerprintView: View {
    @State private var host = ""
    @State private var results: [String: String] = [:]
    @State private var isRunning = false
    @State private var log = ""
    @State private var classification = FingerprintClassification()
    @State private var snmpCommunity = "public"
    @State private var probeSNMP = true
    /// Why the last run found nothing (or nothing answered), shown in the
    /// results pane. nil while running and after a run that found something.
    @State private var notice: String?
    /// The host the shown results came from (the field may have been
    /// edited since), for the Copy and Export header
    @State private var fingerprinted = ""
    /// The running checks, so Stop can end them
    @State private var runTask: Task<Void, Never>?
    /// Identifies the current run; Stop and a new run change it, so an
    /// older run's results are dropped
    @State private var runID = UUID()

    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            // One row when it fits; narrow windows move the SNMP options to a second row
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Image(systemName: "person.badge.key").foregroundStyle(.blue)
                    hostField.frame(width: 240)
                    snmpOptions
                    Spacer()
                    fingerprintActions
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Image(systemName: "person.badge.key").foregroundStyle(.blue)
                        hostField.frame(minWidth: 140, maxWidth: .infinity)
                        fingerprintActions
                    }
                    HStack(spacing: 12) {
                        snmpOptions
                        Spacer()
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(NS.bg0)

            if !classification.isEmpty { classificationBanner }

            Divider()

            HSplitView {
                VStack(alignment: .leading, spacing: 16) {
                    if results.isEmpty, let notice {
                        EmptyStateView(title: "No Results", systemImage: "exclamationmark.triangle", description: notice)
                    } else if results.isEmpty {
                        EmptyStateView(title: "No Data", systemImage: "person.badge.key", description: "Enter a host to fingerprint")
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                if let notice {
                                    Label(notice, systemImage: "exclamationmark.triangle")
                                        .font(.subheadline)
                                        .foregroundStyle(NS.amber)
                                    Divider()
                                }
                                ForEach(Array(results.keys.sorted()), id: \.self) { key in
                                    fingerprintRow(key: key, value: results[key] ?? "")
                                    Divider()
                                }
                            }
                            .padding(16)
                        }
                    }
                }
                .frame(minWidth: 300)

                VStack(alignment: .leading) {
                    Text("Probe Log").font(.headline).padding([.horizontal, .top])
                    ScrollView {
                        Text(log.isEmpty ? "Probe log will appear here" : log)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .background(NS.bg3)
                }
                .frame(minWidth: 260)
            }
        }
        .tabNavigationTitle(.fingerprint)
    }

    // MARK: - Toolbar pieces (shared by the one- and two-row layouts)

    private var hostField: some View {
        TextField("Hostname or IP", text: $host)
            .textFieldStyle(.roundedBorder)
            .onSubmit { if !trimmedHost.isEmpty && !isRunning { startFingerprint() } }
    }

    private var snmpOptions: some View {
        HStack(spacing: 12) {
            Toggle("SNMP probe", isOn: $probeSNMP)
                .toggleStyle(.checkbox)
                .fixedSize()
            if probeSNMP {
                SecureField("community", text: $snmpCommunity)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
            }
        }
    }

    @ViewBuilder
    private var fingerprintActions: some View {
        if !results.isEmpty {
            ToolActionBar("Fingerprint", text: {
                var s = "Fingerprint of \(fingerprinted)\n"
                if !classification.isEmpty { s += "Identified: \(classification.displayLine)\n" }
                s += "\n" + results.keys.sorted().map { "\($0): \(results[$0] ?? "")" }.joined(separator: "\n")
                return s
            })
            .fixedSize()
        }
        if isRunning {
            ProgressView().controlSize(.small)
            Text("Fingerprinting...").font(.caption).foregroundStyle(.secondary)
                .fixedSize()
            Button("Stop") { stopFingerprint() }
                .fixedSize()
        } else {
            Button("Fingerprint") { startFingerprint() }
                .buttonStyle(.borderedProminent)
                .disabled(trimmedHost.isEmpty)
                .keyboardShortcut(.return)
                .fixedSize()
        }
    }

    private var classificationBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: classification.role.icon)
                .font(.system(size: 20))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(classification.displayLine)
                    .font(.system(size: 14, weight: .semibold))
                Text(classification.basis.joined(separator: " • "))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Color.orange.opacity(0.08))
    }

    private func startFingerprint() {
        // A stray space made every probe fail
        let target = trimmedHost
        guard !target.isEmpty, !isRunning else { return }
        results = [:]
        log = ""
        notice = nil
        isRunning = true
        classification = FingerprintClassification()
        fingerprinted = target
        let useSNMP = probeSNMP
        let community = snmpCommunity.isEmpty ? "public" : snmpCommunity
        let run = UUID()
        runID = run

        runTask = Task {
            var gathered: [String: String] = [:]
            var logLines = ""
            /// Shows the log so far (it used to appear only at the very end)
            /// and tells the caller to stop when this run was stopped or replaced.
            func stillCurrent(_ text: String) async -> Bool {
                await MainActor.run {
                    guard runID == run, !Task.isCancelled else { return false }
                    log = text
                    return true
                }
            }

            // DNS through this Mac's own resolver, the same one the probes
            // below use, so local names work and an IP gets its reverse name.
            logLines += "→ Resolving \(target)...\n"

            // The lookups block, and this Task runs on the main actor, so do
            // them on a background thread
            let dns = await Task.detached(priority: .userInitiated) {
                Self.dnsLookups(target: target)
            }.value
            if let firstIP = dns.ipv4.first {
                gathered["IPv4 Address"] = firstIP
                logLines += "  IPv4: \(firstIP)\n"
            }
            if let v6 = dns.ipv6 {
                gathered["IPv6 Address"] = v6
            }
            if let ptr = dns.ptr {
                gathered["Reverse DNS"] = ptr
                logLines += "  Reverse DNS: \(ptr)\n"
            }

            // A name that doesn't resolve can't be probed: every check below
            // would fail the same way, about 25 s later
            if let code = dns.failureCode {
                let offline = await Task.detached(priority: .userInitiated) { DashLookup.isOffline() }.value
                let message = Self.lookupFailureText(host: target, failure: DashLookup.failure(code: code, offline: offline))
                logLines += "✗ \(message)\n"
                await MainActor.run {
                    guard runID == run else { return }
                    notice = message
                    log = logLines
                    isRunning = false
                    runTask = nil
                }
                return
            }

            // HTTP banner
            logLines += "→ HTTP probe...\n"
            guard await stillCurrent(logLines) else { return }
            if let url = URL(string: "http://\(target)") {
                var req = URLRequest(url: url)
                req.timeoutInterval = 5
                if let (_, resp) = try? await URLSession.shared.data(for: req),
                   let httpResp = resp as? HTTPURLResponse {
                    gathered["HTTP Status"] = "\(httpResp.statusCode)"
                    if let server = httpResp.value(forHTTPHeaderField: "Server") {
                        gathered["HTTP Server"] = server
                        logLines += "  Server: \(server)\n"
                    }
                    if let powered = httpResp.value(forHTTPHeaderField: "X-Powered-By") {
                        gathered["X-Powered-By"] = powered
                    }
                }
            }

            // HTTPS banner
            guard await stillCurrent(logLines) else { return }
            if let url = URL(string: "https://\(target)") {
                var req = URLRequest(url: url)
                req.timeoutInterval = 5
                if let (_, resp) = try? await URLSession.shared.data(for: req),
                   let httpResp = resp as? HTTPURLResponse {
                    gathered["HTTPS Status"] = "\(httpResp.statusCode)"
                }
            }

            // SSH banner (port 22)
            logLines += "→ SSH banner check...\n"
            guard await stillCurrent(logLines) else { return }
            let sshBanner = await readBanner(host: target, port: 22)
            if !sshBanner.isEmpty {
                gathered["SSH Banner"] = sshBanner
                logLines += "  SSH: \(sshBanner)\n"
            }

            // FTP banner
            guard await stillCurrent(logLines) else { return }
            let ftpBanner = await readBanner(host: target, port: 21)
            if !ftpBanner.isEmpty { gathered["FTP Banner"] = ftpBanner }

            // SMTP banner
            guard await stillCurrent(logLines) else { return }
            let smtpBanner = await readBanner(host: target, port: 25)
            if !smtpBanner.isEmpty { gathered["SMTP Banner"] = smtpBanner }

            // TTL-based OS hint
            guard await stillCurrent(logLines) else { return }
            let pingOut = await Shell.run("/sbin/ping", args: ["-c", "1", "-t", "1", target], stopsOnCancel: true)
            if let ttl = Self.ttl(fromPing: pingOut) {
                let osHint = Self.osHint(ttl: ttl)
                gathered["OS Guess (TTL)"] = "\(osHint) [TTL=\(ttl)]"
                logLines += "  TTL=\(ttl) → \(osHint)\n"
            }

            // SNMP probe (v1.3) — sysDescr + sysObjectID with the provided
            // community. Two retries × 2s timeout means at most ~4s if the
            // host doesn't speak SNMP, then we move on.
            if useSNMP {
                // Name the community only as default or custom: the log is
                // copied and exported, and the community is a password.
                logLines += "→ SNMP probe (\(community == "public" ? "default community" : "custom community"))...\n"
                guard await stillCurrent(logLines) else { return }
                let client = SNMPClient(host: target,
                                        community: community,
                                        version: .v2c,
                                        timeout: 2.0,
                                        retries: 1)
                do {
                    let vbs = try await client.get([SNMPOID.sysDescr,
                                                    SNMPOID.sysObjectID,
                                                    SNMPOID.sysName])
                    let byOID = Dictionary(vbs.map { ($0.oid, $0.value) }, uniquingKeysWith: { first, _ in first })
                    if let d = byOID[SNMPOID.sysDescr] {
                        gathered["SNMP sysDescr"] = d.description
                        logLines += "  sysDescr: \(d.description)\n"
                    }
                    if let o = byOID[SNMPOID.sysObjectID] {
                        gathered["SNMP sysObjectID"] = o.description
                        logLines += "  sysObjectID: \(o.description)\n"
                    }
                    if let n = byOID[SNMPOID.sysName] {
                        gathered["SNMP sysName"] = n.description
                    }
                } catch {
                    logLines += "  (no SNMP response — \(error))\n"
                }
            }

            guard await stillCurrent(logLines) else { return }

            // Vendor classification — fuse SSH banner, HTTP Server header,
            // SNMP sysDescr/sysObjectID, and (when available) OUI into a
            // single best-guess role+vendor verdict.
            let verdict = classifyVendor(gathered)
            if !verdict.isEmpty {
                gathered["Identified As"] = verdict.displayLine
                logLines += "→ Classified: \(verdict.displayLine)\n"
            }

            let silent = Self.nothingAnswered(gathered)
            let message = silent ? Self.noAnswerText(host: target) : nil
            logLines += message.map { "✗ \($0)\n" } ?? "✓ Fingerprint complete.\n"
            await MainActor.run {
                guard runID == run else { return }
                results = gathered
                log = logLines
                classification = verdict
                notice = message
                isRunning = false
                runTask = nil
            }
        }
    }

    /// Ends the run. The checks already in flight are abandoned and their
    /// results dropped; the log shows how far it got.
    private func stopFingerprint() {
        runID = UUID()
        runTask?.cancel()
        runTask = nil
        isRunning = false
        log += (log.isEmpty || log.hasSuffix("\n") ? "" : "\n") + "Stopped.\n"
        notice = "Stopped before the checks finished."
    }

    struct DNSFindings: Equatable {
        var ipv4: [String] = []
        var ipv6: String?
        var ptr: String?
        /// getaddrinfo's error when a name resolved to no address at all.
        /// nil for an IP address, which is never looked up as a name.
        var failureCode: Int32?
    }

    /// Addresses and reverse name for `target`, through this Mac's own
    /// resolver. An IP address is used as is and gets a PTR lookup. Blocking,
    /// so call it off the main actor. `resolve` and `reverse` are swappable
    /// for tests.
    nonisolated static func dnsLookups(
        target: String,
        resolve: (String, Int32) -> (code: Int32, addresses: [String]) = { DashLookup.resolve($0, family: $1) },
        reverse: (String) -> String? = FingerprintView.reverseLookup
    ) -> DNSFindings {
        var found = DNSFindings()
        if isIPv4Literal(target) {
            found.ipv4 = [target]
        } else if isIPv6Literal(target) {
            found.ipv6 = target
        } else {
            let v4 = resolve(target, AF_INET)
            let v6 = resolve(target, AF_INET6)
            var seen = Set<String>()
            found.ipv4 = v4.addresses.filter { seen.insert($0).inserted }
            found.ipv6 = v6.addresses.first { !$0.lowercased().hasPrefix("::ffff:") }
            if found.ipv4.isEmpty && found.ipv6 == nil {
                found.failureCode = v4.code != 0 ? v4.code : (v6.code != 0 ? v6.code : EAI_NONAME)
                return found
            }
        }
        if let ip = found.ipv4.first ?? found.ipv6 {
            found.ptr = reverse(ip)
        }
        return found
    }

    nonisolated static func isIPv4Literal(_ s: String) -> Bool {
        var a = in_addr()
        return inet_pton(AF_INET, s, &a) == 1
    }

    nonisolated static func isIPv6Literal(_ s: String) -> Bool {
        var a = in6_addr()
        return inet_pton(AF_INET6, s, &a) == 1
    }

    /// The PTR name for an IP address via the system resolver, or nil.
    nonisolated static func reverseLookup(_ ip: String) -> String? {
        var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: AF_UNSPEC,
                             ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(ip, nil, &hints, &info) == 0, let node = info else { return nil }
        defer { freeaddrinfo(node) }
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = getnameinfo(node.pointee.ai_addr, node.pointee.ai_addrlen,
                             &buf, socklen_t(buf.count), nil, 0, NI_NAMEREQD)
        return rc == 0 ? String(cString: buf) : nil
    }

    /// The TTL from one line of `ping` output ("... ttl=57 time=..."). Reads
    /// the digits only: a fixed three characters took the space after a
    /// two-digit TTL, so every TTL under 100 was lost.
    nonisolated static func ttl(fromPing output: String) -> Int? {
        guard let r = output.range(of: "ttl=") else { return nil }
        return Int(String(output[r.upperBound...].prefix(while: { $0.isASCII && $0.isNumber })))
    }

    nonisolated static func osHint(ttl: Int) -> String {
        ttl <= 64 ? "Linux/Unix/macOS (TTL≤64)" :
        ttl <= 128 ? "Windows (TTL≤128)" : "Network device (TTL>128)"
    }

    /// Rows that come from SNAP's own lookups rather than from the host.
    nonisolated static let lookupKeys: Set<String> = ["IPv4 Address", "IPv6 Address", "Reverse DNS"]

    /// True when no probe got an answer from the host.
    nonisolated static func nothingAnswered(_ gathered: [String: String]) -> Bool {
        gathered.keys.allSatisfy { lookupKeys.contains($0) }
    }

    nonisolated static func noAnswerText(host: String) -> String {
        "\(host) didn't answer any of the checks. It may be offline, or a firewall may be blocking them."
    }

    nonisolated static func lookupFailureText(host: String, failure: DashLookup.Failure) -> String {
        switch failure {
        case .offline:  return "Couldn't look up \(host). Check that this Mac is online, then try again."
        case .notFound: return "Couldn't find \(host). Check the spelling."
        }
    }

    /// Fuses every signal we've gathered into a single best-guess vendor +
    /// model + role. Higher-confidence sources (SNMP sysObjectID, SSH banner)
    /// win over lower-confidence ones (HTTP Server header).
    private func classifyVendor(_ signals: [String: String]) -> FingerprintClassification {
        var c = FingerprintClassification()

        // 1. SNMP sysObjectID — strongest signal. We can map most enterprise
        //    OIDs to a precise vendor + role.
        if let oidStr = signals["SNMP sysObjectID"],
           let oid = OID(string: oidStr),
           let m = SysObjectIDDatabase.match(oid) {
            c.vendor = m.vendor
            c.model = m.model
            c.role = m.role
            c.basis.append("sysObjectID \(oidStr)")
        }

        // 2. SNMP sysDescr — often contains exact model + firmware string.
        //    Examples:
        //      "Cisco IOS Software, C2960X Software (C2960X-UNIVERSALK9-M), Version 15.2(7)…"
        //      "Juniper Networks, Inc. ex2300 Ethernet Switch, kernel JUNOS …"
        //      "FortiGate-100F"
        //      "Linux router 5.10.0-19-amd64 …"
        if let d = signals["SNMP sysDescr"] {
            classifyBanner(d, into: &c, label: "sysDescr")
        }

        // 3. SSH banner — vendor-revealing strings come from this surprisingly
        //    often in enterprise gear ("SSH-2.0-Cisco_1.25", "ROSSH" =
        //    Mikrotik, "SSH-2.0-OpenSSH_for_HPN…" = HP/HPE).
        if let ssh = signals["SSH Banner"] {
            classifyBanner(ssh, into: &c, label: "SSH banner")
        }

        // 4. HTTP Server header — lower confidence, but useful for embedded
        //    devices ("HP-ChaiSOE" = HP printer, "GoAhead-Webs" = generic
        //    embedded, "lighttpd" alone is no help).
        if let srv = signals["HTTP Server"] {
            classifyBanner(srv, into: &c, label: "HTTP Server")
        }

        // 5. Hostname / Reverse DNS — sometimes contains the model.
        if let rev = signals["Reverse DNS"] {
            classifyBanner(rev, into: &c, label: "rDNS")
        }

        return c
    }

    /// Searches a banner string for vendor + role keywords. Updates the
    /// classification only for fields we don't already know.
    private func classifyBanner(_ banner: String,
                                into c: inout FingerprintClassification,
                                label: String) {
        let s = banner.lowercased()

        let vendorPatterns: [(String, String, DeviceRole)] = [
            // (substring, vendor name, default role if not already set)
            ("palo alto", "Palo Alto Networks", .firewall),
            ("fortigate",  "Fortinet",            .firewall),
            ("fortinet",   "Fortinet",            .firewall),
            ("sonicwall",  "SonicWall",           .firewall),
            ("watchguard", "WatchGuard",          .firewall),
            ("sophos",     "Sophos",              .firewall),
            ("pfsense",    "pfSense",             .firewall),
            ("opnsense",   "OPNsense",            .firewall),
            ("checkpoint", "Check Point",         .firewall),
            ("check point","Check Point",         .firewall),
            ("juniper",    "Juniper Networks",    .networkSwitch),
            ("junos",      "Juniper Networks",    .networkSwitch),
            ("arista",     "Arista Networks",     .networkSwitch),
            ("nx-os",      "Cisco",               .networkSwitch),
            ("ios-xe",     "Cisco",               .networkSwitch),
            ("ios-xr",     "Cisco",               .router),
            ("cisco ios",  "Cisco",               .networkSwitch),
            ("cisco",      "Cisco",               .networkSwitch),
            ("meraki",     "Cisco Meraki",        .accessPoint),
            ("aruba",      "Aruba Networks",      .accessPoint),
            ("arubanet",   "Aruba Networks",      .accessPoint),
            ("hp-chaisoe", "HP",                  .printer),
            ("jetdirect",  "HP",                  .printer),
            ("hewlett",    "HPE",                 .networkSwitch),
            ("comware",    "H3C",                 .networkSwitch),
            ("h3c",        "H3C",                 .networkSwitch),
            ("rossh",      "MikroTik",            .router),
            ("mikrotik",   "MikroTik",            .router),
            ("routeros",   "MikroTik",            .router),
            ("ubnt",       "Ubiquiti",            .accessPoint),
            ("unifi",      "Ubiquiti",            .accessPoint),
            ("edgeos",     "Ubiquiti",            .router),
            ("edgemax",    "Ubiquiti",            .router),
            ("ruckus",     "Ruckus",              .accessPoint),
            ("extreme",    "Extreme Networks",    .networkSwitch),
            ("brocade",    "Brocade",             .networkSwitch),
            ("dell switch","Dell",                .networkSwitch),
            ("force10",    "Dell Force10",        .networkSwitch),
            ("zyxel",      "Zyxel",               .router),
            ("draytek",    "DrayTek",             .router),
            ("f5 networks","F5 Networks",         .loadBalancer),
            ("big-ip",     "F5 Networks",         .loadBalancer),
            ("netscaler",  "Citrix",              .loadBalancer),
            ("a10 networks","A10 Networks",       .loadBalancer),
            ("polycom",    "Polycom",             .voipPhone),
            ("yealink",    "Yealink",             .voipPhone),
            ("grandstream","Grandstream",         .voipPhone),
            ("avaya",      "Avaya",               .voipPhone),
            ("synology",   "Synology",            .nas),
            ("qnap",       "QNAP",                .nas),
            ("openssh_for_hpn", "HPE",            .networkSwitch),
        ]

        for (needle, vendor, role) in vendorPatterns where s.contains(needle) {
            if c.vendor == nil { c.vendor = vendor }
            if c.role == .unknown { c.role = role }
            c.basis.append("\(label) → \(vendor)")
            return
        }

        // OS hints last (lowest priority — only set role if nothing else has).
        if s.contains("linux") && c.role == .unknown { c.role = .linux }
        if s.contains("windows") && c.role == .unknown { c.role = .windowsPC }
    }

    /// Grab a service banner by connecting and reading whatever the server
    /// emits on connect (SSH/FTP/SMTP greet immediately). Native NWConnection
    /// replaces the `/usr/bin/nc` shell-out. 3-second budget.
    private func readBanner(host: String, port: Int) async -> String {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(exactly: port) ?? 0) else { return "" }
        return await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let lock = NSLock(); var done = false
            func finish(_ s: String) {
                lock.lock(); let already = done; done = true; lock.unlock()
                if already { return }
                conn.cancel()
                cont.resume(returning: String(s.prefix(200)))
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 512) { data, _, _, _ in
                        let banner = data.flatMap { String(data: $0, encoding: .utf8) }?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        finish(banner)
                    }
                case .failed, .cancelled:
                    finish("")
                default:
                    break
                }
            }
            conn.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { finish("") }
        }
    }

    @ViewBuilder
    private func fingerprintRow(key: String, value: String) -> some View {
        let row = HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconForKey(key))
                .foregroundStyle(.blue)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(key).font(.caption.bold()).foregroundStyle(.secondary)
                Text(value).font(.subheadline).textSelection(.enabled)
            }
            Spacer()
        }
        .padding(.vertical, 4)

        // Only the three IP-bearing keys get a host context menu — others
        // (HTTP Server, OS Guess, etc.) wouldn't make sense to right-click as hosts.
        let isHost = key == "IPv4 Address" || key == "IPv6 Address" || key == "Reverse DNS"
        if isHost && !value.isEmpty {
            row.hostMenu(value)
        } else {
            row
        }
    }

    private func iconForKey(_ key: String) -> String {
        switch key {
        case _ where key.contains("IPv4"): return "4.circle"
        case _ where key.contains("IPv6"): return "6.circle"
        case _ where key.contains("HTTP"): return "globe"
        case _ where key.contains("SSH"):  return "terminal"
        case _ where key.contains("OS"):   return "desktopcomputer"
        case _ where key.contains("DNS"):  return "magnifyingglass"
        case _ where key.contains("Server"): return "server.rack"
        default: return "info.circle"
        }
    }
}
