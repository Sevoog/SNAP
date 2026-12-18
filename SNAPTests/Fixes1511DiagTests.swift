// Fixes1511DiagTests.swift
// SNAP: Tests for the 1.5.11 fixes to Network Health's STUN check, DNSWire
// (EDNS0 and truncated answers), and Ping and Traceroute errors
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
@testable import SNAP

// MARK: - DNSWire

final class DNSWireEDNSTests: XCTestCase {

    /// Header, question for example.com A, no answers yet. `flags` is the
    /// 16-bit flags word; counts follow it.
    private func header(txID: UInt16, flags: UInt16, qd: UInt16 = 1, an: UInt16, ns: UInt16 = 0, ar: UInt16 = 0) -> [UInt8] {
        func be(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
        return be(txID) + be(flags) + be(qd) + be(an) + be(ns) + be(ar)
    }

    private let question: [UInt8] =
        [7] + Array("example".utf8) + [3] + Array("com".utf8) + [0, 0x00, 0x01, 0x00, 0x01]

    /// An A record pointing back at the question name (offset 12).
    private func aRecord(_ ip: [UInt8], ttl: UInt8 = 60) -> [UInt8] {
        [0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0, 0, 0, ttl, 0x00, 0x04] + ip
    }

    /// An OPT pseudo-record: root name, type 41, class 1232, TTL 0, no data.
    private let optRecord: [UInt8] = [0x00, 0x00, 0x29, 0x04, 0xD0, 0, 0, 0, 0, 0x00, 0x00]

    func test_query_carriesEDNS0OPTRecordAdvertising1232() throws {
        let q = [UInt8](try DNSWire.buildQuery(txID: 0x1234, name: "example.com", type: .txt))
        XCTAssertEqual(q[10], 0x00)
        XCTAssertEqual(q[11], 0x01, "ARCOUNT should be 1 for the OPT record")
        XCTAssertEqual(Array(q.suffix(11)), optRecord)
        XCTAssertEqual(DNSWire.ednsUDPSize, 1232)
    }

    func test_query_withoutEDNS_hasNoAdditionalRecord() throws {
        let q = [UInt8](try DNSWire.buildQuery(txID: 0x1234, name: "example.com", type: .a, edns: false))
        XCTAssertEqual(q[11], 0x00)
        XCTAssertEqual(q.count, 12 + question.count)
        XCTAssertEqual(Array(q.suffix(question.count)), question)
    }

    func test_truncatedReply_isFlagged_notReadAsNoRecords() throws {
        // QR + RD + TC + RA, NOERROR, ANCOUNT 0: what a resolver sends when
        // the TXT answer doesn't fit in 512 bytes
        let reply = header(txID: 0xBEEF, flags: 0x8380, an: 0) + question
        let parsed = try DNSWire.parse(Data(reply), expectingTxID: 0xBEEF)
        XCTAssertTrue(parsed.truncated)
        XCTAssertTrue(parsed.answers.isEmpty)
    }

    func test_truncatedReply_withAnAnswerCountButCutRecords_doesNotThrow() throws {
        // ANCOUNT says 3, but only part of one record made it in
        let reply = header(txID: 0x0001, flags: 0x8380, an: 3) + question + Array(aRecord([192, 0, 2, 1]).prefix(5))
        let parsed = try DNSWire.parse(Data(reply), expectingTxID: 0x0001)
        XCTAssertTrue(parsed.truncated)
    }

    func test_normalReply_isNotTruncated_andParsesWithOPTInAdditional() throws {
        let reply = header(txID: 0x0102, flags: 0x8180, an: 2, ar: 1) + question
            + aRecord([192, 0, 2, 1]) + aRecord([192, 0, 2, 2]) + optRecord
        let parsed = try DNSWire.parse(Data(reply), expectingTxID: 0x0102)
        XCTAssertFalse(parsed.truncated)
        XCTAssertEqual(parsed.answers.map(\.value), ["192.0.2.1", "192.0.2.2"])
        XCTAssertEqual(parsed.answers.first?.ttl, 60)
    }

    func test_OPTRecordInAnswerSection_isSkipped() throws {
        let reply = header(txID: 0x0103, flags: 0x8180, an: 2) + question + optRecord + aRecord([192, 0, 2, 7])
        let parsed = try DNSWire.parse(Data(reply), expectingTxID: 0x0103)
        XCTAssertEqual(parsed.answers.count, 1)
        XCTAssertEqual(parsed.answers.first?.type, "A")
        XCTAssertEqual(parsed.answers.first?.value, "192.0.2.7")
    }

    func test_NXDOMAIN_stillThrows() {
        let reply = header(txID: 0x0104, flags: 0x8183, an: 0) + question
        XCTAssertThrowsError(try DNSWire.parse(Data(reply), expectingTxID: 0x0104)) { error in
            guard case .rcode(3)? = error as? DNSWireError else { return XCTFail("\(error)") }
        }
    }

    func test_tcpFrame_prefixesTheTwoByteLength() {
        let msg = Data((0..<300).map { UInt8($0 & 0xFF) })
        let framed = [UInt8](DNSWire.tcpFrame(msg))
        XCTAssertEqual(framed.count, 302)
        XCTAssertEqual(framed[0], 0x01)
        XCTAssertEqual(framed[1], 0x2C)
        XCTAssertEqual(Array(framed.dropFirst(2)), [UInt8](msg))
    }

    func test_truncatedError_saysWhatHappened() {
        let text = DNSWireError.truncated.errorDescription ?? ""
        XCTAssertTrue(text.contains("too large"), text)
        XCTAssertTrue(text.contains("TCP"), text)
    }
}

// MARK: - Network Health STUN

final class STUNProbeTests: XCTestCase {
    private let txID: [UInt8] = Array(1...12)

