// Fixes160A2Tests.swift
// SNAP: Tests for the 1.6.0 fixes to DNS Lookup (no-record replies),
// Fingerprint (TTL, system resolver lookups, failure messages) and
// DNS Benchmark (names that don't exist)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
@testable import SNAP

// MARK: - DNS Lookup

final class LookupNoRecordTests: XCTestCase {

    /// A NOERROR reply for example.com AAAA with no answer and the zone's
    /// SOA in the Authority section, as a server sends for "no such record".
    private func noDataReply() -> Data {
        func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
        func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        var p: [UInt8] = be16(0) + be16(0x8180) + be16(1) + be16(0) + be16(1) + be16(0)
        p += [7] + Array("example".utf8) + [3] + Array("com".utf8) + [0] + be16(28) + be16(1)
        let rdata: [UInt8] = [3] + Array("ns1".utf8) + [0xC0, 12]
            + [10] + Array("hostmaster".utf8) + [0xC0, 12]
            + be32(2026112501) + be32(7200) + be32(3600) + be32(1209600) + be32(300)
        p += [0xC0, 12] + be16(6) + be16(1) + be32(300) + be16(rdata.count) + rdata
        return Data(p)
    }

    func testSOAInAuthorityIsNotAnAnswer() throws {
        let json = try XCTUnwrap(DoH.parseWire(noDataReply()))
        XCTAssertEqual(json["Status"] as? Int, 0)
        XCTAssertNotNil(json["Authority"], "the raw output still has the SOA")
        XCTAssertTrue(DoH.answerRows(json).isEmpty)
    }

    func testJSONAuthorityAndAdditionalAreLeftOut() {
        let json: [String: Any] = [
            "Status": 0,
            "Answer": [["name": "example.com.", "type": 15, "TTL": 60, "data": "10 mail.example.com."]],
            "Authority": [["name": "example.com.", "type": 6, "TTL": 300, "data": "ns1.example.com. hostmaster.example.com. 1 7200 3600 1209600 300"]],
            "Additional": [["name": "mail.example.com.", "type": 1, "TTL": 60, "data": "192.0.2.25"]],
        ]
        let rows = DoH.answerRows(json)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.type, 15)
        XCTAssertEqual(rows.first?.data, "10 mail.example.com.")
        XCTAssertEqual(rows.first?.ttl, 60)
    }

    func testNoRecordText() {
        XCTAssertEqual(DoH.noRecordText(name: "example.com", type: "AAAA"), "example.com has no AAAA record.")
    }
}

// MARK: - Fingerprint

final class FingerprintFixTests: XCTestCase {

    func testTTLUnder100IsRead() {
        XCTAssertEqual(FingerprintView.ttl(fromPing: "64 bytes from 192.0.2.10: icmp_seq=0 ttl=57 time=12.345 ms"), 57)
        XCTAssertEqual(FingerprintView.ttl(fromPing: "64 bytes from 192.0.2.10: icmp_seq=0 ttl=5 time=1.0 ms"), 5)
        XCTAssertEqual(FingerprintView.ttl(fromPing: "64 bytes from 192.0.2.10: icmp_seq=0 ttl=128 time=3.1 ms"), 128)
        XCTAssertEqual(FingerprintView.ttl(fromPing: "64 bytes from 192.0.2.10: icmp_seq=0 ttl=64\n"), 64)
        XCTAssertNil(FingerprintView.ttl(fromPing: "Request timeout for icmp_seq 0"))
        XCTAssertNil(FingerprintView.ttl(fromPing: "ttl= time=1 ms"))
    }

    func testOSHint() {
        XCTAssertTrue(FingerprintView.osHint(ttl: 57).hasPrefix("Linux"))
        XCTAssertTrue(FingerprintView.osHint(ttl: 64).hasPrefix("Linux"))
        XCTAssertTrue(FingerprintView.osHint(ttl: 117).hasPrefix("Windows"))
        XCTAssertTrue(FingerprintView.osHint(ttl: 250).hasPrefix("Network device"))
    }

    func testIPv4AddressIsNotLookedUpAsAName() {
        var resolved: [String] = []
        var reversed: [String] = []
        let found = FingerprintView.dnsLookups(
            target: "192.0.2.10",
            resolve: { name, _ in resolved.append(name); return (EAI_NONAME, []) },
            reverse: { reversed.append($0); return "host.example.com" })
        XCTAssertTrue(resolved.isEmpty)
        XCTAssertEqual(reversed, ["192.0.2.10"])
        XCTAssertEqual(found.ipv4, ["192.0.2.10"])
        XCTAssertNil(found.ipv6)
        XCTAssertEqual(found.ptr, "host.example.com")
        XCTAssertNil(found.failureCode)
    }

    func testIPv6AddressGetsReverseLookup() {
        let found = FingerprintView.dnsLookups(
            target: "2001:db8::10",
            resolve: { _, _ in XCTFail("an IP isn't a name"); return (EAI_NONAME, []) },
            reverse: { $0 == "2001:db8::10" ? "v6.example.com" : nil })
        XCTAssertTrue(found.ipv4.isEmpty)
        XCTAssertEqual(found.ipv6, "2001:db8::10")
        XCTAssertEqual(found.ptr, "v6.example.com")
    }

