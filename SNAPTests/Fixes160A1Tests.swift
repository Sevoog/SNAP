// Fixes160A1Tests.swift
// SNAP: Tests for the 1.6 fixes to Visual Trace input and errors, Ping's
// loss count, Traceroute's name and IP pairing, MTU Discovery retries and
// MTR's destination row
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
@testable import SNAP

// MARK: - Visual Trace (#19, #39)

final class VisualTraceInputTests: XCTestCase {

    // Each of these is caught before traceroute would start, so no
    // process is launched and nothing goes on the network.

    func test_dashHost_showsErrorAndDoesNotRun() {
        let model = VisualTraceViewModel()
        model.start(host: "  -n  ")
        XCTAssertFalse(model.isRunning)
        XCTAssertNil(model.process)
        XCTAssertEqual(model.errorMessage, "A host name can't start with a dash.")
    }

    func test_ipv6Literal_showsErrorAndDoesNotRun() {
        let model = VisualTraceViewModel()
        model.start(host: "2001:db8::1\n")
        XCTAssertFalse(model.isRunning)
        XCTAssertNil(model.process)
        XCTAssertEqual(model.errorMessage, "macOS traceroute works with IPv4 only, so it can't trace an IPv6 address.")
    }

    func test_blankHost_doesNothing() {
        let model = VisualTraceViewModel()
        model.start(host: "   \n")
        XCTAssertFalse(model.isRunning)
        XCTAssertNil(model.process)
        XCTAssertNil(model.errorMessage)
    }

    func test_newRunClearsOldError() {
        let model = VisualTraceViewModel()
        model.start(host: "-x")
        XCTAssertNotNil(model.errorMessage)
        model.start(host: " ")
        XCTAssertNil(model.errorMessage)
    }

    func test_tracerouteUnknownHost_isPlain() {
        XCTAssertEqual(SystemToolInput.tracerouteError("traceroute: unknown host nope.example.com"),
                       "Couldn't find a host named nope.example.com. Check the spelling.")
        XCTAssertNil(SystemToolInput.tracerouteError("traceroute to example.com (192.0.2.1), 20 hops max, 52 byte packets"))
    }

    func test_noHopsMessage_hasNoDashes() {
        let text = VisualTraceViewModel.noHopsMessage
        XCTAssertFalse(text.contains("\u{2014}") || text.contains("\u{2013}"))
    }
}

// MARK: - Ping summary (#38)

final class PingSummaryTests: XCTestCase {

    func test_packetsTransmitted_readsSummary() {
        XCTAssertEqual(SystemToolInput.packetsTransmitted("10 packets transmitted, 9 packets received, 10.0% packet loss"), 10)
        XCTAssertEqual(SystemToolInput.packetsTransmitted("1 packets transmitted, 0 packets received, 100.0% packet loss"), 1)
        XCTAssertEqual(SystemToolInput.packetsTransmitted("3 packets transmitted, 0 packets received, +2 errors, 100.0% packet loss"), 3)
    }

    func test_packetsTransmitted_ignoresOtherLines() {
        XCTAssertNil(SystemToolInput.packetsTransmitted("--- 192.0.2.1 ping statistics ---"))
        XCTAssertNil(SystemToolInput.packetsTransmitted("64 bytes from 192.0.2.1: icmp_seq=0 ttl=64 time=1.234 ms"))
        XCTAssertNil(SystemToolInput.packetsTransmitted("Request timeout for icmp_seq 2"))
    }
}

// MARK: - Traceroute (#40)

@MainActor
final class TracerouteHopPairingTests: XCTestCase {

    func test_differentRouters_keepFirstNameWithItsOwnIP() throws {
        let line = " 5  router-a.example.com (192.0.2.1)  5.101 ms  router-b.example.com (192.0.2.2)  6.202 ms  7.303 ms"
        let hop = try XCTUnwrap(TracerouteView.parseHop(line, target: "example.com"))
        XCTAssertEqual(hop.hop, 5)
        XCTAssertEqual(hop.host, "router-a.example.com")
        XCTAssertEqual(hop.ip, "192.0.2.1")
        XCTAssertEqual([hop.rtt1, hop.rtt2, hop.rtt3], ["5.10ms", "6.20ms", "7.30ms"])
        XCTAssertEqual(hop.status, .success)
    }

    func test_firstProbeLost_thenTwoRouters() throws {
        let line = " 7  *  198.51.100.9 (198.51.100.9)  12.000 ms  198.51.100.10 (198.51.100.10)  13.000 ms"
        let hop = try XCTUnwrap(TracerouteView.parseHop(line, target: "example.com"))
        XCTAssertEqual(hop.host, "198.51.100.9")
        XCTAssertEqual(hop.ip, "198.51.100.9")
        XCTAssertEqual(hop.status, .partial)
    }

