// Fixes1511RadioTests.swift
// SNAP: Tests for the 1.5.11 fixes to Wi-Fi Analyzer (connected radio) and Routing Hello (HSRPv2 and GLBP fields)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
@testable import SNAP

@MainActor
final class Fixes1511RadioTests: XCTestCase {

    // MARK: - Wi-Fi Analyzer: which radio is connected

    private typealias Link = WiFiAnalyzerModel.ConnectedLink

    // Placeholder network and access points (documentation MAC range)
    private let net = "ExampleNet"
    private let ap5 = "00:00:5e:00:53:05"
    private let ap24 = "00:00:5e:00:53:24"

    private func connected(_ ssid: String, _ bssid: String?, _ channel: Int, _ band: WiFiBand,
                           _ link: Link) -> Bool {
        WiFiAnalyzerModel.isConnected(ssid: ssid, bssid: bssid, channel: channel, band: band, link: link)
    }

    func testOnlyTheJoinedBSSIDIsConnected() {
        let link = Link(ssid: net, bssid: ap5, channel: 36, band: .fiveGHz)
        XCTAssertTrue(connected(net, ap5, 36, .fiveGHz, link))
        // Same name, other band of the same router
        XCTAssertFalse(connected(net, ap24, 6, .twoGHz, link))
        // Same name and channel, a different mesh node
        XCTAssertFalse(connected(net, "00:00:5e:00:53:99", 36, .fiveGHz, link))
    }

    func testBSSIDMatchIgnoresCaseAndLeadingZeros() {
        let link = Link(ssid: net, bssid: "0:0:5E:0:53:5", channel: 36, band: .fiveGHz)
        XCTAssertTrue(connected(net, ap5, 36, .fiveGHz, link))
        XCTAssertEqual(WiFiAnalyzerModel.normalizedBSSID("0:0:5E:0:53:5"), ap5)
    }

    func testUnusableBSSIDsAreTreatedAsMissing() {
        XCTAssertNil(WiFiAnalyzerModel.normalizedBSSID(nil))
        XCTAssertNil(WiFiAnalyzerModel.normalizedBSSID(""))
        XCTAssertNil(WiFiAnalyzerModel.normalizedBSSID("00:00:00:00:00:00"))
        XCTAssertNil(WiFiAnalyzerModel.normalizedBSSID("00:00:5e:00:53"))
        XCTAssertNil(WiFiAnalyzerModel.normalizedBSSID("zz:00:5e:00:53:01"))
    }

    func testWithoutBSSIDsTheNameAndChannelDecide() {
        let link = Link(ssid: net, bssid: nil, channel: 36, band: .fiveGHz)
        XCTAssertTrue(connected(net, nil, 36, .fiveGHz, link))
        XCTAssertFalse(connected(net, nil, 6, .twoGHz, link))
        XCTAssertFalse(connected("OtherNet", nil, 36, .fiveGHz, link))
        // A scanned row without a BSSID falls back the same way
        let withBSSID = Link(ssid: net, bssid: ap5, channel: 36, band: .fiveGHz)
        XCTAssertTrue(connected(net, nil, 36, .fiveGHz, withBSSID))
        XCTAssertFalse(connected(net, nil, 6, .twoGHz, withBSSID))
    }

    func testChannelNumbersRepeatedAcrossBandsAreToldApart() {
        // Channel 5 exists in both 2.4 GHz and 6 GHz
        let link = Link(ssid: net, bssid: nil, channel: 5, band: .sixGHz)
        XCTAssertTrue(connected(net, nil, 5, .sixGHz, link))
        XCTAssertFalse(connected(net, nil, 5, .twoGHz, link))
    }

    func testNotJoinedMeansNothingIsConnected() {
        let link = Link(ssid: nil, bssid: nil, channel: nil, band: nil)
        XCTAssertFalse(connected(net, nil, 36, .fiveGHz, link))
        XCTAssertFalse(connected(net, ap5, 36, .fiveGHz, link))
    }

    func testNameAloneOnlyWhenNoChannelIsKnown() {
        let link = Link(ssid: net, bssid: nil, channel: nil, band: nil)
        XCTAssertTrue(connected(net, ap24, 6, .twoGHz, link))
        XCTAssertFalse(connected("OtherNet", ap24, 6, .twoGHz, link))
    }

    // MARK: - Routing Hello: HSRPv2 Group State TLV

    /// An HSRPv2 Hello as a Cisco router sends it: the Group State TLV
    /// (type 1, length 40) followed by a Text Authentication TLV (type 3,
    /// length 8), laid out field by field as Wireshark decodes it.
    private func hsrpv2Packet(state: UInt8 = 16, group: UInt16 = 10, priority: UInt32 = 110,
                              ipVersion: UInt8 = 4, vip: [UInt8] = [192, 0, 2, 1]) -> Data {
        var b: [UInt8] = [1, 40]
        b += [2, 0, state, ipVersion]                        // version, opcode Hello, state, IP version
        b += [UInt8(group >> 8), UInt8(group & 0xff)]        // group
        b += [0x00, 0x00, 0x5e, 0x00, 0x53, 0x01]            // identifier (sender MAC)
        b += withUnsafeBytes(of: priority.bigEndian, Array.init)
        b += withUnsafeBytes(of: UInt32(3000).bigEndian, Array.init)   // hello time, ms
        b += withUnsafeBytes(of: UInt32(10000).bigEndian, Array.init)  // hold time, ms
        b += vip + [UInt8](repeating: 0, count: 16 - vip.count)       // virtual IP, 16 bytes
        precondition(b.count == 42)
        b += [3, 8] + Array("cisco".utf8) + [0, 0, 0]       // Text Authentication TLV
        return Data(b)
    }

