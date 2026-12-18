// DNSWire.swift
// SNAP — Minimal DNS-over-UDP query/parse used by DNS Propagation + Benchmark
// Created by Sevag Bardakjian
// Copyright © 2025 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import Foundation
import Darwin

// MARK: - Public types

enum DNSWireType: UInt16 {
    case a     = 1
    case ns    = 2
    case cname = 5
    case soa   = 6
    case ptr   = 12
    case mx    = 15
    case txt   = 16
    case aaaa  = 28
    case srv   = 33
    case caa   = 257

    var label: String {
        switch self {
        case .a:     return "A"
        case .ns:    return "NS"
        case .cname: return "CNAME"
        case .soa:   return "SOA"
        case .ptr:   return "PTR"
        case .mx:    return "MX"
        case .txt:   return "TXT"
        case .aaaa:  return "AAAA"
        case .srv:   return "SRV"
        case .caa:   return "CAA"
        }
    }
}

struct DNSAnswer: Hashable {
    let type: String
    let value: String
    let ttl: UInt32
}

enum DNSWireError: Error, LocalizedError {
    case socketFailed
    case sendFailed
    case timeout
    case truncated
    case malformed
    case invalidName
    case ipv6ServerUnsupported
    case rcode(Int)

    var errorDescription: String? {
        switch self {
        case .socketFailed:   return "Socket open failed"
        case .sendFailed:     return "Send failed"
        case .timeout:        return "Timed out"
        case .truncated:      return "Answer too large, and the retry over TCP failed"
        case .malformed:      return "Malformed response"
        case .invalidName:    return "Invalid hostname — labels must be 1–63 bytes"
        case .ipv6ServerUnsupported: return "IPv6 DNS servers aren't supported. Use the server's IPv4 address."
        case .rcode(let c):
            switch c {
            case 1: return "Format error (FORMERR)"
            case 2: return "Server failure (SERVFAIL)"
            case 3: return "NXDOMAIN — name does not exist"
            case 4: return "Not implemented (NOTIMP)"
            case 5: return "Refused (REFUSED)"
            default: return "RCODE \(c)"
            }
        }
    }
}

struct DNSResult {
    let answers: [DNSAnswer]
    let rcode: Int
    let elapsedMs: Double
    let responderIP: String
}

// MARK: - Querier

enum DNSWire {
    /// UDP payload size SNAP advertises in its EDNS0 OPT record. 1232 is the
    /// size DNS Flag Day 2020 settled on: big enough for most answers, small
    /// enough to avoid IP fragmentation.
    static let ednsUDPSize: UInt16 = 1232

    /// Send a UDP/53 DNS query to `server` for `name` of `type`.
    /// Returns parsed answers + elapsed time. Blocking; call from a background Task.
    /// The query carries EDNS0 so larger answers fit in one UDP reply. If the
    /// reply still comes back truncated (TC set), the query is sent again over
    /// TCP/53. A server that rejects EDNS with FORMERR is asked again without it.
    static func query(server: String,
                      name: String,
                      type: DNSWireType,
                      timeout: TimeInterval = 3.0) throws -> DNSResult {
        do {
            return try exchange(server: server, name: name, type: type, timeout: timeout, edns: true)
        } catch DNSWireError.rcode(1) {
            return try exchange(server: server, name: name, type: type, timeout: timeout, edns: false)
        }
    }