    func test_singleRouter_unchanged() throws {
        let line = " 2  gw.example.com (192.0.2.254)  1.000 ms  1.500 ms  2.000 ms"
        let hop = try XCTUnwrap(TracerouteView.parseHop(line, target: "example.com"))
        XCTAssertEqual(hop.host, "gw.example.com")
        XCTAssertEqual(hop.ip, "192.0.2.254")
        let avg = try XCTUnwrap(hop.avgRTT)
        XCTAssertEqual(avg, 1.5, accuracy: 0.001)
    }

    func test_allTimeouts() throws {
        let hop = try XCTUnwrap(TracerouteView.parseHop(" 9  * * *", target: "example.com"))
        XCTAssertEqual(hop.host, "No response")
        XCTAssertEqual(hop.ip, "")
        XCTAssertEqual(hop.status, .timeout)
    }
}

// MARK: - MTU Discovery (#41)

@MainActor
final class MTUProbeRetryTests: XCTestCase {

    func test_eachSizeGetsSeveralTries_stoppingAtFirstReply() {
        let args = MTUDiscoveryView.pingDFArgs(host: "192.0.2.1", payload: 1472)
        XCTAssertEqual(MTUDiscoveryView.probesPerSize, 3)
        XCTAssertEqual(args, ["-c", "3", "-o", "-i", "0.5", "-W", "2000", "-D", "-s", "1472", "192.0.2.1"])
    }

    func test_oneReplyOutOfThree_passes() {
        let out = """
        PING 192.0.2.1 (192.0.2.1): 1472 data bytes
        Request timeout for icmp_seq 0
        1480 bytes from 192.0.2.1: icmp_seq=1 ttl=55 time=9.688 ms

        --- 192.0.2.1 ping statistics ---
        2 packets transmitted, 1 packets received, 50.0% packet loss
        """
        XCTAssertTrue(MTUDiscoveryView.pingPassed(out))
    }

    func test_allThreeLost_fails() {
        let out = """
        PING 192.0.2.1 (192.0.2.1): 1600 data bytes
        Request timeout for icmp_seq 0
        Request timeout for icmp_seq 1

        --- 192.0.2.1 ping statistics ---
        3 packets transmitted, 0 packets received, 100.0% packet loss
        """
        XCTAssertFalse(MTUDiscoveryView.pingPassed(out))
    }
}

// MARK: - MTR (#42)

@MainActor
final class MTRDestinationTests: XCTestCase {

    private let header = "traceroute to example.com (198.51.100.7), 25 hops max, 52 byte packets"

    func test_parseDestination_readsHeader() {
        let out = "traceroute: Warning: example.com has multiple addresses; using 198.51.100.7\n\(header)\n 1  192.0.2.1  1.0 ms\n"
        XCTAssertEqual(MTRModel.parseDestination(out), "198.51.100.7")
        XCTAssertNil(MTRModel.parseDestination(" 1  192.0.2.1  1.0 ms\n"))
    }

    func test_destinationIgnoringUDP_isAddedAfterOneStarRow() {
        let path = ["192.0.2.1", "198.51.100.1", "*", "*", "*", "*"]
        XCTAssertEqual(MTRModel.withDestination(path, destination: "198.51.100.7"),
                       ["192.0.2.1", "198.51.100.1", "*", "198.51.100.7"])
    }

    func test_destinationAlreadyReached_isUnchanged() {
        let path = ["192.0.2.1", "*", "198.51.100.7"]
        XCTAssertEqual(MTRModel.withDestination(path, destination: "198.51.100.7"), path)
    }

    func test_noTrailingStars_destinationAppended() {
        let path = ["192.0.2.1", "198.51.100.1"]
        XCTAssertEqual(MTRModel.withDestination(path, destination: "198.51.100.7"),
                       ["192.0.2.1", "198.51.100.1", "198.51.100.7"])
    }

    func test_emptyPathOrNoDestination_isUnchanged() {
        XCTAssertEqual(MTRModel.withDestination([], destination: "198.51.100.7"), [])
        XCTAssertEqual(MTRModel.withDestination(["192.0.2.1", "*"], destination: nil), ["192.0.2.1", "*"])
    }

    func test_fullTraceThroughParser() {
        let out = "\(header)\n 1  192.0.2.1  1.0 ms\n 2  * \n 3  *\n"
        let path = MTRModel.withDestination(MTRModel.parseTraceroute(out), destination: MTRModel.parseDestination(out))
        XCTAssertEqual(path, ["192.0.2.1", "*", "198.51.100.7"])
    }
}
