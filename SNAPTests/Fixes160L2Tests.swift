// Fixes160L2Tests.swift
// SNAP: Tests for the 1.6 low-priority fixes (group L2)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// 1.6 fixes: Ping keeps a capped number of rows with totals for the whole
// run and exports what was run, MTU Discovery rejects sizes ping can't send,
// Port Scan skips a system proxy, Network Health's localhost check is a
// local check, and its port check works with socket numbers past 1024.
// Nothing here reaches past this Mac: the port check test uses loopback.

import XCTest
import Network
import Darwin
@testable import SNAP

// MARK: - Ping rows and totals

final class PingLogTests: XCTestCase {
    func testRowsAreCappedButTotalsCoverTheWholeRun() {
        var log = PingLog(header: "TCP ping example.com port 443", maxRows: 3)
        log.append(PingResult(seq: 1, ms: 10, status: "Open"))
        log.append(PingResult(seq: 2, ms: nil, status: "Timeout"))
        log.append(PingResult(seq: 3, ms: 30, status: "Open"))
        log.append(PingResult(seq: 4, ms: 20, status: "Open"))
        log.append(PingResult(seq: 5, ms: 40, status: "Open"))

        XCTAssertEqual(log.rows.map(\.seq), [3, 4, 5])
        XCTAssertEqual(log.sent, 5)
        XCTAssertEqual(log.received, 4)
        XCTAssertEqual(log.lossPercent, 20, accuracy: 0.001)
        // Min, average and max include the rows that were let go
        XCTAssertEqual(log.minMs, 10, accuracy: 0.001)
        XCTAssertEqual(log.maxMs, 40, accuracy: 0.001)
        XCTAssertEqual(log.avgMs, 25, accuracy: 0.001)
    }

    func testDefaultCapBoundsAnEndlessRun() {
        var log = PingLog(header: "TCP ping example.com port 443")
        for i in 1...(PingLog.defaultMaxRows + 250) {
            log.append(PingResult(seq: i, ms: 5, status: "Open"))
        }
        XCTAssertEqual(log.rows.count, PingLog.defaultMaxRows)
        XCTAssertEqual(log.sent, PingLog.defaultMaxRows + 250)
        XCTAssertEqual(log.rows.last?.seq, PingLog.defaultMaxRows + 250)
    }

    func testSummaryNamesWhatWasRunAndNotesDroppedRows() {
        var log = PingLog(header: "Ping 192.0.2.1", maxRows: 2)
        for i in 1...3 { log.append(PingResult(seq: i, ms: 1, status: "Reply")) }
        let text = log.summaryText()
        XCTAssertTrue(text.hasPrefix("Ping 192.0.2.1\n"))
        XCTAssertTrue(text.contains("sent 3"))
        XCTAssertTrue(text.contains("Rows: the last 2 of 3"))
        XCTAssertTrue(text.hasSuffix("\n\n"))
    }

    func testSummaryHasNoRowsNoteWhenNothingWasDropped() {
        var log = PingLog(header: "Ping 192.0.2.1")
        log.append(PingResult(seq: 1, ms: 1, status: "Reply"))
        XCTAssertFalse(log.summaryText().contains("Rows:"))
    }

    func testEmptyLogHasZeroStats() {
        let log = PingLog(header: "Ping 192.0.2.1")
        XCTAssertEqual(log.sent, 0)
        XCTAssertEqual(log.lossPercent, 0)
        XCTAssertEqual(log.avgMs, 0)
        XCTAssertEqual(log.minMs, 0)
        XCTAssertEqual(log.maxMs, 0)
    }
}

// MARK: - MTU Discovery range

final class MTURangeTests: XCTestCase {
    func testHugeUpperBoundIsRejected() {
        XCTAssertNotNil(MTUDiscoveryView.rangeProblem(lower: 1200, upper: 4_611_686_018_427_387_904))
        XCTAssertNotNil(MTUDiscoveryView.rangeProblem(lower: 1200, upper: Int.max))
        XCTAssertNotNil(MTUDiscoveryView.rangeProblem(lower: 1200, upper: MTUDiscoveryView.maxPayload + 1))
    }