    private static func exchange(server: String,
                                 name: String,
                                 type: DNSWireType,
                                 timeout: TimeInterval,
                                 edns: Bool) throws -> DNSResult {

        // Only IPv4 sockets are opened; say so instead of a bare "Send failed"
        var v6 = in6_addr()
        if inet_pton(AF_INET6, server, &v6) == 1 { throw DNSWireError.ipv6ServerUnsupported }

        let txID = UInt16.random(in: 0...UInt16.max)
        let packet = try buildQuery(txID: txID, name: name, type: type, edns: edns)

        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { throw DNSWireError.socketFailed }
        defer { Darwin.close(sock) }

        // SO_RCVTIMEO
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(53).bigEndian
        addr.sin_addr.s_addr = inet_addr(server)
        guard addr.sin_addr.s_addr != INADDR_NONE else { throw DNSWireError.sendFailed }

        let t0 = Date()
        let sent: ssize_t = packet.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    sendto(sock, raw.baseAddress, packet.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == packet.count else { throw DNSWireError.sendFailed }

        // Room for any UDP datagram, in case a server ignores the advertised size
        var buf = [UInt8](repeating: 0, count: 65_535)
        var from = sockaddr_in()
        var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        let n: ssize_t = buf.withUnsafeMutableBufferPointer { bp in
            withUnsafeMutablePointer(to: &from) { fp in
                fp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                    recvfrom(sock, bp.baseAddress, bp.count, 0, sp, &fromLen)
                }
            }
        }
        guard n > 0 else { throw DNSWireError.timeout }

        let data = Data(buf.prefix(Int(n)))
        var parsed = try parse(data, expectingTxID: txID)
        if parsed.truncated {
            // The answer didn't fit in UDP: ask again over TCP, which has no size limit
            guard let full = try? queryTCP(addr: addr, packet: packet, txID: txID, timeout: timeout),
                  !full.truncated else {
                throw DNSWireError.truncated
            }
            parsed = full
        }
        let elapsed = Date().timeIntervalSince(t0) * 1000
        return DNSResult(answers: parsed.answers,
                         rcode: parsed.rcode,
                         elapsedMs: elapsed,
                         responderIP: server)
    }

    /// One query over TCP/53 (RFC 1035 4.2.2: each message is preceded by a
    /// 2-byte big-endian length). Blocking, bounded by `timeout` overall.
    private static func queryTCP(addr: sockaddr_in, packet: Data, txID: UInt16, timeout: TimeInterval) throws -> ParsedResponse {
        let deadline = Date().addingTimeInterval(timeout)
        func msLeft() -> Int32 { Int32(max(0, deadline.timeIntervalSinceNow) * 1000) }

        let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else { throw DNSWireError.socketFailed }
        defer { Darwin.close(sock) }
        var on: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(sock, F_SETFL, fcntl(sock, F_GETFL, 0) | O_NONBLOCK)

        var a = addr
        let cr = withUnsafePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if cr != 0 {
            guard errno == EINPROGRESS else { throw DNSWireError.sendFailed }
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, msLeft()) > 0 else { throw DNSWireError.timeout }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(sock, SOL_SOCKET, SO_ERROR, &err, &len)
            guard err == 0 else { throw DNSWireError.sendFailed }
        }