    func testNameResolvesThroughInjectedResolver() {
        let found = FingerprintView.dnsLookups(
            target: "example.com",
            resolve: { _, family in
                family == AF_INET ? (0, ["192.0.2.10", "192.0.2.10", "192.0.2.11"])
                                  : (0, ["::ffff:192.0.2.10", "2001:db8::10"])
            },
            reverse: { $0 == "192.0.2.10" ? "web.example.com" : nil })
        XCTAssertEqual(found.ipv4, ["192.0.2.10", "192.0.2.11"])
        XCTAssertEqual(found.ipv6, "2001:db8::10", "an IPv4-mapped address isn't an IPv6 address")
        XCTAssertEqual(found.ptr, "web.example.com")
        XCTAssertNil(found.failureCode)
    }

    func testIPv6OnlyNameReversesItsIPv6Address() {
        let found = FingerprintView.dnsLookups(
            target: "v6only.example.com",
            resolve: { _, family in family == AF_INET ? (EAI_NONAME, []) : (0, ["2001:db8::20"]) },
            reverse: { $0 == "2001:db8::20" ? "v6only.example.com" : nil })
        XCTAssertNil(found.failureCode)
        XCTAssertEqual(found.ptr, "v6only.example.com")
    }

    func testUnresolvedNameReportsFailureAndSkipsReverse() {
        let found = FingerprintView.dnsLookups(
            target: "exampel.invalid",
            resolve: { _, _ in (EAI_NONAME, []) },
            reverse: { _ in XCTFail("nothing to reverse"); return nil })
        XCTAssertEqual(found.failureCode, EAI_NONAME)
        XCTAssertTrue(found.ipv4.isEmpty)
        XCTAssertNil(found.ipv6)
    }

    func testNothingAnswered() {
        XCTAssertTrue(FingerprintView.nothingAnswered([:]))
        XCTAssertTrue(FingerprintView.nothingAnswered(["IPv4 Address": "192.0.2.10", "Reverse DNS": "host.example.com"]))
        XCTAssertFalse(FingerprintView.nothingAnswered(["IPv4 Address": "192.0.2.10", "HTTP Status": "200"]))
        XCTAssertFalse(FingerprintView.nothingAnswered(["OS Guess (TTL)": "Linux/Unix/macOS (TTL≤64) [TTL=64]"]))
    }

    func testFailureMessages() {
        XCTAssertEqual(FingerprintView.lookupFailureText(host: "exampel.com", failure: .notFound),
                       "Couldn't find exampel.com. Check the spelling.")
        XCTAssertEqual(FingerprintView.lookupFailureText(host: "example.com", failure: .offline),
                       "Couldn't look up example.com. Check that this Mac is online, then try again.")
        XCTAssertTrue(FingerprintView.noAnswerText(host: "192.0.2.10").hasPrefix("192.0.2.10 didn't answer"))
    }
}

// MARK: - DNS Benchmark

final class DNSBenchmarkNXDomainTests: XCTestCase {

    func testNXDOMAINIsATimedReplyNotALoss() {
        let out = DNSBenchmarkView.outcome(server: "192.0.2.53", name: "exampel.com",
                                           query: { _, _ in throw DNSWireError.rcode(3) })
        guard case .noSuchName(let ms) = out else { return XCTFail("got \(out)") }
        XCTAssertGreaterThanOrEqual(ms, 0)
    }

    func testAnswerUsesItsElapsedTime() {
        let out = DNSBenchmarkView.outcome(server: "192.0.2.53", name: "example.com", query: { _, _ in
            DNSResult(answers: [DNSAnswer(type: "A", value: "192.0.2.80", ttl: 60)],
                      rcode: 0, elapsedMs: 12.5, responderIP: "192.0.2.53")
        })
        XCTAssertEqual(out, .answered(12.5))
    }

    func testTimeoutAndServerFailureAreLosses() {
        XCTAssertEqual(DNSBenchmarkView.outcome(server: "192.0.2.53", name: "example.com",
                                                query: { _, _ in throw DNSWireError.timeout }), .failed)
        XCTAssertEqual(DNSBenchmarkView.outcome(server: "192.0.2.53", name: "example.com",
                                                query: { _, _ in throw DNSWireError.rcode(2) }), .failed)
    }

    func testMissingNamesNeedMostResolvers() {
        let basket = ["example.com", "exampel.com", "example.org"]
        let missing: [Set<String>] = [["exampel.com"], ["exampel.com"], ["exampel.com", "example.org"], []]
        XCTAssertEqual(DNSBenchmarkView.missingNames(basket: basket, missingByResolver: missing), ["exampel.com"])
        XCTAssertEqual(DNSBenchmarkView.missingNames(basket: basket, missingByResolver: []), [])
    }

    func testMissingNamesText() {
        XCTAssertNil(DNSBenchmarkView.missingNamesText([]))
        XCTAssertEqual(DNSBenchmarkView.missingNamesText(["exampel.com"]),
                       "exampel.com doesn't exist. Check the spelling in the domain list.")
        XCTAssertEqual(DNSBenchmarkView.missingNamesText(["exampel.com", "exmaple.org"]),
                       "These names don't exist: exampel.com, exmaple.org. Check the spelling in the domain list.")
    }
}
