// NetworkUtilities.swift
// SNAP — Advanced Network Analysis Platform for macOS
// Created by Sevag Bardakjian
// Copyright © 2025-2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import Foundation
import Network
import Darwin
import SystemConfiguration

// MARK: - Shell Runner
enum Shell {
    /// Run a command and return combined stdout+stderr.
    ///
    /// Hardened against two long-standing pitfalls:
    ///   • **Pipe-buffer deadlock** — the old implementation called
    ///     `waitUntilExit()` *before* reading the pipe, so a child that wrote
    ///     more than the ~64 KB pipe buffer would block on write while we
    ///     blocked on wait, hanging forever. We now drain the pipe to EOF
    ///     first (which only completes once the child closes it), then wait.
    ///   • **Runaway children** — a `timeout` watchdog terminates a process
    ///     that overruns, so a wedged tool can't hang the app indefinitely.
    ///
    /// With `stopsOnCancel`, cancelling the calling task terminates the
    /// process and returns what it printed so far (used by Stop buttons).
    /// Off by default, so callers that never expected a cut-short result
    /// keep getting the whole output.
    static func run(_ command: String, args: [String] = [], timeout: TimeInterval = 60,
                    stopsOnCancel: Bool = false) async -> String {
        // Shared by the worker below and the cancellation handler
        final class Running: @unchecked Sendable {
            let lock = NSLock()
            let task = Process()
            var cancelled = false
        }
        let running = Running()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let task = running.task
                    task.executableURL = URL(fileURLWithPath: command)
                    task.arguments = args
                    let pipe = Pipe()
                    task.standardOutput = pipe
                    task.standardError  = pipe

                    let lock = NSLock()
                    var finished = false
                    func finish(_ s: String) {
                        lock.lock(); let already = finished; finished = true; lock.unlock()
                        if !already { cont.resume(returning: s) }
                    }

                    // Holding the lock across run() means a cancel either lands
                    // before it (and nothing starts) or after (and terminates it)
                    running.lock.lock()
                    if stopsOnCancel && running.cancelled {
                        running.lock.unlock()
                        finish("")
                        return
                    }
                    do {
                        try task.run()
                    } catch {
                        running.lock.unlock()
                        finish("Error: \(error.localizedDescription)")
                        return
                    }
                    running.lock.unlock()

                    // Watchdog: terminate a process that overruns the timeout.
                    // Terminating closes the pipe, which unblocks the read below.
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                        if task.isRunning { task.terminate() }
                    }

                    // Drain to EOF *before* waiting — prevents the >64 KB
                    // pipe-buffer deadlock. Runs on this background thread, so the
                    // async caller is never blocked.
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    task.waitUntilExit()
                    finish(String(data: data, encoding: .utf8) ?? "")
                }
            }
        } onCancel: {
            guard stopsOnCancel else { return }
            running.lock.lock()
            running.cancelled = true
            if running.task.isRunning { running.task.terminate() }
            running.lock.unlock()
        }
    }

    /// Runs `command` and hands each output line (stdout and stderr merged)
    /// to `onLine` on the main thread, in order, then calls `onFinish` once
    /// after the last line.
    static func stream(_ command: String, args: [String] = [], onLine: @escaping (String) -> Void, onFinish: @escaping () -> Void) -> Process {
        stream(command, args: args, onLines: { lines in lines.forEach(onLine) }, onFinish: onFinish)
    }

    /// Like `stream(_:args:onLine:onFinish:)`, but lines that arrive while the
    /// main thread is busy are handed over together in one call, so a fast
    /// producer (tcpdump on a busy link) costs one main-thread update per
    /// batch instead of one per line. `minimumInterval` adds a short wait
    /// before each batch to collect more lines.
    static func stream(_ command: String, args: [String] = [], minimumInterval: TimeInterval = 0,
                       onLines: @escaping ([String]) -> Void, onFinish: @escaping () -> Void) -> Process {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: command)
        task.arguments = args
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError  = pipe

        // The pipe reader and the exit handler run on different threads, so
        // every piece of shared state lives behind one lock.
        let state = StreamLineBuffer(minimumInterval: minimumInterval, onLines: onLines, onFinish: onFinish)

        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                state.endOfOutput()
            } else {
                state.append(data)
            }
        }

        let reader = pipe.fileHandleForReading
        task.terminationHandler = { _ in
            state.processExited()
            // Normally the pipe reaches end-of-file right after the exit. If
            // something else still holds it open, finish anyway after a
            // moment so the tool never stays stuck on "running".
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if state.needsEndOfOutput {
                    reader.readabilityHandler = nil
                    state.endOfOutput()
                }
            }
        }

        do {
            try task.run()
        } catch {
            // Returned unlaunched; callers must guard isRunning before terminate()
            pipe.fileHandleForReading.readabilityHandler = nil
            state.endOfOutput()
            state.processExited()
        }
        return task
    }
}

/// The partial-line buffer behind `Shell.stream`. The pipe reader and the
/// process-exit handler both touch it, from different threads, so all of
/// its state is guarded by one lock. Lines go to the main thread in the
/// order they were read, and the finish call always comes after the last
/// line, once the output has ended and the process has exited.
final class StreamLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var pending: [String] = []
    private var deliveryScheduled = false
    private var outputEnded = false
    private var exited = false
    private var finishPending = false
    private var finishDelivered = false
    private let minimumInterval: TimeInterval
    private let onLines: ([String]) -> Void
    private let onFinish: () -> Void

    init(minimumInterval: TimeInterval = 0, onLines: @escaping ([String]) -> Void, onFinish: @escaping () -> Void) {
        self.minimumInterval = minimumInterval
        self.onLines = onLines
        self.onFinish = onFinish
    }

    /// New bytes from the pipe: every complete line is queued for delivery.
    func append(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        guard !outputEnded else { return }
        buffer.append(data)
        while let newline = buffer.range(of: Data([0x0A])) { // 0x0A = '\n'
            let lineData = buffer[buffer.startIndex..<newline.lowerBound]
            buffer.removeSubrange(buffer.startIndex...newline.lowerBound)
            if let line = String(data: lineData, encoding: .utf8), !line.isEmpty {
                pending.append(line)
            }
        }
        scheduleDelivery()
    }

    /// The pipe hit end-of-file: a last line with no newline is delivered too.
    func endOfOutput() {
        lock.lock(); defer { lock.unlock() }
        guard !outputEnded else { return }
        outputEnded = true
        if !buffer.isEmpty, let remaining = String(data: buffer, encoding: .utf8) {
            pending.append(remaining)
        }
        buffer.removeAll()
        if exited { finishPending = true }
        scheduleDelivery()
    }

    func processExited() {
        lock.lock(); defer { lock.unlock() }
        guard !exited else { return }
        exited = true
        if outputEnded { finishPending = true }
        scheduleDelivery()
    }

    /// The process has exited but the pipe hasn't ended yet.
    var needsEndOfOutput: Bool {
        lock.lock(); defer { lock.unlock() }
        return !outputEnded
    }

    /// Caller holds the lock.
    private func scheduleDelivery() {
        guard !deliveryScheduled, !pending.isEmpty || (finishPending && !finishDelivered) else { return }
        deliveryScheduled = true
        if minimumInterval > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + minimumInterval) { self.deliver() }
        } else {
            DispatchQueue.main.async { self.deliver() }
        }
    }

    /// Runs on the main thread: hands over everything queued so far.
    private func deliver() {
        lock.lock()
        let lines = pending
        pending.removeAll()
        let finish = finishPending && !finishDelivered
        if finish { finishDelivered = true }
        deliveryScheduled = false
        lock.unlock()

        if !lines.isEmpty { onLines(lines) }
        if finish {
            onFinish()
        } else {
            // Lines can arrive while onLines runs; pick them up next time
            lock.lock(); scheduleDelivery(); lock.unlock()
        }
    }
}