        // Send the framed query
        let framed = [UInt8](tcpFrame(packet))
        var off = 0
        while off < framed.count {
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, msLeft()) > 0 else { throw DNSWireError.timeout }
            let w = framed.withUnsafeBufferPointer { bp in
                Darwin.send(sock, bp.baseAddress! + off, framed.count - off, 0)
            }
            if w < 0 && errno == EAGAIN { continue }
            guard w > 0 else { throw DNSWireError.sendFailed }
            off += w
        }

        // Read exactly `count` bytes, or fail at the deadline
        func readExactly(_ count: Int) throws -> [UInt8] {
            var out = [UInt8](repeating: 0, count: count)
            var got = 0
            while got < count {
                var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
                guard poll(&pfd, 1, msLeft()) > 0 else { throw DNSWireError.timeout }
                let r = out.withUnsafeMutableBufferPointer { bp in
                    Darwin.recv(sock, bp.baseAddress! + got, count - got, 0)
                }
                if r < 0 && errno == EAGAIN { continue }
                guard r > 0 else { throw DNSWireError.malformed }
                got += r
            }
            return out
        }
        let prefix = try readExactly(2)
        let length = Int(prefix[0]) << 8 | Int(prefix[1])
        guard length >= 12 else { throw DNSWireError.malformed }
        let body = try readExactly(length)
        return try parse(Data(body), expectingTxID: txID)
    }

    /// A DNS message framed for TCP: 2-byte big-endian length, then the message.
    static func tcpFrame(_ message: Data) -> Data {
        var d = Data([UInt8(message.count >> 8), UInt8(message.count & 0xFF)])
        d.append(message)
        return d
    }

    // MARK: - Build

    static func buildQuery(txID: UInt16, name: String, type: DNSWireType, edns: Bool = true) throws -> Data {
        var d = Data()
        // Header: ID, flags=0x0100 (RD), QDCOUNT=1
        d.append(UInt8(txID >> 8))
        d.append(UInt8(txID & 0xFF))
        d.append(0x01); d.append(0x00)        // flags: standard query + RD
        d.append(0x00); d.append(0x01)        // QDCOUNT = 1
        d.append(0x00); d.append(0x00)        // ANCOUNT
        d.append(0x00); d.append(0x00)        // NSCOUNT
        d.append(0x00); d.append(edns ? 0x01 : 0x00) // ARCOUNT: 1 when an OPT record follows

        // QNAME — labels (RFC 1035: max 63 bytes each; 64+ would set the
        // compression-pointer bits, and 256+ traps the UInt8 conversion).
        // Non-ASCII labels go out in their "xn--" form (IDNA).
        guard let asciiName = IDNA.toASCII(name) else { throw DNSWireError.invalidName }
        for label in asciiName.split(separator: ".") {
            let bytes = Array(label.utf8)
            guard (1...63).contains(bytes.count) else { throw DNSWireError.invalidName }
            d.append(UInt8(bytes.count))
            d.append(contentsOf: bytes)
        }
        d.append(0x00) // root

        // QTYPE / QCLASS
        let t = type.rawValue
        d.append(UInt8(t >> 8)); d.append(UInt8(t & 0xFF))
        d.append(0x00); d.append(0x01) // IN

        // EDNS0 OPT pseudo-record (RFC 6891): root name, TYPE 41, CLASS is the
        // UDP payload size we accept, TTL 0 (no extended flags), no options
        if edns {
            d.append(0x00)
            d.append(0x00); d.append(0x29)
            d.append(UInt8(ednsUDPSize >> 8)); d.append(UInt8(ednsUDPSize & 0xFF))
            d.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
            d.append(0x00); d.append(0x00)
        }
        return d
    }

    // MARK: - Parse

    struct ParsedResponse {
        let answers: [DNSAnswer]
        let rcode: Int
        /// TC bit: the server cut the answer short to fit in UDP
        var truncated: Bool = false
    }

    static func parse(_ data: Data, expectingTxID: UInt16) throws -> ParsedResponse {
        let p = [UInt8](data)
        guard p.count >= 12 else { throw DNSWireError.malformed }
        func u16(_ i: Int) -> Int { Int(p[i]) << 8 | Int(p[i + 1]) }
        guard UInt16(u16(0)) == expectingTxID else { throw DNSWireError.malformed }

        let flags = u16(2)
        let rcode = flags & 0x000F
        let truncated = flags & 0x0200 != 0
        let qd = u16(4)
        let an = u16(6)

        var idx = 12

        // Skip question section
        for _ in 0..<qd {
            guard DNSRecordText.readName(p, &idx) != nil, idx + 4 <= p.count else { throw DNSWireError.malformed }
            idx += 4 // qtype + qclass
        }

        if rcode != 0 {
            // Surface common non-zero rcodes as a structured error
            if rcode == 3 || rcode == 2 || rcode == 1 || rcode == 4 || rcode == 5 {
                throw DNSWireError.rcode(rcode)
            }
        }

        // A truncated reply's answer section may be cut mid-record, so don't
        // read it: the caller retries over TCP instead
        if truncated {
            return ParsedResponse(answers: [], rcode: rcode, truncated: true)
        }

        var answers: [DNSAnswer] = []
        for _ in 0..<an {
            guard DNSRecordText.readName(p, &idx) != nil, idx + 10 <= p.count else { throw DNSWireError.malformed }
            let t = u16(idx)
            // skip class (2)
            let ttl = UInt32(p[idx + 4]) << 24 | UInt32(p[idx + 5]) << 16 |
                      UInt32(p[idx + 6]) << 8  | UInt32(p[idx + 7])
            let rdlen = u16(idx + 8)
            idx += 10
            guard idx + rdlen <= p.count else { throw DNSWireError.malformed }
            let start = idx
            idx += rdlen
            // OPT (41) is EDNS metadata, not a record; it belongs in the
            // additional section, but skip it if a server puts it here
            if t == 41 { continue }

            answers.append(DNSAnswer(type: DNSRecordText.typeName(t),
                                     value: DNSRecordText.rdata(type: t, p, start: start, length: rdlen),
                                     ttl: ttl))
        }
        return ParsedResponse(answers: answers, rcode: rcode)
    }
}

