// Fixes160B3Tests.swift
// SNAP: Tests for the 1.6 fixes to Shell.stream's line buffer, Packet
// Capture batching, Syslog's sender list, and Routing Hello partial failures
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
@testable import SNAP

// MARK: - Shell.stream line buffer

final class StreamLineBufferTests: XCTestCase {

    /// Collects deliveries on the main thread and records anything that
    /// arrives after the finish call.
    private final class Recorder {
        var lines: [String] = []
        var batches = 0
        var finishes = 0
        var linesAfterFinish = 0
    }

    private func makeBuffer(_ rec: Recorder, interval: TimeInterval = 0, done: XCTestExpectation) -> StreamLineBuffer {
        StreamLineBuffer(minimumInterval: interval, onLines: { lines in
            XCTAssertTrue(Thread.isMainThread)
            if rec.finishes > 0 { rec.linesAfterFinish += lines.count }
            rec.lines += lines
            rec.batches += 1
        }, onFinish: {
            XCTAssertTrue(Thread.isMainThread)
            rec.finishes += 1
            done.fulfill()
        })
    }

    func testLinesSplitAcrossReadsKeepOrderAndLastPartialLine() {
        let rec = Recorder()
        let done = expectation(description: "finish")
        let buf = makeBuffer(rec, done: done)
        buf.append(Data("one\ntw".utf8))
        buf.append(Data("o\n\nthree\nfou".utf8))
        buf.append(Data("r".utf8))
        buf.processExited()
        buf.endOfOutput()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(rec.lines, ["one", "two", "three", "four"])
        XCTAssertEqual(rec.finishes, 1)
    }

    /// The reader and the exit handler run on different threads: hammer
    /// both at once and check nothing is lost, doubled or reordered.
    func testConcurrentReaderAndExitKeepEveryLineOnceInOrder() {
        for _ in 0..<20 {
            let rec = Recorder()
            let done = expectation(description: "finish")
            let buf = makeBuffer(rec, done: done)
            let expected = (0..<2000).map { "line \($0)" } + ["tail"]
            let text = expected.dropLast().map { $0 + "\n" }.joined() + "tail"
            let bytes = Array(text.utf8)
            let group = DispatchGroup()
            DispatchQueue.global().async(group: group) {
                var i = 0
                while i < bytes.count {
                    let n = min(37, bytes.count - i)
                    buf.append(Data(bytes[i..<(i + n)]))
                    i += n
                }
                buf.endOfOutput()
            }
            DispatchQueue.global().async(group: group) {
                buf.processExited()
                buf.processExited()
            }
            group.wait()
            wait(for: [done], timeout: 5)
            XCTAssertEqual(rec.lines, expected)
            XCTAssertEqual(rec.finishes, 1)
            XCTAssertEqual(rec.linesAfterFinish, 0)
        }
    }

    func testFinishWaitsForBothEndOfOutputAndExit() {
        let rec = Recorder()
        let done = expectation(description: "finish")
        let buf = makeBuffer(rec, done: done)
        buf.processExited()
        buf.append(Data("late\n".utf8))  // still in the pipe after the exit
        XCTAssertTrue(buf.needsEndOfOutput)
        let notYet = expectation(description: "no early finish")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            XCTAssertEqual(rec.finishes, 0)
            notYet.fulfill()
        }
        wait(for: [notYet], timeout: 5)
        buf.endOfOutput()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(rec.lines, ["late"])
        XCTAssertFalse(buf.needsEndOfOutput)
    }

    func testMinimumIntervalBatchesLines() {
        let rec = Recorder()
        let done = expectation(description: "finish")
        let buf = makeBuffer(rec, interval: 0.1, done: done)
        for i in 0..<500 { buf.append(Data("p\(i)\n".utf8)) }
        buf.endOfOutput()
        buf.processExited()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(rec.lines, (0..<500).map { "p\($0)" })
        XCTAssertLessThan(rec.batches, 5)
    }

    /// The real thing, with a local shell printing a few thousand lines.
    func testStreamDeliversEveryLineBeforeFinish() {
        let rec = Recorder()
        let done = expectation(description: "finish")
        let script = "i=0; while [ $i -lt 3000 ]; do echo row$i; i=$((i+1)); done; printf end"
        _ = Shell.stream("/bin/sh", args: ["-c", script], onLine: { line in
            if rec.finishes > 0 { rec.linesAfterFinish += 1 }
            rec.lines.append(line)
        }, onFinish: {
            rec.finishes += 1
            done.fulfill()
        })
        wait(for: [done], timeout: 30)
        XCTAssertEqual(rec.lines, (0..<3000).map { "row\($0)" } + ["end"])
        XCTAssertEqual(rec.finishes, 1)
        XCTAssertEqual(rec.linesAfterFinish, 0)
    }

    func testStreamFinishesWhenLaunchFails() {
        let done = expectation(description: "finish")
        let p = Shell.stream("/nonexistent/tool", onLine: { _ in XCTFail("no output expected") },
                             onFinish: { done.fulfill() })
        wait(for: [done], timeout: 5)
        XCTAssertFalse(p.isRunning)
    }
}