// MARK: - Route Info (native, replaces `netstat -rn` parsing)

/// Default-route information read straight from `SCDynamicStore` instead of
/// shelling out to `netstat -rn -f inet` and string-parsing the "default"
/// line. The dynamic store's `State:/Network/Global/IPv4` dictionary exposes
/// the primary service's `Router` (default gateway) and `PrimaryInterface`
/// (e.g. "en0") directly — synchronous, allocation-light, and not subject to
/// CLI output-format drift.
enum RouteInfo {
    /// (gateway IP, primary interface name) for the default IPv4 route.
    static func defaultIPv4() -> (gateway: String?, interface: String?) {
        guard let store = SCDynamicStoreCreate(nil, "com.sevagbardakjian.snap.route" as CFString, nil, nil),
              let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else { return (nil, nil) }
        return (global["Router"] as? String, global["PrimaryInterface"] as? String)
    }

    /// Default IPv4 gateway address, or nil if there's no default route.
    static func defaultGateway() -> String? { defaultIPv4().gateway }

    /// Interface name carrying the default IPv4 route (e.g. "en0").
    static func defaultInterface() -> String? { defaultIPv4().interface }
}

// MARK: - Interface counters (64-bit)

/// One interface's counters, read from the kernel's 64-bit `if_data64`.
struct InterfaceCounterReading: Equatable {
    let name: String
    let flags: UInt32
    let mtu: Int
    let traffic: InterfaceTrafficCounters

    var isUp: Bool {
        (flags & UInt32(IFF_UP)) != 0 && (flags & UInt32(IFF_RUNNING)) != 0
    }
}

/// Traffic counters from `sysctl` NET_RT_IFLIST2. The `if_data` that
/// `getifaddrs` returns holds 32-bit byte counts, which wrap every 4 GiB.
/// Every live rate and total in SNAP reads its counters here.
enum InterfaceCounters {
    /// Every interface, in kernel index order. Empty if the sysctl fails.
    static func readAll() -> [InterfaceCounterReading] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        // The table can grow between the size query and the read, so retry.
        for _ in 0..<3 {
            var len = 0
            guard sysctl(&mib, u_int(mib.count), nil, &len, nil, 0) == 0, len > 0 else { return [] }
            len += 512
            var buf = [UInt8](repeating: 0, count: len)
            let rc = buf.withUnsafeMutableBytes { raw in
                sysctl(&mib, u_int(mib.count), raw.baseAddress, &len, nil, 0)
            }
            if rc == 0 {
                return buf.withUnsafeBytes { raw in
                    parse(UnsafeRawBufferPointer(rebasing: raw[0..<min(len, raw.count)]))
                }
            }
            if errno != ENOMEM { return [] }
        }
        return []
    }

    /// One interface's reading, or nil if it doesn't exist.
    static func read(_ name: String) -> InterfaceCounterReading? {
        readAll().first { $0.name == name }
    }

    /// Received and sent byte totals for one interface.
    static func bytes(_ name: String) -> (rx: UInt64, tx: UInt64)? {
        read(name).map { ($0.traffic.rxBytes, $0.traffic.txBytes) }
    }

    /// Bytes counted between two readings, or nil when the counter went
    /// backwards. A 64-bit counter doesn't wrap in practice, so going
    /// backwards means the interface's counters were reset.
    static func delta(_ old: UInt64, _ new: UInt64) -> UInt64? {
        new >= old ? new - old : nil
    }

    /// Parses a NET_RT_IFLIST2 buffer. Only RTM_IFINFO2 messages carry
    /// counters. The interface name comes from the sockaddr_dl that follows
    /// each message header.
    static func parse(_ buf: UnsafeRawBufferPointer) -> [InterfaceCounterReading] {
        let headerSize = MemoryLayout<if_msghdr2>.size
        var out: [InterfaceCounterReading] = []
        var offset = 0
        while offset + 4 <= buf.count {
            let msgLen = Int(buf.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            guard msgLen > 0, offset + msgLen <= buf.count else { break }
            defer { offset += msgLen }
            let type = buf.load(fromByteOffset: offset + 3, as: UInt8.self)
            guard Int32(type) == RTM_IFINFO2, msgLen >= headerSize else { continue }

            let msg = buf.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
            var name: String?
            let sdl = offset + headerSize
            let end = offset + msgLen
            if (msg.ifm_addrs & RTA_IFP) != 0, sdl + 8 <= end {
                let nameLen = Int(buf[sdl + 5])
                if nameLen > 0, sdl + 8 + nameLen <= end {
                    name = String(decoding: UnsafeRawBufferPointer(rebasing: buf[(sdl + 8)..<(sdl + 8 + nameLen)]),
                                  as: UTF8.self)
                }
            }
            if name == nil {
                var nameBuf = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
                if if_indextoname(UInt32(msg.ifm_index), &nameBuf) != nil {
                    name = String(cString: nameBuf)
                }
            }
            guard let name, !name.isEmpty else { continue }

            let d = msg.ifm_data
            out.append(InterfaceCounterReading(
                name: name,
                flags: UInt32(bitPattern: msg.ifm_flags),
                mtu: Int(d.ifi_mtu),
                traffic: InterfaceTrafficCounters(
                    rxBytes:   d.ifi_ibytes,
                    txBytes:   d.ifi_obytes,
                    rxPackets: d.ifi_ipackets,
                    txPackets: d.ifi_opackets,
                    rxErrors:  UInt32(clamping: d.ifi_ierrors),
                    txErrors:  UInt32(clamping: d.ifi_oerrors),
                    rxDropped: UInt32(clamping: d.ifi_iqdrops)
                )
            ))
        }
        return out
    }
}

/// Turns successive counter readings into per-second rates for one
/// interface at a time. A sample is skipped (nil) when there's nothing to
/// compare against: the first reading, a change of interface, no time
/// passed, or a counter that went backwards (a reset). A missing reading
/// reads as 0 B/s.
struct InterfaceRateTracker {
    private(set) var interface: String?
    private var last: (rx: UInt64, tx: UInt64, at: Date)?

    mutating func reset() { last = nil }

