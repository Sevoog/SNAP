// Fixes1511BoardTests.swift
// SNAP: Tests for the 1.5.11 Status Board and bandwidth fixes
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// 1.5.11 fixes: Status Board monitors run only while a board shows them,
// Top Talkers reads this macOS's nettop output, live bandwidth follows the
// default-route interface, and traffic counters are 64-bit. All inputs are
// made up here. Nothing reads real traffic numbers, processes, preferences
// or the Keychain.

import XCTest
import Darwin
@testable import SNAP

// MARK: - 64-bit interface counters

final class InterfaceCounters64Tests: XCTestCase {

    /// One RTM_IFINFO2 message followed by a sockaddr_dl naming `name`.
    private func ifinfo2(name: String, index: UInt16, flags: Int32,
                         rxBytes: UInt64, txBytes: UInt64, mtu: UInt32) -> [UInt8] {
        var msg = if_msghdr2()
        msg.ifm_version = UInt8(RTM_VERSION)
        msg.ifm_type = UInt8(RTM_IFINFO2)
        msg.ifm_addrs = RTA_IFP
        msg.ifm_flags = flags
        msg.ifm_index = index
        msg.ifm_data.ifi_mtu = mtu
        msg.ifm_data.ifi_ibytes = rxBytes
        msg.ifm_data.ifi_obytes = txBytes
        msg.ifm_data.ifi_ipackets = 7
        msg.ifm_data.ifi_opackets = 9
        msg.ifm_data.ifi_ierrors = UInt64(UInt32.max) + 10   // clamps, doesn't trap

        let nameBytes = Array(name.utf8)
        var sdl: [UInt8] = [0, UInt8(AF_LINK), UInt8(index & 0xff), UInt8(index >> 8),
                            0, UInt8(nameBytes.count), 0, 0]
        sdl += nameBytes
        while sdl.count % 4 != 0 { sdl.append(0) }
        sdl[0] = UInt8(sdl.count)

        var bytes = withUnsafeBytes(of: &msg) { Array($0) }
        bytes += sdl
        let len = UInt16(bytes.count)
        bytes[0] = UInt8(len & 0xff); bytes[1] = UInt8(len >> 8)
        return bytes
    }