// MARK: - Record text (shared by DNSWire and DNS Lookup's DoH reader)

/// Presentation form of DNS records, as dig and the DoH JSON providers write
/// them: names end in a dot, TXT strings are quoted, IPv6 is compressed, and
/// unknown types use the RFC 3597 generic form.
enum DNSRecordText {
    private static let typeNames: [Int: String] = [
        1: "A", 2: "NS", 5: "CNAME", 6: "SOA", 12: "PTR", 13: "HINFO",
        15: "MX", 16: "TXT", 28: "AAAA", 33: "SRV", 257: "CAA",
        46: "RRSIG", 47: "NSEC", 48: "DNSKEY", 43: "DS"
    ]

    static func typeName(_ type: Int) -> String {
        typeNames[type] ?? "TYPE\(type)"
    }

    /// Text for the record data at `p[start..<start+length]`. `p` is the whole
    /// message, so compressed names can be followed.
    static func rdata(type: Int, _ p: [UInt8], start: Int, length: Int) -> String {
        let r = Array(p[start..<(start + length)])
        func u16(_ i: Int) -> Int { Int(r[i]) << 8 | Int(r[i + 1]) }
        func u32(_ i: Int) -> UInt32 { UInt32(r[i]) << 24 | UInt32(r[i + 1]) << 16 | UInt32(r[i + 2]) << 8 | UInt32(r[i + 3]) }
        func name(at offset: Int) -> String? {
            var i = start + offset
            return readName(p, &i)
        }
        func quoted(_ bytes: ArraySlice<UInt8>) -> String {
            let s = String(decoding: bytes, as: UTF8.self)
            return "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        switch type {
        case 1 where length == 4:
            return r.map(String.init).joined(separator: ".")
        case 28 where length == 16:
            var addr = in6_addr()
            withUnsafeMutableBytes(of: &addr) { $0.copyBytes(from: r) }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            return inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count)).map { String(cString: $0) } ?? ""
        case 2, 5, 12:
            return name(at: 0) ?? ""
        case 15 where length >= 3:
            return "\(u16(0)) \(name(at: 2) ?? "")"
        case 13, 16:
            // One or more character-strings: HINFO has two (CPU, OS), TXT any number
            var parts: [String] = []
            var i = 0
            while i < r.count {
                let len = Int(r[i])
                guard i + 1 + len <= r.count else { break }
                parts.append(quoted(r[(i + 1)..<(i + 1 + len)]))
                i += 1 + len
            }
            return parts.joined(separator: " ")
        case 6:
            var i = start
            guard let mname = readName(p, &i), let rname = readName(p, &i), i + 20 <= start + length else { break }
            let n = i - start
            return "\(mname) \(rname) \(u32(n)) \(u32(n + 4)) \(u32(n + 8)) \(u32(n + 12)) \(u32(n + 16))"
        case 33 where length >= 7:
            return "\(u16(0)) \(u16(2)) \(u16(4)) \(name(at: 6) ?? "")"
        case 257 where length >= 2:
            let tagLen = Int(r[1])
            guard 2 + tagLen <= r.count else { break }
            let tag = String(decoding: r[2..<(2 + tagLen)], as: UTF8.self)
            return "\(r[0]) \(tag) \(quoted(r[(2 + tagLen)...]))"
        default:
            break
        }
        // RFC 3597 generic form for anything else
        return "\\# \(length) " + r.map { String(format: "%02x", $0) }.joined()
    }

    /// Name at `idx` (following compression pointers) with a trailing dot;
    /// advances `idx` past it. Nil if malformed or a pointer loop.
    static func readName(_ p: [UInt8], _ idx: inout Int) -> String? {
        var labels: [String] = []
        var ptr = idx
        var jumped = false
        for _ in 0..<256 {
            guard ptr < p.count else { return nil }
            let len = Int(p[ptr])
            if len == 0 {
                if !jumped { idx = ptr + 1 }
                return labels.isEmpty ? "." : labels.joined(separator: ".") + "."
            }
            if len & 0xC0 == 0xC0 {
                guard ptr + 1 < p.count else { return nil }
                if !jumped { idx = ptr + 2 }
                jumped = true
                ptr = (len & 0x3F) << 8 | Int(p[ptr + 1])
                continue
            }
            guard len & 0xC0 == 0, ptr + 1 + len <= p.count else { return nil }
            labels.append(String(decoding: p[(ptr + 1)..<(ptr + 1 + len)], as: UTF8.self))
            ptr += 1 + len
        }
        return nil
    }
}