    func testBadOrReversedRangesAreRejected() {
        XCTAssertNotNil(MTUDiscoveryView.rangeProblem(lower: 0, upper: 1472))
        XCTAssertNotNil(MTUDiscoveryView.rangeProblem(lower: -5, upper: 1472))
        XCTAssertNotNil(MTUDiscoveryView.rangeProblem(lower: 1472, upper: 1472))
        XCTAssertNotNil(MTUDiscoveryView.rangeProblem(lower: 1500, upper: 1200))
        XCTAssertNotNil(MTUDiscoveryView.rangeProblem(lower: Int.min, upper: Int.max))
    }

    func testUsableRangesPass() {
        XCTAssertNil(MTUDiscoveryView.rangeProblem(lower: 1200, upper: 1472))
        XCTAssertNil(MTUDiscoveryView.rangeProblem(lower: 1, upper: MTUDiscoveryView.maxPayload))
    }
}

// MARK: - Port Scan and proxies

final class PortScanProxyTests: XCTestCase {
    func testProbesPreferNoProxy() {
        let params = PortScan.parameters()
        XCTAssertTrue(params.preferNoProxies)
    }
}

// MARK: - Network Health localhost check

final class LocalhostCheckTests: XCTestCase {
    func testLoopbackPasses() {
        XCTAssertEqual(DNSHijackProbes.localhostResult(["127.0.0.1"]).status, .ok)
    }

    func testWrongAnswerIsAWarningAboutThisMac() {
        let r = DNSHijackProbes.localhostResult(["192.0.2.10"])
        // A local setting, so it must not count as the network failing
        XCTAssertEqual(r.status, .warning)
        XCTAssertTrue(r.result.contains("/etc/hosts"))
        XCTAssertTrue(r.result.contains("192.0.2.10"))
    }

    func testNoAnswerIsAWarning() {
        XCTAssertEqual(DNSHijackProbes.localhostResult([]).status, .warning)
    }
}

// MARK: - Network Health port check with a high socket number

final class PortCheckHighDescriptorTests: XCTestCase {
    private var fillers: [Int32] = []
    private var listener: Int32 = -1
    private var savedLimit = rlimit()

    override func tearDown() {
        for fd in fillers { close(fd) }
        fillers = []
        if listener >= 0 { close(listener); listener = -1 }
        var lim = savedLimit
        if lim.rlim_cur > 0 { setrlimit(RLIMIT_NOFILE, &lim) }
        super.tearDown()
    }

    /// Opens a loopback listener, then uses up descriptors so the check's
    /// own socket is numbered past 1024, where select()'s fd_set ends.
    func testConnectsWhenSocketNumberIsPast1024() throws {
        getrlimit(RLIMIT_NOFILE, &savedLimit)
        var raised = savedLimit
        raised.rlim_cur = min(max(savedLimit.rlim_cur, 4096), savedLimit.rlim_max)
        guard raised.rlim_cur > 1200, setrlimit(RLIMIT_NOFILE, &raised) == 0 else {
            throw XCTSkip("Can't raise the open-file limit past 1200 here")
        }

        listener = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(listener, 4), 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &len) }
        }
        let port = UInt16(bigEndian: addr.sin_port)

        while true {
            let fd = dup(listener)
            guard fd >= 0 else { break }
            fillers.append(fd)
            if fd >= 1100 { break }
        }
        XCTAssertGreaterThanOrEqual(fillers.last ?? 0, 1100)

        let (ok, _, resolved) = PortBlockingChecks.blockingConnect(host: "127.0.0.1", port: port, timeout: 2)
        XCTAssertTrue(resolved)
        XCTAssertTrue(ok)
    }
}