    /// A message of another type, which the parser must skip.
    private func otherMessage() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 20)
        bytes[0] = 20
        bytes[2] = UInt8(RTM_VERSION)
        bytes[3] = UInt8(RTM_NEWADDR)
        return bytes
    }

    func testParseReadsCountersAbove4GiB() {
        let up = Int32(IFF_UP | IFF_RUNNING)
        let big: UInt64 = 5 * 1024 * 1024 * 1024 + 123       // past the 32-bit limit
        let buf = ifinfo2(name: "tst0", index: 41, flags: up, rxBytes: big, txBytes: 42, mtu: 1500)
            + otherMessage()
            + ifinfo2(name: "tst12", index: 42, flags: 0, rxBytes: 1, txBytes: big * 2, mtu: 9000)

        let out = buf.withUnsafeBytes { InterfaceCounters.parse($0) }

        XCTAssertEqual(out.map(\.name), ["tst0", "tst12"])
        XCTAssertEqual(out[0].traffic.rxBytes, big)
        XCTAssertEqual(out[0].traffic.txBytes, 42)
        XCTAssertEqual(out[0].traffic.rxPackets, 7)
        XCTAssertEqual(out[0].traffic.txPackets, 9)
        XCTAssertEqual(out[0].traffic.rxErrors, UInt32.max)
        XCTAssertEqual(out[0].mtu, 1500)
        XCTAssertTrue(out[0].isUp)
        XCTAssertEqual(out[1].traffic.txBytes, big * 2)
        XCTAssertEqual(out[1].mtu, 9000)
        XCTAssertFalse(out[1].isUp)
    }

    func testParseStopsOnTruncatedMessage() {
        let full = ifinfo2(name: "tst0", index: 41, flags: 0, rxBytes: 1, txBytes: 2, mtu: 1500)
        let cut = Array(full.prefix(full.count - 3))
        XCTAssertTrue(cut.withUnsafeBytes { InterfaceCounters.parse($0) }.isEmpty)
        XCTAssertTrue([UInt8]().withUnsafeBytes { InterfaceCounters.parse($0) }.isEmpty)
    }

    func testReadAllFindsLoopback() {
        // Only checks that the sysctl read works; no counter values.
        let all = InterfaceCounters.readAll()
        XCTAssertTrue(all.contains { $0.name == "lo0" })
        XCTAssertNotNil(InterfaceCounters.bytes("lo0"))
        XCTAssertNil(InterfaceCounters.bytes("nosuchif99"))
    }

    func testDeltaTreatsBackwardsAsReset() {
        XCTAssertEqual(InterfaceCounters.delta(100, 250), 150)
        XCTAssertEqual(InterfaceCounters.delta(7, 7), 0)
        XCTAssertNil(InterfaceCounters.delta(250, 100))
        // The old 32-bit wrap point is an ordinary step now.
        XCTAssertEqual(InterfaceCounters.delta(UInt64(UInt32.max) - 5, UInt64(UInt32.max) + 5), 10)
    }

    func testRateTrackerSkipsFirstChangeAndReset() {
        var t = InterfaceRateTracker()
        let t0 = Date(timeIntervalSince1970: 1_000)

        XCTAssertNil(t.rate(interface: "tst0", counters: (1_000, 500), at: t0), "first reading")
        let r = t.rate(interface: "tst0", counters: (3_000, 1_500), at: t0.addingTimeInterval(2))
        XCTAssertEqual(r?.rx, 1_000)
        XCTAssertEqual(r?.tx, 500)

        // Counter reset: skipped, never a huge rate.
        XCTAssertNil(t.rate(interface: "tst0", counters: (10, 10), at: t0.addingTimeInterval(3)))
        XCTAssertEqual(t.rate(interface: "tst0", counters: (110, 60), at: t0.addingTimeInterval(4))?.rx, 100)

        // Interface change: skipped, then rates on the new one.
        XCTAssertNil(t.rate(interface: "tst1", counters: (9_000_000, 0), at: t0.addingTimeInterval(5)))
        XCTAssertEqual(t.interface, "tst1")
        XCTAssertEqual(t.rate(interface: "tst1", counters: (9_000_400, 0), at: t0.addingTimeInterval(6))?.rx, 400)

        // Interface gone: 0 B/s, then a fresh start.
        let gone = t.rate(interface: "tst1", counters: nil, at: t0.addingTimeInterval(7))
        XCTAssertEqual(gone?.rx, 0)
        XCTAssertEqual(gone?.tx, 0)
        XCTAssertNil(t.rate(interface: "tst1", counters: (5, 5), at: t0.addingTimeInterval(8)))

        // No time passed: skipped.
        XCTAssertNil(t.rate(interface: "tst1", counters: (6, 6), at: t0.addingTimeInterval(8)))

        t.reset()
        XCTAssertNil(t.rate(interface: "tst1", counters: (7, 7), at: t0.addingTimeInterval(9)))
    }
}

// MARK: - Default-route interface

final class BandwidthInterfaceTests: XCTestCase {

    func testBandwidthMonitorStartsOnDefaultRouteInterface() {
        XCTAssertEqual(BandwidthMonitor.initialInterface(defaultRoute: "en7", available: ["en0", "en7"]), "en7")
        // Default route not in the picker (a VPN tunnel): keep en0.
        XCTAssertEqual(BandwidthMonitor.initialInterface(defaultRoute: "utun3", available: ["en0", "en7"]), "en0")
        XCTAssertEqual(BandwidthMonitor.initialInterface(defaultRoute: nil, available: ["en0"]), "en0")
        // No en0 at all: the first listed, not a blank picker.
        XCTAssertEqual(BandwidthMonitor.initialInterface(defaultRoute: nil, available: ["en1", "en2"]), "en1")
        XCTAssertEqual(BandwidthMonitor.initialInterface(defaultRoute: nil, available: []), "en0")
    }