    func testHSRPv2ReadsPriorityAndVirtualIPFromTheRightFields() throws {
        let sp = try XCTUnwrap(parseHSRPv2(hsrpv2Packet(), "192.0.2.2"))
        XCTAssertEqual(sp.proto, .hsrpV2)
        XCTAssertEqual(sp.group, 10)
        XCTAssertEqual(sp.priority, 110)
        XCTAssertEqual(sp.state, "Active")
        XCTAssertEqual(sp.virtualIP, "192.0.2.1")
        XCTAssertEqual(sp.id, "HSRPv2|192.0.2.2|10")
    }

    func testHSRPv2PriorityUsesAllFourBytes() throws {
        let sp = try XCTUnwrap(parseHSRPv2(hsrpv2Packet(state: 8, group: 4095, priority: 255), "192.0.2.3"))
        XCTAssertEqual(sp.priority, 255)
        XCTAssertEqual(sp.group, 4095)
        XCTAssertEqual(sp.state, "Standby")
    }

    func testHSRPv2IPv6VirtualAddress() throws {
        var v6 = [UInt8](repeating: 0, count: 16)
        v6[0] = 0xfe; v6[1] = 0x80; v6[15] = 1
        let sp = try XCTUnwrap(parseHSRPv2(hsrpv2Packet(ipVersion: 6, vip: v6), "192.0.2.2"))
        XCTAssertEqual(sp.virtualIP, "fe80::1")
    }

    func testHSRPv2ShortGroupStateIsNotASpeaker() {
        var b = [UInt8](hsrpv2Packet().prefix(42))
        b[1] = 38
        XCTAssertNil(parseHSRPv2(Data(b.prefix(40)), "192.0.2.2"))
    }

    // MARK: - Routing Hello: GLBP Hello TLV

    /// A GLBP packet with a Hello TLV laid out as Wireshark decodes it:
    /// 12-byte header, then type 1, length (including type and length),
    /// unknown, VG state, unknown, priority, unknown (2), hello and hold
    /// intervals (4 each), redirect and timeout (2 each), unknown (2),
    /// address type, address length, address.
    private func glbpHello(group: UInt16 = 7, state: UInt8 = 32, priority: UInt8 = 150,
                           addrType: UInt8 = 1, addr: [UInt8] = [192, 0, 2, 1]) -> Data {
        var b: [UInt8] = [1, 0, UInt8(group >> 8), UInt8(group & 0xff), 0, 0,
                          0x00, 0x00, 0x5e, 0x00, 0x53, 0x01]
        var tlv: [UInt8] = [1, UInt8(24 + addr.count), 0, state, 0, priority, 0, 0]
        tlv += withUnsafeBytes(of: UInt32(3000).bigEndian, Array.init)   // hello interval, ms
        tlv += withUnsafeBytes(of: UInt32(10000).bigEndian, Array.init)  // hold interval, ms
        tlv += [0x02, 0x58, 0x38, 0x40, 0, 0]                            // redirect 600 s, timeout 14400 s
        tlv += [addrType, UInt8(addr.count)] + addr
        b += tlv
        b += [2, 4, 0, 0]                                                 // a Request/Response TLV after it
        return Data(b)
    }

    func testGLBPHelloReadsStateAndPriorityFromTheRightFields() throws {
        let sp = try XCTUnwrap(parseGLBP(glbpHello(), "192.0.2.2"))
        XCTAssertTrue(sp.hasDetails)
        XCTAssertEqual(sp.group, 7)
        XCTAssertEqual(sp.state, "Active")
        XCTAssertEqual(sp.priority, 150)
        XCTAssertEqual(sp.virtualIP, "192.0.2.1")
    }

    func testGLBPStandbyHello() throws {
        let sp = try XCTUnwrap(parseGLBP(glbpHello(state: 16, priority: 100), "192.0.2.3"))
        XCTAssertEqual(sp.state, "Standby")
        XCTAssertEqual(sp.priority, 100)
    }

    func testGLBPIPv6VirtualAddress() throws {
        var v6 = [UInt8](repeating: 0, count: 16)
        v6[0] = 0x20; v6[1] = 0x01; v6[2] = 0x0d; v6[3] = 0xb8; v6[15] = 1
        let sp = try XCTUnwrap(parseGLBP(glbpHello(addrType: 2, addr: v6), "192.0.2.2"))
        XCTAssertEqual(sp.virtualIP, "2001:db8::1")
    }
}