// MARK: - Internationalized names

/// Names with non-English letters (bücher.de) are sent in their ASCII form
/// (xn--bcher-kva.de), as DNS expects. Foundation has no public IDNA API
/// on macOS 14, so this follows RFC 3490 ToASCII per label, simplified: the
/// label is normalized (NFC) and lowercased, then Punycode encoded.
enum IDNA {
    /// `name` with each non-ASCII label replaced by "xn--" plus its Punycode
    /// form. ASCII names come back unchanged. Nil if a label can't be encoded.
    static func toASCII(_ name: String) -> String? {
        guard name.unicodeScalars.contains(where: { !$0.isASCII }) else { return name }
        // The ideographic and full-width full stops separate labels too
        let dots: Set<Unicode.Scalar> = ["\u{3002}", "\u{FF0E}", "\u{FF61}"]
        var unified = String.UnicodeScalarView()
        unified.append(contentsOf: name.unicodeScalars.map { dots.contains($0) ? "." : $0 })
        var out: [String] = []
        for label in String(unified).split(separator: ".", omittingEmptySubsequences: false) {
            guard label.unicodeScalars.contains(where: { !$0.isASCII }) else {
                out.append(String(label)); continue
            }
            let folded = String(label).precomposedStringWithCanonicalMapping.lowercased()
            guard let encoded = Punycode.encode(folded) else { return nil }
            out.append("xn--" + encoded)
        }
        return out.joined(separator: ".")
    }
}

/// Punycode encoder (RFC 3492 section 6.3), without the optional case flags.
enum Punycode {
    private static let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700
    private static let initialBias = 72, initialN = 0x80

