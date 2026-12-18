// Fixes160L6bTests.swift
// SNAP: Tests for the 1.6 fixes to Syslog export, pause, facility filter
// and RFC 5424 parsing, Active Connections' IPv6 fill-in and State menu,
// and the launchd fallback's leftover files
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
@testable import SNAP

// MARK: - Syslog receiver

@MainActor
final class SyslogL6bTests: XCTestCase {

    private func entry(_ pri: Int, _ text: String) -> SyslogEntry {
        parseSyslog("<\(pri)>Jan  5 10:00:00 sw01.example.com app: \(text)", sourceIP: "192.0.2.10")
    }

    func testExportHasOnlyTheShownMessages() {
        let model = SyslogReceiverModel()
        model.receive(entry(11, "disk failed"))    // user.err
        model.receive(entry(15, "noise"))          // user.debug
        model.minSeverity = .warning
        let text = model.exportText()
        XCTAssertTrue(text.contains("disk failed"))
        XCTAssertFalse(text.contains("noise"))
        XCTAssertTrue(text.contains("1 of 2 messages shown (filtered)"))

        model.minSeverity = .debug
        let all = model.exportText()
        XCTAssertTrue(all.contains("noise"))
        XCTAssertTrue(all.contains("2 messages shown"))
        XCTAssertFalse(all.contains("filtered"))
    }

    func testPauseHoldsMessagesAndResumeShowsThem() {
        let model = SyslogReceiverModel()
        model.receive(entry(14, "before"))
        model.isPaused = true
        model.receive(entry(14, "during 1"))
        model.receive(entry(14, "during 2"))
        XCTAssertEqual(model.entries.map(\.message), ["before"])
        XCTAssertEqual(model.held.count, 2)
        XCTAssertEqual(model.receivedCount, 3)

        model.isPaused = false
        XCTAssertEqual(model.entries.map(\.message), ["before", "during 1", "during 2"])
        XCTAssertTrue(model.held.isEmpty)
    }

    func testHeldMessagesKeepTheCap() {
        let model = SyslogReceiverModel()
        for i in 0..<5000 { model.receive(entry(14, "old \(i)")) }
        model.isPaused = true
        for i in 0..<5001 { model.receive(entry(14, "new \(i)")) }
        XCTAssertEqual(model.held.count, 5000)
        model.isPaused = false
        XCTAssertEqual(model.entries.count, 5000)
        XCTAssertEqual(model.entries.first?.message, "new 1")
        XCTAssertEqual(model.entries.last?.message, "new 5000")
    }

    func testStopShowsHeldMessages() {
        let model = SyslogReceiverModel()
        model.isPaused = true
        model.receive(entry(14, "held"))
        model.stop()
        XCTAssertFalse(model.isPaused)
        XCTAssertEqual(model.entries.map(\.message), ["held"])
    }

    func testClearDropsHeldMessages() {
        let model = SyslogReceiverModel()
        model.isPaused = true
        model.receive(entry(14, "held"))
        model.clear()
        model.isPaused = false
        XCTAssertTrue(model.entries.isEmpty)
    }

    func testFacilityFilterListsEveryNamedFacility() {
        let choices = SyslogFacility.filterChoices
        for f in [SyslogFacility.mail, .lpr, .news, .uucp, .cron, .ftp] {
            XCTAssertTrue(choices.contains(f), f.label)
        }
        XCTAssertEqual(choices.count, 20)
        XCTAssertEqual(Set(choices.map(\.rawValue)).count, choices.count)
        XCTAssertFalse(choices.contains(.other))
    }
}

// MARK: - RFC 5424 parsing

final class Syslog5424L6bTests: XCTestCase {

    func testNoStructuredDataLeavesOnlyTheMessage() {
        let e = parseSyslog("<34>1 2026-05-12T22:14:15.003Z host.example.com su - ID47 - 'su root' failed",
                            sourceIP: "192.0.2.5")
        XCTAssertEqual(e.message, "'su root' failed")
        XCTAssertEqual(e.host, "host.example.com")
        XCTAssertEqual(e.tag, "su")
        XCTAssertEqual(e.timestamp, "2026-05-12T22:14:15.003Z")
    }

    func testStructuredDataWithSpacesIsSkipped() {
        let raw = #"<165>1 2026-10-11T22:14:15.003Z host.example.com evntslog - ID47 [exampleSDID@32473 iut="3" eventSource="Application" eventID="1011"][examplePriority@32473 class="high"] An application event log entry"#
        let e = parseSyslog(raw, sourceIP: "192.0.2.5")
        XCTAssertEqual(e.message, "An application event log entry")
        XCTAssertEqual(e.tag, "evntslog")
    }

    func testEscapedCharactersInsideStructuredData() {
        let raw = #"<14>1 2026-10-11T22:14:15Z host.example.com app 12 m1 [id@1 note="a \] b \" c [x]"] hello there"#
        XCTAssertEqual(parseSyslog(raw, sourceIP: "192.0.2.5").message, "hello there")
    }

    func testStructuredDataOnlyHasAnEmptyMessage() {
        let raw = #"<14>1 2026-10-11T22:14:15Z host.example.com app 12 m1 [id@1 k="v"]"#
        XCTAssertEqual(parseSyslog(raw, sourceIP: "192.0.2.5").message, "")
    }