    mutating func rate(interface: String, counters: (rx: UInt64, tx: UInt64)?,
                       at now: Date) -> (rx: Double, tx: Double)? {
        let previous = self.interface == interface ? last : nil
        self.interface = interface
        guard let c = counters else {
            last = nil
            return (0, 0)
        }
        last = (c.rx, c.tx, now)
        guard let p = previous else { return nil }
        let elapsed = now.timeIntervalSince(p.at)
        guard elapsed > 0,
              let rx = InterfaceCounters.delta(p.rx, c.rx),
              let tx = InterfaceCounters.delta(p.tx, c.tx) else { return nil }
        return (Double(rx) / elapsed, Double(tx) / elapsed)
    }
}

/// System DNS resolvers from `SCDynamicStore` instead of parsing
/// `scutil --dns`. `State:/Network/Global/DNS`'s `ServerAddresses` is the
/// effective global resolver list — the same set scutil reports.
enum DNSInfo {
    static func systemResolvers() -> [String] {
        guard let store = SCDynamicStoreCreate(nil, "com.sevagbardakjian.snap.dns" as CFString, nil, nil),
              let dns = SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString) as? [String: Any],
              let servers = dns["ServerAddresses"] as? [String]
        else { return [] }
        // De-dupe while preserving order.
        var seen = Set<String>()
        return servers.filter { seen.insert($0).inserted }
    }
}

/// Checks a reply from the public-IP service (api.ipify.org). A captive
/// portal, proxy or error page can answer instead, so only an HTTP 200 whose
/// body is a bare IP address counts. Returns the address, or nil.
enum PublicIPReply {
    static func address(from data: Data, response: URLResponse?) -> String? {
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 64,
              let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        var v4 = in_addr()
        var v6 = in6_addr()
        guard inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
        else { return nil }
        return text
    }
}

// MARK: - Network Info

enum InterfaceMediaType: String, Hashable {
    case ethernet = "Ethernet"
    case wifi     = "Wi-Fi"
    case vpn      = "VPN Tunnel"
    case loopback = "Loopback"
    case bridge   = "Bridge"
    case awdl     = "AirDrop / AWDL"
    case llw      = "Low-Latency WLAN"
    case ipsec    = "IPsec"
    case ppp      = "PPP"
    case other    = "Interface"

    var icon: String {
        switch self {
        case .ethernet: return "cable.connector"
        case .wifi:     return "wifi"
        case .vpn, .ipsec, .ppp: return "lock.shield"
        case .loopback: return "arrow.triangle.2.circlepath"
        case .bridge:   return "rectangle.connected.to.line.below"
        case .awdl, .llw: return "airplayaudio"
        case .other:    return "network"
        }
    }
}

struct IPv4Binding: Hashable {
    let ip: String
    let cidr: Int        // 0 when unknown
    var withCIDR: String { cidr > 0 ? "\(ip)/\(cidr)" : ip }
}

struct IPv6Binding: Hashable {
    let ip: String
    let scope: String    // "link-local", "unique-local", "global", "multicast"
}

struct InterfaceTrafficCounters: Hashable {
    let rxBytes: UInt64
    let txBytes: UInt64
    let rxPackets: UInt64
    let txPackets: UInt64
    let rxErrors: UInt32
    let txErrors: UInt32
    let rxDropped: UInt32
}

/// Lightweight per-second snapshot used by Interface Stats' live ticker.
/// Doesn't carry IP/MAC/media info — just the counters that change.
struct InterfaceLiveSnapshot: Hashable {
    let name: String
    let isUp: Bool
    let traffic: InterfaceTrafficCounters?
    let mtu: Int?
}

struct InterfaceInfo: Identifiable, Hashable {
    // Identity is the interface name. UUID-based identity made two
    // InterfaceInfo objects for the same interface (across refreshes)
    // unequal, which broke Table selection bindings.
    // Equality and hashing are the synthesized ones over every field, not
    // just the name: SwiftUI compares a view's inputs with ==, so a
    // name-only == made it skip redrawing the detail cards after a refresh.
    var id: String { name }
    var name: String
    var displayName: String

    // Legacy plain-string lists (kept so existing callers in SessionReporter etc. keep working)
    var ipv4: [String]
    var ipv6: [String]

    // Rich v1.2.4 fields
    var ipv4Bindings: [IPv4Binding] = []
    var ipv6Bindings: [IPv6Binding] = []
    var macAddress: String
    var isUp: Bool
    var flags: String

    var mediaType: InterfaceMediaType = .other
    var mtu: Int? = nil
    var linkSpeed: String? = nil      // e.g. "1 Gbps" / "Wi-Fi"
    var duplex: String? = nil         // "Full" / "Half"
    var carrier: Bool? = nil          // status: active vs inactive
    var traffic: InterfaceTrafficCounters? = nil
}

/// This Mac's host name, read without a network lookup.
/// `ProcessInfo.processInfo.hostName` goes through NSHost, which does a
/// reverse DNS lookup of every local address and waits for the answers, so
/// on a network with slow or broken DNS it can stall the main thread. This
/// reads the kernel's host name instead (what `hostname` prints), falling
/// back to the Bonjour name from Sharing settings.
enum LocalHostName {
    static func current() -> String {
        resolve(kernel: kernelHostName(),
                bonjour: SCDynamicStoreCopyLocalHostName(nil) as String?)
    }

    /// Picks the name to show. A missing or "localhost" kernel name falls
    /// back to the Bonjour name plus ".local".
    static func resolve(kernel: String?, bonjour: String?) -> String {
        let k = kernel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !k.isEmpty, k.lowercased() != "localhost" { return k }
        let b = bonjour?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !b.isEmpty { return b.lowercased().hasSuffix(".local") ? b : b + ".local" }
        return "localhost"
    }

    private static func kernelHostName() -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard gethostname(&buf, buf.count - 1) == 0 else { return nil }
        return String(cString: buf)
    }
}

class NetworkInfoProvider: ObservableObject {
    @Published var interfaces: [InterfaceInfo] = []
    @Published var externalIP: String = "Fetching..."
    @Published var hostname: String = LocalHostName.current()
    /// Interface that carries the current default IPv4 route. The InfoView
    /// uses this to badge the active row in the sidebar.
    @Published var activeRouteInterface: String? = nil

    init() { refresh() }