    static func encode(_ input: String) -> String? {
        let cps = input.unicodeScalars.map { Int($0.value) }
        var out = String(String.UnicodeScalarView(input.unicodeScalars.filter(\.isASCII)))
        let basic = out.unicodeScalars.count
        var h = basic
        if basic > 0 { out.append("-") }

        var n = initialN, delta = 0, bias = initialBias
        while h < cps.count {
            guard let m = cps.filter({ $0 >= n }).min() else { return nil }
            delta += (m - n) * (h + 1)
            n = m
            for c in cps {
                if c < n { delta += 1 }
                guard c == n else { continue }
                var q = delta
                var k = base
                while true {
                    let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                    if q < t { break }
                    out.append(digit(t + (q - t) % (base - t)))
                    q = (q - t) / (base - t)
                    k += base
                }
                out.append(digit(q))
                bias = adapt(delta, points: h + 1, first: h == basic)
                delta = 0
                h += 1
            }
            delta += 1
            n += 1
        }
        return out
    }

    private static func digit(_ d: Int) -> Character {
        Character(Unicode.Scalar(UInt8(d < 26 ? 0x61 + d : 0x30 + d - 26)))
    }

    private static func adapt(_ delta: Int, points: Int, first: Bool) -> Int {
        var d = first ? delta / damp : delta / 2
        d += d / points
        var k = 0
        while d > ((base - tMin) * tMax) / 2 {
            d /= base - tMin
            k += base
        }
        return k + (base - tMin + 1) * d / (d + skew)
    }
}

// MARK: - Curated public resolvers

struct DNSResolver: Identifiable, Hashable {
    let id: String   // ip
    let ip: String
    let name: String
    let region: String
    var location: String { "\(name) · \(region)" }
}

enum PublicResolvers {
    /// Geographically diverse public resolvers reachable on UDP/53.
    /// Anycast networks are tagged "Anycast (global)" — for SNAP's purposes,
    /// the more important axis is operator diversity, since anycast endpoints
    /// hit different POPs from different vantage points.
    static let all: [DNSResolver] = [
        DNSResolver(id: "1.1.1.1",          ip: "1.1.1.1",          name: "Cloudflare",   region: "Anycast"),
        DNSResolver(id: "1.0.0.1",          ip: "1.0.0.1",          name: "Cloudflare",   region: "Anycast (alt)"),
        DNSResolver(id: "8.8.8.8",          ip: "8.8.8.8",          name: "Google",       region: "Anycast"),
        DNSResolver(id: "8.8.4.4",          ip: "8.8.4.4",          name: "Google",       region: "Anycast (alt)"),
        DNSResolver(id: "9.9.9.9",          ip: "9.9.9.9",          name: "Quad9",        region: "Anycast"),
        DNSResolver(id: "149.112.112.112",  ip: "149.112.112.112",  name: "Quad9",        region: "Anycast (alt)"),
        DNSResolver(id: "208.67.222.222",   ip: "208.67.222.222",   name: "OpenDNS",      region: "Anycast"),
        DNSResolver(id: "208.67.220.220",   ip: "208.67.220.220",   name: "OpenDNS",      region: "Anycast (alt)"),
        DNSResolver(id: "94.140.14.14",     ip: "94.140.14.14",     name: "AdGuard",      region: "Anycast"),
        DNSResolver(id: "76.76.2.0",        ip: "76.76.2.0",        name: "ControlD",     region: "Anycast"),
        DNSResolver(id: "185.228.168.9",    ip: "185.228.168.9",    name: "CleanBrowsing",region: "Anycast"),
        DNSResolver(id: "64.6.64.6",        ip: "64.6.64.6",        name: "Verisign",     region: "Anycast"),
        DNSResolver(id: "84.200.69.80",     ip: "84.200.69.80",     name: "DNS.WATCH",    region: "Europe"),
        DNSResolver(id: "77.88.8.8",        ip: "77.88.8.8",        name: "Yandex",       region: "Russia"),
        DNSResolver(id: "180.76.76.76",     ip: "180.76.76.76",     name: "Baidu",        region: "China"),
        DNSResolver(id: "223.5.5.5",        ip: "223.5.5.5",        name: "AliDNS",       region: "China"),
    ]
}