    func testStatusBoardInterfaceLabel() {
        XCTAssertEqual(BandwidthDashMonitor.label(for: "en1", wifi: "en1"), "en1 · Wi-Fi")
        XCTAssertEqual(BandwidthDashMonitor.label(for: "en0", wifi: "en1"), "en0 · Ethernet")
        XCTAssertEqual(BandwidthDashMonitor.label(for: "en5", wifi: nil), "en5 · Ethernet")
        XCTAssertEqual(BandwidthDashMonitor.label(for: "utun4", wifi: "en0"), "utun4 · VPN")
        XCTAssertEqual(BandwidthDashMonitor.label(for: "bridge0", wifi: "en0"), "bridge0")
    }
}

// MARK: - Top Talkers

final class TopTalkersParserTests: XCTestCase {

    /// Shaped like `nettop -P -L 2 -s 1 -d -x -J bytes_in,bytes_out`.
    private let twoSamples = """
    ,bytes_in,bytes_out,
    appalpha.101,5000000,2000000,
    appbeta.202,900,100,
    ,bytes_in,bytes_out,
    appalpha.101,4000,1000,
    appbeta.202,0,0,
    App With Spaces.303,700,0,
    odd,name.404,10,20,
    appc.505,3,0,
    appd.606,0,2,
    appe.707,1,1,
    nopid,5,5,
    """

    func testParsesSecondSampleOnly() throws {
        let talkers = try XCTUnwrap(TopTalkersMonitor.parse(output: twoSamples))
        XCTAssertEqual(talkers.count, 5)
        XCTAssertEqual(talkers[0].name, "appalpha")
        XCTAssertEqual(talkers[0].pid, 101)
        XCTAssertEqual(talkers[0].rxRate, 4000)
        XCTAssertEqual(talkers[0].txRate, 1000)
        XCTAssertEqual(talkers[1].name, "App With Spaces")
        XCTAssertEqual(talkers[1].pid, 303)
        XCTAssertEqual(talkers[2].name, "odd,name")
        XCTAssertEqual(talkers[2].pid, 404)
        // Idle processes and rows without a PID are left out.
        XCTAssertFalse(talkers.contains { $0.name == "appbeta" || $0.name == "nopid" })
    }

    func testNoActivityIsAnEmptyListNotAnError() throws {
        let idle = ",bytes_in,bytes_out,\nappalpha.101,10,10,\n,bytes_in,bytes_out,\nappalpha.101,0,0,\n"
        XCTAssertEqual(try XCTUnwrap(TopTalkersMonitor.parse(output: idle)).count, 0)
    }

    func testUnreadableOutputIsNil() {
        XCTAssertNil(TopTalkersMonitor.parse(output: ""))
        XCTAssertNil(TopTalkersMonitor.parse(output: ",bytes_in,bytes_out,\nappalpha.101,1,1,\n"))
        XCTAssertNil(TopTalkersMonitor.parse(output: "nettop: illegal option -- k\nusage: nettop [-ncd]\n"))
    }

    func testArgumentsAreOnesNettopAccepts() {
        let args = TopTalkersMonitor.nettopArguments
        XCTAssertFalse(args.contains("-k"))
        XCTAssertTrue(args.contains("-d"))
        XCTAssertEqual(args.firstIndex(of: "-J").map { args[$0 + 1] }, "bytes_in,bytes_out")
        XCTAssertEqual(args.firstIndex(of: "-L").map { args[$0 + 1] }, "2")
    }

    func testErrorNotesAreHonest() {
        XCTAssertNil(TopTalkersMonitor.errorNote(launched: true, status: 0, parsed: true))
        XCTAssertEqual(TopTalkersMonitor.errorNote(launched: false, status: -1, parsed: false),
                       "Couldn't start nettop.")
        XCTAssertEqual(TopTalkersMonitor.errorNote(launched: true, status: 64, parsed: false),
                       "nettop failed (exit 64).")
        XCTAssertEqual(TopTalkersMonitor.errorNote(launched: true, status: 0, parsed: false),
                       "Couldn't read nettop's output.")
        for note in [TopTalkersMonitor.errorNote(launched: false, status: -1, parsed: false),
                     TopTalkersMonitor.errorNote(launched: true, status: 64, parsed: false),
                     TopTalkersMonitor.errorNote(launched: true, status: 0, parsed: false)] {
            XCTAssertFalse(note?.contains("Full Disk Access") ?? true)
        }
    }
}