    func refresh() {
        Task { await fetchExternalIP() }
        // getInterfaces() shells out to `ifconfig -a` and `netstat -rn`. Running
        // it on the caller blocks the main thread and, when refresh() is invoked
        // during view creation (init) or an update, publishes `interfaces` /
        // `activeRouteInterface` from within that update — the "Publishing changes
        // from within view updates" runtime warning. Do the work off-main and
        // publish the results back on the main queue, off the update pass.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (ifaces, active) = Self.getInterfaces()
            DispatchQueue.main.async {
                guard let self else { return }
                self.interfaces = ifaces
                self.activeRouteInterface = active
            }
        }
    }

    // MARK: - One-shot interface enumeration
    //
    // We do exactly *one* getifaddrs walk and *one* ifconfig -a shell out per
    // refresh. The getifaddrs walk gives us IPs/netmasks/MAC/MTU/traffic
    // counters; ifconfig fills in media speed/duplex/carrier (macOS doesn't
    // expose those in a single syscall short of SIOCGIFMEDIA ioctl).

    /// Snapshot of just-traffic-counters for every interface. Cheap, one
    /// sysctl and no shell-outs. Use this for live per-second tickers
    /// where ifconfig / netstat data isn't needed.
    static func snapshotLive() -> [InterfaceLiveSnapshot] {
        InterfaceCounters.readAll().map {
            InterfaceLiveSnapshot(name: $0.name, isUp: $0.isUp,
                                  traffic: $0.traffic, mtu: $0.mtu)
        }
    }

    /// Full enumerator — `static` so other views (Interface Stats) can call
    /// it without going through an instance. Returns rich InterfaceInfo
    /// (getifaddrs + ifconfig media parse + default-route detection).
    static func getInterfaces() -> (ifaces: [InterfaceInfo], activeRoute: String?) {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return ([], nil) }
        defer { freeifaddrs(ifaddr) }

        // Aggregator keyed by interface name
        struct Acc {
            var ipv4: [IPv4Binding] = []
            var ipv6: [IPv6Binding] = []
            var mac: String = ""
            var mtu: Int? = nil
            var traffic: InterfaceTrafficCounters? = nil
            var flagBits: UInt32 = 0
        }
        var acc: [String: Acc] = [:]
        var order: [String] = []   // insertion-ordered for stable display
        let counters = Dictionary(InterfaceCounters.readAll().map { ($0.name, $0) },
                                  uniquingKeysWith: { first, _ in first })

        var cur = ifaddr
        while let c = cur {
            defer { cur = c.pointee.ifa_next }
            let name = String(cString: c.pointee.ifa_name)
            if acc[name] == nil {
                acc[name] = Acc()
                order.append(name)
            }
            acc[name]!.flagBits = c.pointee.ifa_flags
            // NULL ifa_addr is legal (some PPP/tunnel entries) — keep the
            // interface's name/flags but skip address parsing
            guard let sa = c.pointee.ifa_addr else { continue }
            let family = Int32(sa.pointee.sa_family)

            switch family {
            case AF_INET:
                var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
                let ip = String(cString: buf)
                var cidr = 0
                if let maskPtr = c.pointee.ifa_netmask {
                    let msin = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    let m = UInt32(bigEndian: msin.sin_addr.s_addr)
                    cidr = m.nonzeroBitCount
                }
                acc[name]!.ipv4.append(IPv4Binding(ip: ip, cidr: cidr))

            case AF_INET6:
                var sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN))
                var ip = String(cString: buf)
                // Strip the "%enX" scopeid suffix that link-local addresses carry.
                if let pct = ip.firstIndex(of: "%") {
                    ip = String(ip[..<pct])
                }
                acc[name]!.ipv6.append(IPv6Binding(ip: ip, scope: ipv6Scope(ip)))

            case AF_LINK:
                // sockaddr_dl is variable-length: sdl_data is *not* a fixed
                // 12-byte tuple in memory, the real length is sdl_len. The
                // Swift import treats sdl_data as a 12-byte tuple, so reading
                // past index 11 (e.g. nameLen=7 + MAC 6 = 13) crashed for
                // interface names like "bridge0". We bound reads by sdl_len
                // via the raw pointer instead.
                let raw = UnsafeRawPointer(sa)
                let sdlLen  = Int(raw.load(fromByteOffset: 0, as: UInt8.self))
                let nameLen = Int(raw.load(fromByteOffset: 5, as: UInt8.self))
                let alen    = Int(raw.load(fromByteOffset: 6, as: UInt8.self))
                if alen == 6, 8 + nameLen + 6 <= sdlLen {
                    var bytes: [UInt8] = []
                    for i in 0..<6 {
                        bytes.append(raw.load(fromByteOffset: 8 + nameLen + i, as: UInt8.self))
                    }
                    acc[name]!.mac = bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
                }
                // MTU and 64-bit counters come from the sysctl read above.
                if let r = counters[name] {
                    acc[name]!.mtu = r.mtu
                    acc[name]!.traffic = r.traffic
                }
            default:
                break
            }
        }

        // Pull media (speed/duplex/carrier) from one ifconfig -a parse.
        let mediaInfo = parseIfconfigMediaAll()

        // Default-route interface (from "netstat -rn -f inet")
        let activeRoute = defaultRouteInterface()

        var results: [InterfaceInfo] = []
        for name in order {
            guard let a = acc[name] else { continue }
            // Filter only obviously-noisy interfaces. Keep utun (real VPN
            // tunnels) so the user can see them — the old code's
            // "utun unless we have < 5 interfaces" rule was confusing.
            if name.hasPrefix("gif") || name.hasPrefix("stf") || name.hasPrefix("anpi") {
                continue
            }
            let media = mediaInfo[name]
            let mtype = inferMediaType(name: name, mediaLine: media?.mediaLine)
            let ipv4Strings = a.ipv4.map { $0.ip }
            let ipv6Strings = a.ipv6.map { $0.ip }
            let info = InterfaceInfo(
                name: name,
                displayName: friendlyName(name),
                ipv4: ipv4Strings,
                ipv6: ipv6Strings,
                ipv4Bindings: a.ipv4,
                ipv6Bindings: a.ipv6,
                macAddress: a.mac.isEmpty ? "—" : a.mac,
                isUp: (a.flagBits & UInt32(IFF_UP)) != 0 && (a.flagBits & UInt32(IFF_RUNNING)) != 0,
                flags: formatFlags(a.flagBits),
                mediaType: mtype,
                mtu: a.mtu,
                linkSpeed: media?.linkSpeed,
                duplex: media?.duplex,
                carrier: media?.carrier,
                traffic: a.traffic
            )
            results.append(info)
        }
        return (results, activeRoute)
    }

    // MARK: Helpers

    private static func friendlyName(_ ifname: String) -> String {
        if ifname == "en0" { return "Primary (en0)" }
        if ifname.hasPrefix("en")     { return "Ethernet / Wi-Fi (\(ifname))" }
        if ifname.hasPrefix("lo")     { return "Loopback (\(ifname))" }
        if ifname.hasPrefix("utun")   { return "VPN Tunnel (\(ifname))" }
        if ifname.hasPrefix("ipsec")  { return "IPsec Tunnel (\(ifname))" }
        if ifname.hasPrefix("ppp")    { return "PPP (\(ifname))" }
        if ifname.hasPrefix("awdl")   { return "AirDrop (\(ifname))" }
        if ifname.hasPrefix("llw")    { return "Low-Latency WLAN (\(ifname))" }
        if ifname.hasPrefix("bridge") { return "Bridge (\(ifname))" }
        return ifname
    }

    private static func inferMediaType(name: String, mediaLine: String?) -> InterfaceMediaType {
        if name.hasPrefix("utun")   { return .vpn }
        if name.hasPrefix("ipsec")  { return .ipsec }
        if name.hasPrefix("ppp")    { return .ppp }
        if name.hasPrefix("lo")     { return .loopback }
        if name.hasPrefix("awdl")   { return .awdl }
        if name.hasPrefix("llw")    { return .llw }
        if name.hasPrefix("bridge") { return .bridge }
        if name.hasPrefix("en") {
            // Refined by the media line — wifi line says e.g. "autoselect"
            // with no parens; ethernet says "(1000baseT <full-duplex>)".
            if let line = mediaLine?.lowercased() {
                if line.contains("base") || line.contains("twistedpair") {
                    return .ethernet
                }
            }
            return .wifi
        }
        return .other
    }

    private static func ipv6Scope(_ ip: String) -> String {
        let lower = ip.lowercased()
        if lower.hasPrefix("fe8") || lower.hasPrefix("fe9") ||
           lower.hasPrefix("fea") || lower.hasPrefix("feb") { return "link-local" }
        if lower.hasPrefix("fc") || lower.hasPrefix("fd")   { return "unique-local" }
        if lower.hasPrefix("ff")                            { return "multicast" }
        if lower == "::1"                                   { return "loopback" }
        return "global"
    }

    private static func formatFlags(_ raw: UInt32) -> String {
        var out: [String] = []
        if (raw & UInt32(IFF_UP))        != 0 { out.append("UP") }
        if (raw & UInt32(IFF_RUNNING))   != 0 { out.append("RUNNING") }
        if (raw & UInt32(IFF_BROADCAST)) != 0 { out.append("BROADCAST") }
        if (raw & UInt32(IFF_MULTICAST)) != 0 { out.append("MULTICAST") }
        if (raw & UInt32(IFF_LOOPBACK))  != 0 { out.append("LOOPBACK") }
        if (raw & UInt32(IFF_POINTOPOINT)) != 0 { out.append("POINTTOPOINT") }
        if (raw & UInt32(IFF_PROMISC))   != 0 { out.append("PROMISC") }
        return out.joined(separator: " ")
    }

    private static func defaultRouteInterface() -> String? {
        RouteInfo.defaultInterface()
    }

    // MARK: ifconfig parsing for media speed / duplex / carrier

    fileprivate struct IfconfigMedia {
        let mediaLine: String?  // raw "(1000baseT <full-duplex>)" content
        let linkSpeed: String?
        let duplex: String?
        let carrier: Bool?
    }

    /// Runs `/sbin/ifconfig -a` once and parses every per-interface block
    /// for "media:" and "status:" lines.
    fileprivate static func parseIfconfigMediaAll() -> [String: IfconfigMedia] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        task.arguments = ["-a"]
        let pipe = Pipe()
        task.standardOutput = pipe
        do { try task.run() } catch { return [:] }
        // Drain the pipe before waiting — `ifconfig -a` can exceed the pipe
        // buffer on hosts with many interfaces (see Shell.run)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let s = String(data: data, encoding: .utf8) else { return [:] }

        var result: [String: IfconfigMedia] = [:]
        var currentName: String? = nil
        var currentMediaLine: String? = nil
        var currentSpeed: String? = nil
        var currentDuplex: String? = nil
        var currentCarrier: Bool? = nil

        func flush() {
            if let name = currentName {
                result[name] = IfconfigMedia(
                    mediaLine: currentMediaLine,
                    linkSpeed: currentSpeed,
                    duplex: currentDuplex,
                    carrier: currentCarrier
                )
            }
            currentName = nil; currentMediaLine = nil
            currentSpeed = nil; currentDuplex = nil; currentCarrier = nil
        }

        for raw in s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            // Interface header lines start at column 0 and look like
            // "en0: flags=...". Indented lines belong to the previous header.
            if !raw.isEmpty, raw.first?.isWhitespace == false,
               let colon = raw.firstIndex(of: ":"), colon > raw.startIndex {
                flush()
                currentName = String(raw[..<colon])
                continue
            }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("media:") {
                let after = trimmed.dropFirst("media:".count).trimmingCharacters(in: .whitespaces)
                // Capture "(1000baseT <full-duplex>)" content if present
                if let open = after.firstIndex(of: "("),
                   let close = after.firstIndex(of: ")"),
                   open < close {
                    let inner = String(after[after.index(after: open)..<close])
                    currentMediaLine = inner
                    let (speed, duplex) = parseMediaInner(inner)
                    currentSpeed = speed
                    currentDuplex = duplex
                } else {
                    currentMediaLine = after.isEmpty ? nil : after
                }
            } else if trimmed.hasPrefix("status:") {
                let after = trimmed.dropFirst("status:".count).trimmingCharacters(in: .whitespaces).lowercased()
                currentCarrier = (after == "active")
            }
        }
        flush()
        return result
    }

    private static func parseMediaInner(_ inner: String) -> (speed: String?, duplex: String?) {
        // inner looks like "1000baseT <full-duplex>" or "autoselect <full-duplex>"
        let lower = inner.lowercased()
        let speed: String?
        switch true {
        case lower.contains("100gbase"):  speed = "100 Gbps"
        case lower.contains("40gbase"):   speed = "40 Gbps"
        case lower.contains("25gbase"):   speed = "25 Gbps"
        case lower.contains("10gbase"):   speed = "10 Gbps"
        case lower.contains("5000base"), lower.contains("5gbase"):
                                          speed = "5 Gbps"
        case lower.contains("2500base"), lower.contains("2.5gbase"):
                                          speed = "2.5 Gbps"
        case lower.contains("1000base"):  speed = "1 Gbps"
        case lower.contains("100base"):   speed = "100 Mbps"
        case lower.contains("10base"):    speed = "10 Mbps"
        default:                          speed = nil
        }
        let duplex: String?
        if lower.contains("full-duplex") { duplex = "Full" }
        else if lower.contains("half-duplex") { duplex = "Half" }
        else { duplex = nil }
        return (speed, duplex)
    }

    @MainActor
    private func fetchExternalIP() async {
        guard let url = URL(string: "https://api.ipify.org") else { return }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            externalIP = PublicIPReply.address(from: data, response: response) ?? "Unavailable"
        } catch {
            externalIP = "Unavailable"
        }
    }
}