// MARK: - Packet Capture batches

final class TcpdumpBatchTests: XCTestCase {

    private let lines = [
        "tcpdump: listening on en0, link-type EN10MB (Ethernet), snapshot length 524288 bytes",
        "2026-11-18 03:06:40.123456 IP (tos 0x0, ttl 64, id 4660, offset 0, flags [DF], proto TCP (6), length 50)",
        "    192.0.2.5.52344 > 198.51.100.46.443: Flags [P.], seq 1000:1010, ack 2000, win 2048, length 10",
        "2026-11-18 03:06:42.123456 IP (tos 0x0, ttl 64, id 4660, offset 0, flags [DF], proto UDP (17), length 57)",
        "    192.0.2.5.53211 > 198.51.100.53.53: 4660+ A? example.com. (29)",
        "2026-11-18 03:06:47.123456 ARP, Ethernet (len 6), IPv4 (len 4), Request who-has 192.0.2.1 tell 192.0.2.5, length 28",
    ]

    func testBatchMatchesLineByLineAndKeepsNewestRows() {
        var one: [CapturedPacket] = []
        var added = 0
        for line in lines where TcpdumpParser.ingest(line, into: &one) == .packet { added += 1 }

        var batched: [CapturedPacket] = []
        let result = TcpdumpParser.ingest(lines, into: &batched, max: 100)
        XCTAssertEqual(result.added, added)
        XCTAssertNil(result.failure)
        XCTAssertEqual(batched.map(\.raw), one.map(\.raw))

        var capped: [CapturedPacket] = []
        let r2 = TcpdumpParser.ingest(lines, into: &capped, max: 2)
        XCTAssertEqual(r2.added, 3)
        XCTAssertEqual(capped.map(\.number), [2, 3])
        XCTAssertEqual(capped.first?.source, "192.0.2.5.53211")
    }

    func testBatchStopsAtFailure() {
        var rows: [CapturedPacket] = []
        let r = TcpdumpParser.ingest([lines[1], "tcpdump: en9: No such device exists (BIOCSETIF failed)", lines[3]],
                                     into: &rows, max: 100)
        XCTAssertEqual(r.failure, .noSuchInterface)
        XCTAssertEqual(r.added, 1)
        XCTAssertEqual(rows.count, 1)
    }

    func testBatchKeepsLastDiagnostic() {
        var rows: [CapturedPacket] = []
        let r = TcpdumpParser.ingest(["tcpdump: something odd", "tcpdump: something else"], into: &rows, max: 10)
        XCTAssertEqual(r.diagnostic, "something else")
        XCTAssertEqual(r.added, 0)
    }
}

// MARK: - Syslog senders

final class SyslogConnectionPruneTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    func testIdleSendersAreClosed() {
        let seen: [(id: Int, at: Date)] = [(1, now.addingTimeInterval(-500)), (2, now.addingTimeInterval(-10)), (3, now)]
        XCTAssertEqual(SyslogReceiverModel.connectionsToClose(seen, now: now, idleLimit: 120, cap: 256), [1])
    }

    func testCapClosesQuietestFirst() {
        let seen: [(id: Int, at: Date)] = (0..<10).map { ($0, now.addingTimeInterval(Double($0) - 10)) }
        XCTAssertEqual(SyslogReceiverModel.connectionsToClose(seen, now: now, idleLimit: 120, cap: 7), [0, 1, 2])
    }

    func testNothingClosedWhenUnderLimits() {
        let seen: [(id: Int, at: Date)] = [(1, now), (2, now)]
        XCTAssertTrue(SyslogReceiverModel.connectionsToClose(seen, now: now, idleLimit: 120, cap: 256).isEmpty)
    }

    /// A sender using a new source port for every message stays bounded.
    func testNewPortPerMessageStaysBounded() {
        var seen: [(id: Int, at: Date)] = []
        for i in 0..<5000 {
            let t = now.addingTimeInterval(Double(i) * 0.01)
            seen.append((i, t))
            let close = SyslogReceiverModel.connectionsToClose(seen, now: t, idleLimit: 120, cap: 256)
            seen.removeAll { close.contains($0.id) }
        }
        XCTAssertLessThanOrEqual(seen.count, 256)
        XCTAssertEqual(seen.last?.id, 4999)
    }
}

// MARK: - Routing Hello partial failure

final class RoutingHelloPartialFailureTests: XCTestCase {
    func testOneFailedListenerIsNamed() {
        XCTAssertEqual(RoutingHelloModel.partialFailureMessage(failed: [.hsrpV2], working: [.glbp, .hsrpV1]),
                       "SNAP couldn't listen for HSRPv2, so those routers won't show up here. Still listening for HSRPv1 and GLBP.")
    }

    func testTwoFailedListeners() {
        XCTAssertEqual(RoutingHelloModel.partialFailureMessage(failed: [.glbp, .hsrpV1], working: [.hsrpV2]),
                       "SNAP couldn't listen for HSRPv1 and GLBP, so those routers won't show up here. Still listening for HSRPv2.")
    }
}