    func test_bindingRequest_isTheRFC5389Header() {
        let req = STUNProbe.bindingRequest(transactionID: txID)
        XCTAssertEqual(req.count, 20)
        XCTAssertEqual(Array(req[0..<4]), [0x00, 0x01, 0x00, 0x00])
        XCTAssertEqual(Array(req[4..<8]), [0x21, 0x12, 0xA4, 0x42])
        XCTAssertEqual(Array(req[8..<20]), txID)
    }

    /// A Binding success response with an XOR-MAPPED-ADDRESS for a
    /// documentation address (192.0.2.1:3478), as a server would send.
    private func successReply(id: [UInt8]) -> [UInt8] {
        [0x01, 0x01, 0x00, 0x0C, 0x21, 0x12, 0xA4, 0x42] + id
            + [0x00, 0x20, 0x00, 0x08, 0x00, 0x01, 0x2C, 0x84, 0xE1, 0x12, 0xA6, 0x43]
    }

    func test_successReply_isAccepted() {
        XCTAssertTrue(STUNProbe.isBindingSuccess(successReply(id: txID), transactionID: txID))
    }

    func test_replyForAnotherRequest_isRejected() {
        XCTAssertFalse(STUNProbe.isBindingSuccess(successReply(id: Array(repeating: 9, count: 12)), transactionID: txID))
    }

    func test_errorResponseOrShortPacket_isRejected() {
        var error = successReply(id: txID)
        error[1] = 0x11  // 0x0111 Binding error response
        XCTAssertFalse(STUNProbe.isBindingSuccess(error, transactionID: txID))
        XCTAssertFalse(STUNProbe.isBindingSuccess(Array(successReply(id: txID).prefix(19)), transactionID: txID))
        var noCookie = successReply(id: txID)
        noCookie[4] = 0x00
        XCTAssertFalse(STUNProbe.isBindingSuccess(noCookie, transactionID: txID))
    }

    @MainActor
    func test_portList_labelsTheSTUNCheckAsUDP() {
        let labels = NetworkHealthModel().portBlocking.checks.map(\.label)
        XCTAssertTrue(labels.contains("UDP 3478 STUN"), "\(labels)")
        XCTAssertFalse(labels.contains("TCP 3478 STUN"))
        XCTAssertTrue(labels.contains("TCP 443 HTTPS"))
    }
}

// MARK: - Ping and Traceroute input and errors

final class SystemToolInputTests: XCTestCase {

    func test_cleanHost_dropsPastedSpacesAndLineBreaks() {
        XCTAssertEqual(SystemToolInput.cleanHost("  example.com \n"), "example.com")
        XCTAssertEqual(SystemToolInput.cleanHost("192.0.2.1\t"), "192.0.2.1")
    }

    func test_hostProblem_IPv6IsExplainedPerTool() {
        let ping = SystemToolInput.hostProblem("2001:db8::1", tool: "ping")
        XCTAssertNotNil(ping)
        XCTAssertTrue(ping?.contains("TCP") == true, ping ?? "")
        XCTAssertTrue(ping?.contains("IPv4") == true)
        let trace = SystemToolInput.hostProblem("::1", tool: "traceroute")
        XCTAssertTrue(trace?.contains("IPv6") == true, trace ?? "")
    }

    func test_hostProblem_dashAndSpaces_andCleanHostsPass() {
        XCTAssertNotNil(SystemToolInput.hostProblem("-f", tool: "ping"))
        XCTAssertNotNil(SystemToolInput.hostProblem("exa mple.com", tool: "ping"))
        XCTAssertNil(SystemToolInput.hostProblem("example.com", tool: "ping"))
        XCTAssertNil(SystemToolInput.hostProblem("192.0.2.1", tool: "traceroute"))
    }