// MARK: - DHCP lease helper (used by InfoView's per-interface card)

struct DHCPLeaseInfo: Hashable {
    let serverIdentifier: String?
    let router:           String?
    let subnetMask:       String?
    let leaseSeconds:     Int?
    let renewalSeconds:   Int?
    let rebindingSeconds: Int?
    let dnsServers:       [String]
    let domainName:       String?
    let leaseExpires:     Date?
}

/// One `ipconfig getpacket <iface>` reply, parsed. Shared by the DHCP Lease
/// tool and Network Info so both read the output the same way.
struct DHCPPacket: Hashable {
    var yiaddr:           String? = nil
    var serverIdentifier: String? = nil
    var router:           String? = nil
    var subnetMask:       String? = nil
    var domainName:       String? = nil
    var dnsServers:       [String] = []
    var leaseSeconds:     Int? = nil
    var renewalSeconds:   Int? = nil
    var rebindingSeconds: Int? = nil

    /// Parses `ipconfig getpacket` output. Returns nil when the interface has
    /// no lease. macOS then prints an error line such as
    /// "ipconfig_get_packet(en4) failed: not found" or "... interface doesn't
    /// exist" (older systems printed nothing, "<none>" or "not bound").
    static func parse(_ raw: String) -> DHCPPacket? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if trimmed.isEmpty
            || trimmed == "<none>"
            || lower.contains("not bound")
            || lower.contains("no such")
            || lower.contains("failed:") { return nil }