// MARK: - Board-only monitors

@MainActor
final class BoardSamplerTests: XCTestCase {

    func testRunsOnlyWhileBoardShowsTheView() {
        defer { BoardSampler.setBoardVisible(false) }
        BoardSampler.setBoardVisible(false)
        var fires = 0
        let s = BoardSampler(firstAfter: 0, every: 3600) { _ in fires += 1 }

        s.viewAppeared()
        XCTAssertFalse(s.isRunning, "board hidden")
        XCTAssertEqual(fires, 0)

        BoardSampler.setBoardVisible(true)
        XCTAssertTrue(s.isRunning)
        XCTAssertEqual(fires, 1, "first run right away")

        BoardSampler.setBoardVisible(false)
        XCTAssertFalse(s.isRunning, "board closed")

        BoardSampler.setBoardVisible(true)
        XCTAssertTrue(s.isRunning)
        XCTAssertEqual(fires, 2)

        s.viewDisappeared()
        XCTAssertFalse(s.isRunning, "tile removed")
        s.viewDisappeared()   // extra disappear doesn't go negative
        s.viewAppeared()
        XCTAssertTrue(s.isRunning)
        s.viewDisappeared()
        XCTAssertFalse(s.isRunning)
    }

    func testTwoBoardsKeepItRunningUntilBothGo() {
        defer { BoardSampler.setBoardVisible(false) }
        BoardSampler.setBoardVisible(true)
        let s = BoardSampler(firstAfter: 0, every: 3600) { _ in }
        s.viewAppeared()
        s.viewAppeared()
        s.viewDisappeared()
        XCTAssertTrue(s.isRunning)
        s.viewDisappeared()
        XCTAssertFalse(s.isRunning)
    }

    func testDelayedFirstRunIsCancelledByClosing() {
        defer { BoardSampler.setBoardVisible(false) }
        BoardSampler.setBoardVisible(true)
        var fires: [Bool] = []
        let s = BoardSampler(firstAfter: 0.05, every: 3600) { first in fires.append(first) }
        s.viewAppeared()
        XCTAssertTrue(s.isRunning)
        BoardSampler.setBoardVisible(false)

        let pause = expectation(description: "past the first-run delay")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { pause.fulfill() }
        wait(for: [pause], timeout: 2)
        XCTAssertEqual(fires, [], "closed before the first run")

        BoardSampler.setBoardVisible(true)
        let again = expectation(description: "first run after reopening")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { again.fulfill() }
        wait(for: [again], timeout: 2)
        XCTAssertEqual(fires, [true])
        s.viewDisappeared()
    }

    func testMonitorsAreIdleUntilABoardShowsThem() {
        defer { BoardSampler.setBoardVisible(false) }
        BoardSampler.setBoardVisible(false)
        XCTAssertFalse(DNSLatencyMonitor.shared.sampler.isRunning)
        XCTAssertFalse(SystemStatsMonitor.shared.sampler.isRunning)
        XCTAssertFalse(TopTalkersMonitor.shared.sampler.isRunning)
        XCTAssertFalse(PublicIPMonitor.shared.sampler.isRunning)
        // A board alone, with none of their views on screen, starts nothing.
        BoardSampler.setBoardVisible(true)
        XCTAssertFalse(DNSLatencyMonitor.shared.sampler.isRunning)
        XCTAssertFalse(TopTalkersMonitor.shared.sampler.isRunning)
        XCTAssertFalse(PublicIPMonitor.shared.sampler.isRunning)
    }

    func testPublicIPLookupOnlyWhenStale() {
        let now = Date(timeIntervalSince1970: 50_000)
        XCTAssertTrue(PublicIPMonitor.isStale(lastRefresh: nil, now: now))
        XCTAssertFalse(PublicIPMonitor.isStale(lastRefresh: now.addingTimeInterval(-60), now: now))
        XCTAssertTrue(PublicIPMonitor.isStale(lastRefresh: now.addingTimeInterval(-600), now: now))
    }
}