    func test_pingProblem_catchesBadSettings() {
        XCTAssertNotNil(SystemToolInput.pingProblem(count: "0", interval: "1", size: "56"))
        XCTAssertNotNil(SystemToolInput.pingProblem(count: "abc", interval: "1", size: "56"))
        XCTAssertNotNil(SystemToolInput.pingProblem(count: "5", interval: "0", size: "56"))
        XCTAssertNotNil(SystemToolInput.pingProblem(count: "5", interval: "fast", size: "56"))
        XCTAssertNotNil(SystemToolInput.pingProblem(count: "5", interval: "1", size: "70000"))
        XCTAssertNotNil(SystemToolInput.pingProblem(count: "5", interval: "1", size: "-5"))
    }

    func test_pingProblem_acceptsDefaultsAndEmptyFields() {
        XCTAssertNil(SystemToolInput.pingProblem(count: "10", interval: "1", size: "56"))
        XCTAssertNil(SystemToolInput.pingProblem(count: " 3 ", interval: "0.5", size: "0"))
        XCTAssertNil(SystemToolInput.pingProblem(count: "", interval: "", size: ""))
    }

    func test_maxHopsProblem_matchesTracerouteLimits() {
        XCTAssertNotNil(SystemToolInput.maxHopsProblem("0"))
        XCTAssertNotNil(SystemToolInput.maxHopsProblem("256"))
        XCTAssertNotNil(SystemToolInput.maxHopsProblem("abc"))
        XCTAssertNil(SystemToolInput.maxHopsProblem("20"))
        XCTAssertNil(SystemToolInput.maxHopsProblem("255"))
        XCTAssertNil(SystemToolInput.maxHopsProblem(""))
    }

    // Lines below are what /sbin/ping prints (captured on macOS)
    func test_pingError_turnsToolErrorsIntoPlainText() {
        let unknown = SystemToolInput.pingError("ping: cannot resolve nosuchhost.invalid: Unknown host")
        XCTAssertEqual(unknown, "Couldn't find a host named nosuchhost.invalid. Check the spelling.")
        let spaced = SystemToolInput.pingError("ping: cannot resolve localhost : Unknown host")
        XCTAssertEqual(spaced, "Couldn't find a host named localhost. Check the spelling.")
        XCTAssertEqual(SystemToolInput.pingError("ping: invalid count of packets to transmit: `0'"),
                       "Count must be a whole number, 1 or more.")
        XCTAssertEqual(SystemToolInput.pingError("ping: packet size too large: 70000 > 65507"),
                       "That size is too large. The most ping allows is 65507 bytes.")
        XCTAssertNotNil(SystemToolInput.pingError("ping: invalid timing interval: `abc'"))
        XCTAssertNotNil(SystemToolInput.pingError("ping: -i interval too short: Operation not permitted"))
        XCTAssertEqual(SystemToolInput.pingError("ping: sendto: No route to host"),
                       "There's no route to that host. Check your network connection.")
        XCTAssertEqual(SystemToolInput.pingError("ping: sendto: Message too long"),
                       "Packets that large can't be sent. Try a smaller size.")
        XCTAssertEqual(SystemToolInput.pingError("ping: something new"), "ping says: something new")
    }

    func test_pingError_ignoresNormalOutput() {
        XCTAssertNil(SystemToolInput.pingError("PING 192.0.2.1 (192.0.2.1): 56 data bytes"))
        XCTAssertNil(SystemToolInput.pingError("64 bytes from 192.0.2.1: icmp_seq=0 ttl=64 time=0.068 ms"))
        XCTAssertNil(SystemToolInput.pingError("Request timeout for icmp_seq 0"))
        XCTAssertNil(SystemToolInput.pingError("--- 192.0.2.1 ping statistics ---"))
        XCTAssertNil(SystemToolInput.pingError("ping: Warning: something harmless"))
    }

    // Lines below are what /usr/sbin/traceroute prints (captured on macOS)
    func test_tracerouteError_turnsToolErrorsIntoPlainText() {
        XCTAssertEqual(SystemToolInput.tracerouteError("traceroute: unknown host nosuchhost.invalid"),
                       "Couldn't find a host named nosuchhost.invalid. Check the spelling.")
        let hops = "Max hops must be a whole number from 1 to 255."
        XCTAssertEqual(SystemToolInput.tracerouteError("traceroute: max ttl must be > 0"), hops)
        XCTAssertEqual(SystemToolInput.tracerouteError("traceroute: max ttl must be <= 255"), hops)
        XCTAssertEqual(SystemToolInput.tracerouteError("traceroute: \"abc\" bad value for max ttl "), hops)
    }

    func test_tracerouteError_ignoresNormalOutputAndWarnings() {
        XCTAssertNil(SystemToolInput.tracerouteError("traceroute to example.com (192.0.2.1), 20 hops max, 40 byte packets"))
        XCTAssertNil(SystemToolInput.tracerouteError(" 1  192.0.2.1 (192.0.2.1)  1.234 ms  1.100 ms  1.050 ms"))
        XCTAssertNil(SystemToolInput.tracerouteError("traceroute: Warning: example.com has multiple addresses; using 192.0.2.1"))
    }
}