        var p = DHCPPacket()
        for line in trimmed.split(separator: "\n").map(String.init) {
            let t = line.trimmingCharacters(in: .whitespaces)
            // Header lines look like "yiaddr = 192.0.2.10".
            if p.yiaddr == nil, let v = headerValue(t, key: "yiaddr") {
                p.yiaddr = v
                continue
            }
            // Option lines look like "lease_time (uint32): 0x15180".
            guard let (key, value) = optionLine(t) else { continue }
            switch key {
            case "server_identifier":       p.serverIdentifier = value.isEmpty ? nil : value
            case "router":                  p.router = ipList(value).first
            case "subnet_mask":             p.subnetMask = value.isEmpty ? nil : value
            case "domain_name":             p.domainName = value.isEmpty ? nil : value
            case "domain_name_server":      p.dnsServers = ipList(value)
            case "lease_time":              p.leaseSeconds = seconds(value)
            case "renewal_t1_time_value":   p.renewalSeconds = seconds(value)
            case "rebinding_t2_time_value": p.rebindingSeconds = seconds(value)
            default: break
            }
        }
        // A reply with none of the useful fields isn't a lease.
        if p.serverIdentifier == nil && p.router == nil && p.dnsServers.isEmpty && p.leaseSeconds == nil {
            return nil
        }
        return p
    }

    /// Reads a time value. macOS prints these in hex ("0x15180"); older
    /// output and other tools use plain decimal ("86400").
    static func seconds(_ value: String) -> Int? {
        guard let token = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return nil }
        if token.hasPrefix("0x") || token.hasPrefix("0X") {
            return Int(token.dropFirst(2), radix: 16)
        }
        return Int(token)
    }

    /// Splits an address list such as "{192.0.2.1, 192.0.2.2}" into plain
    /// addresses, dropping the curly braces macOS puts around it.
    static func ipList(_ value: String) -> [String] {
        value.replacingOccurrences(of: "{", with: "")
            .replacingOccurrences(of: "}", with: "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// "key (type): value" to (key, value). The value may be empty.
    private static func optionLine(_ t: String) -> (String, String)? {
        guard let open = t.firstIndex(of: "("),
              let close = t[open...].firstIndex(of: ")") else { return nil }
        let after = t[t.index(after: close)...]
        guard after.first == ":" else { return nil }
        let key = t[..<open].trimmingCharacters(in: .whitespaces)
        return (key, after.dropFirst().trimmingCharacters(in: .whitespaces))
    }

    /// "key = value" to value, or nil if the line is another key or empty.
    private static func headerValue(_ t: String, key: String) -> String? {
        guard t.hasPrefix(key), let eq = t.firstIndex(of: "=") else { return nil }
        guard t[..<eq].trimmingCharacters(in: .whitespaces) == key else { return nil }
        let v = t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? nil : v
    }
}

enum DHCPHelper {
    /// Returns a parsed lease for `iface`, or nil if the interface isn't
    /// DHCP-bound (e.g. statically configured, loopback, VPN tunnel).
    static func fetchLease(iface: String) async -> DHCPLeaseInfo? {
        let raw = await Shell.run("/usr/sbin/ipconfig", args: ["getpacket", iface])
        guard let p = DHCPPacket.parse(raw) else { return nil }
        return DHCPLeaseInfo(
            serverIdentifier: p.serverIdentifier, router: p.router, subnetMask: p.subnetMask,
            leaseSeconds: p.leaseSeconds, renewalSeconds: p.renewalSeconds, rebindingSeconds: p.rebindingSeconds,
            dnsServers: p.dnsServers, domainName: p.domainName,
            leaseExpires: leaseExpiry(iface: iface, leaseSeconds: p.leaseSeconds)
        )
    }

    /// When the lease on `iface` runs out, from the system's DHCP state in
    /// `SCDynamicStore` (readable without root, unlike the lease files in
    /// /var/db/dhcpclient). Nil when macOS doesn't report it.
    static func leaseExpiry(iface: String, leaseSeconds: Int?) -> Date? {
        guard let store = SCDynamicStoreCreate(nil, "com.sevagbardakjian.snap.dhcp" as CFString, nil, nil),
              let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/[^/]+/DHCP" as CFString) as? [String]
        else { return nil }
        for key in keys {
            let service = String(key.dropLast("/DHCP".count))
            let ipv4 = SCDynamicStoreCopyValue(store, "\(service)/IPv4" as CFString) as? [String: Any]
            guard ipv4?["InterfaceName"] as? String == iface,
                  let dhcp = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
            else { continue }
            return expiry(fromDHCPState: dhcp, leaseSeconds: leaseSeconds)
        }
        return nil
    }

    /// Picks the expiry out of a service's DHCP state: the reported
    /// expiration time, or else the start time plus the lease length.
    static func expiry(fromDHCPState dhcp: [String: Any], leaseSeconds: Int?) -> Date? {
        if let end = dhcp["LeaseExpirationTime"] as? Date { return end }
        if let start = dhcp["LeaseStartTime"] as? Date, let t = leaseSeconds {
            return start.addingTimeInterval(TimeInterval(t))
        }
        return nil
    }

    /// Which lease the DHCP Lease tool shows: keep the current pick if it
    /// still has a lease, else the primary interface's, else the first one.
    static func leaseToShow(current: String?, available: [String], primary: String?) -> String? {
        if let c = current, available.contains(c) { return c }
        if let p = primary, available.contains(p) { return p }
        return available.first
    }
}

// MARK: - Subnet Calculator
struct SubnetInfo {
    let address: String
    let cidr: Int
    var networkAddress: String = ""
    var broadcastAddress: String = ""
    var subnetMask: String = ""
    var wildcardMask: String = ""
    var firstHost: String = ""
    var lastHost: String = ""
    var totalHosts: Int = 0
    var usableHosts: Int = 0
    var ipClass: String = ""
    var isPrivate: Bool = false
    var addressType: String = ""
    var binaryMask: String = ""
}

/// Why the Subnet Calculator can't show results for what was typed.
enum SubnetInputError: Error, Equatable {
    case invalidAddress
    case invalidMask

    var message: String {
        switch self {
        case .invalidAddress:
            return "Enter an IPv4 address such as 192.168.1.10. Each of the four numbers must be 0 to 255."
        case .invalidMask:
            return "That isn't a valid subnet mask. Masks are a run of 255s followed by lower numbers, like 255.255.255.0."
        }
    }
}

class SubnetCalculator {
    /// Strict dotted-quad parse: exactly four decimal numbers, each 0 to 255.
    /// (A plain split + compactMap let "1.2.x.3.4" and "1..2.3.4" through.)
    static func parseIPv4(_ text: String) -> UInt32? {
        let parts = text.trimmingCharacters(in: .whitespaces)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard (1...3).contains(part.count),
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let octet = UInt32(part), octet <= 255 else { return nil }
            value = (value << 8) | octet
        }
        return value
    }

    /// Prefix length for a dotted mask, or nil when it isn't a valid mask
    /// (octets over 255, or bits that aren't contiguous like 255.0.255.0).
    static func prefixLength(fromMask text: String) -> Int? {
        guard let mask = parseIPv4(text) else { return nil }
        // A contiguous mask inverted is 0...01...1, so adding 1 clears every set bit
        let inverted = ~mask
        guard inverted & (inverted &+ 1) == 0 else { return nil }
        return mask.nonzeroBitCount
    }

    /// Validate what was typed, then calculate. `mask` is the Subnet Mask
    /// field in mask mode, or nil in CIDR mode (then `cidr` is used).
    static func evaluate(ip: String, mask: String?, cidr: Int) -> Result<SubnetInfo, SubnetInputError> {
        guard parseIPv4(ip) != nil else { return .failure(.invalidAddress) }
        var prefix = cidr
        if let mask {
            guard let p = prefixLength(fromMask: mask) else { return .failure(.invalidMask) }
            prefix = p
        }
        guard let info = calculate(ip: ip, cidr: prefix) else { return .failure(.invalidAddress) }
        return .success(info)
    }

    /// Plain-English label for the special-purpose ranges (RFC 6890);
    /// anything not listed is "Public".
    static func addressType(_ ip: UInt32) -> String {
        func inRange(_ base: UInt32, _ prefix: Int) -> Bool {
            let mask: UInt32 = prefix == 0 ? 0 : (0xFFFFFFFF << (32 - prefix))
            return ip & mask == base
        }
        if ip == 0xFFFFFFFF                            { return "Broadcast" }
        if inRange(0x0A000000, 8) || inRange(0xAC100000, 12) ||
           inRange(0xC0A80000, 16)                     { return "Private (RFC 1918)" }
        if inRange(0x64400000, 10)                     { return "Carrier-grade NAT (RFC 6598)" }
        if inRange(0x7F000000, 8)                      { return "Loopback" }
        if inRange(0xA9FE0000, 16)                     { return "Link-local" }
        if inRange(0xE0000000, 4)                      { return "Multicast" }
        if inRange(0x00000000, 8)                      { return "Reserved (this network)" }
        if inRange(0xC0000200, 24) || inRange(0xC6336400, 24) ||
           inRange(0xCB007100, 24)                     { return "Documentation (RFC 5737)" }
        if inRange(0xC6120000, 15)                     { return "Benchmarking (RFC 2544)" }
        if inRange(0xC0000000, 24)                     { return "Reserved (IETF protocol assignments)" }
        if inRange(0xF0000000, 4)                      { return "Reserved" }
        return "Public"
    }

    static func calculate(ip: String, cidr: Int) -> SubnetInfo? {
        guard cidr >= 0 && cidr <= 32 else { return nil }
        guard let ipInt = parseIPv4(ip) else { return nil }

        let maskInt: UInt32 = cidr == 0 ? 0 : (0xFFFFFFFF << (32 - cidr))
        let netInt  = ipInt & maskInt
        let bcastInt = netInt | (~maskInt)
        let wildInt  = ~maskInt

        func toIP(_ v: UInt32) -> String {
            "\((v >> 24) & 0xFF).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)"
        }

        let total = cidr >= 32 ? 1 : Int(UInt64(bcastInt - netInt) + 1)
        // RFC 3021: /31 has 2 usable hosts; /32 is a single host route
        let usable = cidr >= 31 ? total : max(0, total - 2)

        let maskStr = toIP(maskInt)
        let binary = (0..<32).map { i -> Character in
            let bit = (maskInt >> (31 - i)) & 1
            return bit == 1 ? "1" : "0"
        }
        let binaryGroups = stride(from: 0, to: 32, by: 8).map { String(binary[$0..<($0+8)]) }.joined(separator: ".")

        // Classified by the address typed, not the network: a short prefix
        // like 10.1.2.3/4 has network 0.0.0.0, which isn't what was asked about
        let typeLabel = Self.addressType(ipInt)
        let isPrivate = typeLabel == "Private (RFC 1918)"

        let ipClass: String
        switch (ipInt >> 24) & 0xFF {
        case 0...127:   ipClass = "A"
        case 128...191: ipClass = "B"
        case 192...223: ipClass = "C"
        case 224...239: ipClass = "D (Multicast)"
        default:        ipClass = "E (Reserved)"
        }

        return SubnetInfo(
            address: toIP(ipInt),
            cidr: cidr,
            networkAddress: toIP(netInt),
            broadcastAddress: toIP(bcastInt),
            subnetMask: maskStr,
            wildcardMask: toIP(wildInt),
            // /31 and /32 have no network/broadcast pair — netInt + 1 would
            // overflow at 255.255.255.255/32 and bcastInt - 1 at 0.0.0.0/32
            firstHost: toIP(cidr >= 31 ? netInt : netInt + 1),
            lastHost: toIP(cidr >= 31 ? bcastInt : bcastInt - 1),
            totalHosts: total,
            usableHosts: usable,
            ipClass: ipClass,
            isPrivate: isPrivate,
            addressType: typeLabel,
            binaryMask: binaryGroups
        )
    }
}