    func testShortLinesDontUseAHeaderFieldAsTheMessage() {
        let five = parseSyslog("<14>1 2026-10-11T22:14:15Z host.example.com app 1234", sourceIP: "192.0.2.5")
        XCTAssertEqual(five.message, "")
        XCTAssertEqual(five.tag, "app")
        let six = parseSyslog("<14>1 2026-10-11T22:14:15Z host.example.com app 1234 ID9", sourceIP: "192.0.2.5")
        XCTAssertEqual(six.message, "")
        let seven = parseSyslog("<14>1 2026-10-11T22:14:15Z host.example.com app 1234 ID9 -", sourceIP: "192.0.2.5")
        XCTAssertEqual(seven.message, "")
    }

    func testNilValuesAndBOM() {
        let e = parseSyslog("<14>1 - - - - - - \u{FEFF}plain text", sourceIP: "192.0.2.5")
        XCTAssertEqual(e.host, "")
        XCTAssertEqual(e.tag, "")
        XCTAssertEqual(e.timestamp, "")
        XCTAssertEqual(e.message, "plain text")
    }

    func testRFC3164Unchanged() {
        let e = parseSyslog("<13>May 11 22:14:15 sw01 STP: port down", sourceIP: "192.0.2.5")
        XCTAssertEqual(e.tag, "STP")
        XCTAssertEqual(e.message, "port down")
    }
}

// MARK: - Active Connections

final class ConnectionsL6bTests: XCTestCase {

    private func row(local: String, port: String = "1024", pid: String = "4242") -> Connection {
        Connection(proto: "tcp6", localAddr: local, localPort: port,
                   remoteAddr: "::1", remotePort: "443", state: "ESTABLISHED",
                   pid: pid, process: "x")
    }

    func testFullScanSkippedWhileTheSameRowsStayUnresolved() {
        var fullScans = 0
        let rows = [row(local: "2001:db8:aa:bb:c")]
        let first = ConnectionTableModel.fillInIPv6Tracked(rows, named: { _ in [] },
                                                           everyone: { fullScans += 1; return [] })
        XCTAssertEqual(fullScans, 1)
        XCTAssertEqual(first.unresolved.count, 1)
        XCTAssertTrue(first.rows[0].localCut)

        let second = ConnectionTableModel.fillInIPv6Tracked(rows, skipFullScan: first.unresolved,
                                                            named: { _ in [] },
                                                            everyone: { fullScans += 1; return [] })
        XCTAssertEqual(fullScans, 1)
        XCTAssertEqual(second.unresolved, first.unresolved)
        XCTAssertTrue(second.rows[0].localCut)

        // A new cut-short row brings the full read back
        let more = rows + [row(local: "2001:db8:cc:dd:e", port: "2048")]
        let third = ConnectionTableModel.fillInIPv6Tracked(more, skipFullScan: second.unresolved,
                                                           named: { _ in [] },
                                                           everyone: { fullScans += 1; return [] })
        XCTAssertEqual(fullScans, 2)
        XCTAssertEqual(third.unresolved.count, 2)
    }

    func testFullScanStillFillsInAndLeavesNothingUnresolved() {
        let full = SocketTable.Socket(pid: 77, localPort: 1024, remotePort: 443,
                                      local: "2001:db8:aa:bb:cc::1", remote: "::1",
                                      proto: "tcp6", state: "ESTABLISHED")
        let out = ConnectionTableModel.fillInIPv6Tracked([row(local: "2001:db8:aa:bb:c")],
                                                         named: { _ in [] }, everyone: { [full] })
        XCTAssertEqual(out.rows[0].localAddr, "2001:db8:aa:bb:cc::1")
        XCTAssertFalse(out.rows[0].localCut)
        XCTAssertTrue(out.unresolved.isEmpty)
    }

    func testFoundByOwnerNeedsNoFullScan() {
        var fullScans = 0
        let full = SocketTable.Socket(pid: 4242, localPort: 1024, remotePort: 443,
                                      local: "2001:db8:aa:bb:cc::1", remote: "::1",
                                      proto: "tcp6", state: "ESTABLISHED")
        let out = ConnectionTableModel.fillInIPv6Tracked([row(local: "2001:db8:aa:bb:c")],
                                                         named: { _ in [full] },
                                                         everyone: { fullScans += 1; return [] })
        XCTAssertEqual(fullScans, 0)
        XCTAssertEqual(out.rows[0].localAddr, "2001:db8:aa:bb:cc::1")
    }

    func testChosenStateStaysInTheMenuAfterItsRowsGo() {
        let model = ConnectionTableModel()
        model.connections = [row(local: "::1")]
        model.filterState = "SYN_SENT"
        XCTAssertEqual(model.allStates, ["All", "ESTABLISHED", "SYN_SENT"])
        XCTAssertTrue(model.filtered.isEmpty)
        model.filterState = "All"
        XCTAssertEqual(model.allStates, ["All", "ESTABLISHED"])
    }
}

// MARK: - launchd fallback leftovers

final class LaunchdLeftoverL6bTests: XCTestCase {

    func testStaleOutputFilesAreRemoved() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("snap-l6b-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let now = Date()
        let old = now.addingTimeInterval(-600)
        let files: [(String, Date)] = [
            ("snap-list-A.txt", old), ("snap-list-B.txt.tmp", old),
            ("snap-list-C.txt", now), ("other.txt", old),
        ]
        for (name, date) in files {
            let path = dir.appendingPathComponent(name).path
            XCTAssertTrue(fm.createFile(atPath: path, contents: Data("x".utf8)))
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: path)
        }

        Shell.removeStaleLaunchdOutput(in: dir, now: now)
        let left = try fm.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(left, ["other.txt", "snap-list-C.txt"])
    }
}