// MARK: - Wake-on-LAN
class WakeOnLANSender {
    enum SendResult: Equatable {
        case sent
        case invalidMAC
        case invalidAddress
        case sendFailed
    }

    /// The six bytes of a MAC written as aa:bb:cc:dd:ee:ff, aa-bb-cc-dd-ee-ff,
    /// aabb.ccdd.eeff or aabbccddeeff (any case), or nil if it isn't one.
    static func macBytes(_ mac: String) -> [UInt8]? {
        let trimmed = mac.trimmingCharacters(in: .whitespaces)
        let separators: Set<Character> = [":", "-", "."]
        let used = Set(trimmed.filter { separators.contains($0) })
        guard used.count <= 1 else { return nil }   // no mixing separators
        let hex = trimmed.filter { !separators.contains($0) }
        guard hex.count == 12, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        if let sep = used.first {
            // Separators must split the digits evenly: pairs for : and -, groups of four for .
            let size = sep == "." ? 4 : 2
            let groups = trimmed.split(separator: sep, omittingEmptySubsequences: false)
            guard groups.count == 12 / size, groups.allSatisfy({ $0.count == size }) else { return nil }
        }
        var bytes = [UInt8]()
        var idx = hex.startIndex
        for _ in 0..<6 {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        return bytes
    }

    /// Canonical lowercase colon form (aa:bb:cc:dd:ee:ff), or nil if invalid.
    static func normalizedMAC(_ mac: String) -> String? {
        macBytes(mac)?.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// UDP port 1 to 65535, or nil.
    static func parsePort(_ text: String) -> UInt16? {
        guard let p = UInt16(text.trimmingCharacters(in: .whitespaces)), p > 0 else { return nil }
        return p
    }

    /// Strict IPv4 parse. inet_addr turned anything unparseable into
    /// INADDR_NONE, which is 255.255.255.255, so typos silently broadcast.
    static func parseIPv4(_ text: String) -> in_addr? {
        var addr = in_addr()
        guard inet_pton(AF_INET, text.trimmingCharacters(in: .whitespaces), &addr) == 1 else { return nil }
        return addr
    }

    /// An IPv4 address a magic packet can be sent to. 0.0.0.0 (and the rest
    /// of 0.0.0.0/8) means "this host" and isn't a destination: the send
    /// went through without error but never reached the device.
    static func parseBroadcast(_ text: String) -> in_addr? {
        guard let addr = parseIPv4(text), UInt32(bigEndian: addr.s_addr) >> 24 != 0 else { return nil }
        return addr
    }

    static func send(mac: String, broadcastIP: String = "255.255.255.255", port: UInt16 = 9) -> SendResult {
        guard let macBytes = macBytes(mac) else { return .invalidMAC }
        guard let target = parseBroadcast(broadcastIP), port > 0 else { return .invalidAddress }

        // Magic packet: 6x 0xFF + 16x MAC
        var magic = [UInt8](repeating: 0xFF, count: 6)
        for _ in 0..<16 { magic += macBytes }

        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock != -1 else { return .sendFailed }
        defer { close(sock) }

        var broadcast: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = target

        let sent = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                sendto(sock, magic, magic.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return sent == magic.count ? .sent : .sendFailed
    }
}

// MARK: - Lists macOS can withhold

/// macOS 27 hides the ARP table and the socket list from tools started by
/// an app that isn't signed with a Developer ID: `arp` and `netstat` print
/// no entries (netstat keeps its headers), while the same commands in
/// Terminal list everything. Local Network and Location permission don't
/// change it. Release builds are Developer ID signed and get the full
/// lists; builds signed to run locally (built from source, CI) don't, and
/// fall back to launchd. These turn a list that still comes back empty into
/// a message instead of a blank table.
enum WithheldLists {
    /// No entries in `arp -an` output. A Mac on a network always has at
    /// least its router in the table, so with a router known this means
    /// macOS didn't share it.
    static func arpIsEmpty(_ output: String) -> Bool {
        !output.split(separator: "\n").contains { $0.contains(" at ") }
    }

    static let arpMessage = "macOS didn't give SNAP its ARP table (the devices this Mac has talked to on your network), and SNAP couldn't read it another way, so there's nothing to list. Sweeping won't change this. In Terminal, arp -an still shows it."
    static let macNote = "macOS didn't share MAC addresses with SNAP, so vendor names that come from them are missing. In Terminal, arp -an still shows them."
    static let connectionsLimitedNote = "macOS didn't give SNAP the full connection list, so this shows connections of apps running as you. System connections (owned by root) and recently closed ones aren't included."
    static let connectionsMessage = "macOS didn't give SNAP the connection list, and SNAP couldn't read it another way. In Terminal, netstat -an still shows it."

    /// `arp` with `args`. When SNAP's own run comes back empty on a network
    /// (macOS withheld the table), it's asked again through launchd.
    static func arp(_ args: [String], timeout: TimeInterval = 60) async -> String {
        await arp(args, timeout: timeout,
                  onNetwork: { RouteInfo.defaultGateway() != nil },
                  run: { a, t in await Shell.run("/usr/sbin/arp", args: a, timeout: t) },
                  viaLaunchd: { a in await Shell.runViaLaunchd("/usr/sbin/arp", args: a) })
    }

    /// The same, with the commands passed in (tests use fakes).
    static func arp(_ args: [String], timeout: TimeInterval,
                    onNetwork: () -> Bool,
                    run: (_ args: [String], _ timeout: TimeInterval) async -> String,
                    viaLaunchd: (_ args: [String]) async -> String?) async -> String {
        let direct = await run(args, timeout)
        guard arpIsEmpty(direct), onNetwork() else { return direct }
        // Looking up one address that isn't in the cache also prints no
        // entry. If the whole table has entries, macOS shared it and the
        // miss is real, so there's no need to ask launchd.
        let wholeTable = args.contains { $0.hasPrefix("-") && $0.contains("a") }
        if !wholeTable, !arpIsEmpty(await run(["-an"], min(timeout, 5))) { return direct }
        return await viaLaunchd(args) ?? direct
    }
}

// MARK: - Running a system tool through launchd (stopgap)

extension Shell {
    /// The only commands `runViaLaunchd` will run.
    static let launchdCommands: Set<String> = ["/usr/sbin/arp", "/usr/sbin/netstat"]

    /// Runs `command` as a one-off launchd job and returns what it printed,
    /// or nil if it couldn't run or didn't finish within `timeout`.
    ///
    /// For builds that aren't Developer ID signed, which macOS 27 doesn't
    /// give the ARP table and socket list (see `WithheldLists`): a job
    /// launchd starts isn't one of SNAP's own processes, and it gets the
    /// full list, as Terminal does. Release builds don't need it, since
    /// their own arp and netstat already list everything.
    ///
    /// The job is `launchctl submit`, which launchd would restart when it
    /// exits, so the job removes itself as its last step. That way it can't
    /// keep running even if SNAP quits mid-way; SNAP also removes it after.
    /// Paths are passed as arguments to the script, never pasted into it.
    /// `jobID` names the job (`com.sevagbardakjian.snap.list.<jobID>`);
    /// tests pass their own to check that exact job is gone afterwards.
    static func runViaLaunchd(_ command: String, args: [String], timeout: TimeInterval = 5,
                              jobID: String = UUID().uuidString) async -> String? {
        guard launchdCommands.contains(command) else { return nil }
        let tmp = FileManager.default.temporaryDirectory
        // A run cut short (SNAP quit mid-way, or the job outlived its
        // removal) can leave its output behind; clear old ones first
        removeStaleLaunchdOutput(in: tmp)
        let id = jobID
        let label = "com.sevagbardakjian.snap.list.\(id)"
        let out = tmp.appendingPathComponent("snap-list-\(id).txt").path
        let script = #"label="$1"; out="$2"; shift 2; "$@" > "$out.tmp" 2>&1; /bin/mv "$out.tmp" "$out"; exec /bin/launchctl remove "$label""#
        defer {
            try? FileManager.default.removeItem(atPath: out)
            try? FileManager.default.removeItem(atPath: out + ".tmp")
        }
        _ = await Shell.run("/bin/launchctl",
                            args: ["submit", "-l", label, "--", "/bin/sh", "-c", script, "sh", label, out, command] + args,
                            timeout: 5)
        // The file appears (by rename) only once the command has finished
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: out) { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        // Normally already gone (the job removes itself); harmless if so
        _ = await Shell.run("/bin/launchctl", args: ["remove", label], timeout: 5)
        return try? String(contentsOfFile: out, encoding: .utf8)
    }

    /// Deletes `runViaLaunchd` output files in `dir` older than `age`.
    /// Any run still going is far younger than that.
    static func removeStaleLaunchdOutput(in dir: URL, olderThan age: TimeInterval = 120, now: Date = Date()) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names where name.hasPrefix("snap-list-") && (name.hasSuffix(".txt") || name.hasSuffix(".txt.tmp")) {
            let path = dir.appendingPathComponent(name).path
            guard let modified = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > age else { continue }
            try? fm.removeItem(atPath: path)
        }
    }
}
