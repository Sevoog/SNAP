// Fixes1511DHCPTests.swift
// SNAP: Tests for the 1.5.11 fixes to DHCP lease parsing and Network Info redraws
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
@testable import SNAP

// MARK: - DHCP packet parsing

final class DHCPPacketParserTests: XCTestCase {
    /// Same layout as current macOS `ipconfig getpacket` output, with
    /// documentation addresses in place of real ones.
    private let modernPacket = """
    op = BOOTREPLY
    htype = 1
    flags = 0x0
    hlen = 6
    hops = 0
    xid = 0x12345678
    secs = 0
    ciaddr = 0.0.0.0
    yiaddr = 192.0.2.10
    siaddr = 192.0.2.1
    giaddr = 0.0.0.0
    chaddr = 02:00:00:00:00:01
    sname =
    file =
    options:
    Options count is 10
    dhcp_message_type (uint8): ACK 0x5
    server_identifier (ip): 192.0.2.1
    lease_time (uint32): 0x15180
    renewal_t1_time_value (uint32): 0xa8c0
    rebinding_t2_time_value (uint32): 0x12750
    subnet_mask (ip): 255.255.255.0
    domain_name (string): example.lan
    domain_name_server (ip_mult): {192.0.2.1, 198.51.100.53}
    router (ip_mult): {192.0.2.1}
    end (none):
    """

    func test_parse_readsHexTimes() throws {
        let p = try XCTUnwrap(DHCPPacket.parse(modernPacket))
        XCTAssertEqual(p.leaseSeconds, 86_400)       // 24 h
        XCTAssertEqual(p.renewalSeconds, 43_200)     // 12 h
        XCTAssertEqual(p.rebindingSeconds, 75_600)   // 21 h
    }

    func test_parse_stripsBracesFromRouterAndDNS() throws {
        let p = try XCTUnwrap(DHCPPacket.parse(modernPacket))
        XCTAssertEqual(p.router, "192.0.2.1")
        XCTAssertEqual(p.dnsServers, ["192.0.2.1", "198.51.100.53"])
    }

    func test_parse_readsOtherFields() throws {
        let p = try XCTUnwrap(DHCPPacket.parse(modernPacket))
        XCTAssertEqual(p.yiaddr, "192.0.2.10")
        XCTAssertEqual(p.serverIdentifier, "192.0.2.1")
        XCTAssertEqual(p.subnetMask, "255.255.255.0")
        XCTAssertEqual(p.domainName, "example.lan")
    }

    func test_parse_acceptsDecimalTimesAndBareLists() throws {
        let raw = """
        yiaddr = 10.0.0.20
        server_identifier (ip): 10.0.0.1
        lease_time (uint32): 3600
        renewal_t1_time_value (uint32): 1800
        router (ip_mult): 10.0.0.1, 10.0.0.2
        domain_name_server (ip_mult): 10.0.0.1
        """
        let p = try XCTUnwrap(DHCPPacket.parse(raw))
        XCTAssertEqual(p.leaseSeconds, 3600)
        XCTAssertEqual(p.renewalSeconds, 1800)
        XCTAssertNil(p.rebindingSeconds)
        XCTAssertEqual(p.router, "10.0.0.1")
        XCTAssertEqual(p.dnsServers, ["10.0.0.1"])
    }

    func test_seconds_hexAndDecimal() {
        XCTAssertEqual(DHCPPacket.seconds("0x15180"), 86_400)
        XCTAssertEqual(DHCPPacket.seconds("0XA8C0"), 43_200)
        XCTAssertEqual(DHCPPacket.seconds("86400"), 86_400)
        XCTAssertEqual(DHCPPacket.seconds("0xffffffff"), 4_294_967_295)
        XCTAssertNil(DHCPPacket.seconds(""))
        XCTAssertNil(DHCPPacket.seconds("0x"))
        XCTAssertNil(DHCPPacket.seconds("soon"))
    }

    func test_ipList_handlesBracesAndSpaces() {
        XCTAssertEqual(DHCPPacket.ipList("{192.0.2.1}"), ["192.0.2.1"])
        XCTAssertEqual(DHCPPacket.ipList("{192.0.2.1, 192.0.2.2}"), ["192.0.2.1", "192.0.2.2"])
        XCTAssertEqual(DHCPPacket.ipList("192.0.2.1,192.0.2.2"), ["192.0.2.1", "192.0.2.2"])
        XCTAssertEqual(DHCPPacket.ipList("{}"), [])
    }

    func test_parse_noLeaseOutputsReturnNil() {
        for raw in ["",
                    "   \n",
                    "<none>",
                    "ipconfig_get_packet(en4) failed: not found",
                    "ipconfig_get_packet(en1) failed: interface doesn't exist",
                    "ipconfig_get_packet(bridge0) failed: not found\n",
                    "en5: not bound",
                    "ipconfig: no such interface"] {
            XCTAssertNil(DHCPPacket.parse(raw), raw)
        }
    }

    func test_parse_packetWithoutUsefulFieldsIsNotALease() {
        let raw = """
        op = BOOTREPLY
        yiaddr = 0.0.0.0
        options:
        end (none):
        """
        XCTAssertNil(DHCPPacket.parse(raw))
    }
}

// MARK: - Lease expiry and selection

final class DHCPHelperFixesTests: XCTestCase {
    func test_expiry_prefersReportedExpiration() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(7200)
        let state: [String: Any] = ["LeaseStartTime": start, "LeaseExpirationTime": end]
        XCTAssertEqual(DHCPHelper.expiry(fromDHCPState: state, leaseSeconds: 86_400), end)
    }

    func test_expiry_fallsBackToStartPlusLength() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let state: [String: Any] = ["LeaseStartTime": start]
        XCTAssertEqual(DHCPHelper.expiry(fromDHCPState: state, leaseSeconds: 86_400),
                       start.addingTimeInterval(86_400))
    }

    func test_expiry_nilWhenUnknown() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertNil(DHCPHelper.expiry(fromDHCPState: [:], leaseSeconds: 86_400))
        XCTAssertNil(DHCPHelper.expiry(fromDHCPState: ["LeaseStartTime": start], leaseSeconds: nil))
    }

    func test_leaseToShow_prefersPrimaryInterface() {
        XCTAssertEqual(DHCPHelper.leaseToShow(current: nil, available: ["en0", "en7"], primary: "en7"), "en7")
    }

    func test_leaseToShow_keepsCurrentPickWhenStillLeased() {
        XCTAssertEqual(DHCPHelper.leaseToShow(current: "en0", available: ["en0", "en7"], primary: "en7"), "en0")
    }

    func test_leaseToShow_dropsPickThatLostItsLease() {
        XCTAssertEqual(DHCPHelper.leaseToShow(current: "bridge0", available: ["en0", "en7"], primary: "en7"), "en7")
        XCTAssertEqual(DHCPHelper.leaseToShow(current: "bridge0", available: ["en0"], primary: nil), "en0")
    }

    func test_leaseToShow_primaryWithoutLeaseFallsBackToFirst() {
        XCTAssertEqual(DHCPHelper.leaseToShow(current: nil, available: ["en0", "en7"], primary: "utun3"), "en0")
        XCTAssertNil(DHCPHelper.leaseToShow(current: nil, available: [], primary: "en0"))
    }
}

// MARK: - Network Info redraws

final class InterfaceInfoEqualityTests: XCTestCase {
    private func iface(ipv4: [String] = ["192.0.2.10"], isUp: Bool = true,
                       traffic: InterfaceTrafficCounters? = nil) -> InterfaceInfo {
        var i = InterfaceInfo(name: "en0", displayName: "Wi-Fi",
                              ipv4: ipv4, ipv6: [], macAddress: "02:00:00:00:00:01",
                              isUp: isUp, flags: "UP")
        i.traffic = traffic
        return i
    }

    func test_sameNameDifferentData_isNotEqual() {
        XCTAssertNotEqual(iface(ipv4: ["192.0.2.10"]), iface(ipv4: ["192.0.2.11"]))
        XCTAssertNotEqual(iface(isUp: true), iface(isUp: false))
        let a = InterfaceTrafficCounters(rxBytes: 1, txBytes: 1, rxPackets: 1, txPackets: 1,
                                         rxErrors: 0, txErrors: 0, rxDropped: 0)
        let b = InterfaceTrafficCounters(rxBytes: 2, txBytes: 1, rxPackets: 1, txPackets: 1,
                                         rxErrors: 0, txErrors: 0, rxDropped: 0)
        XCTAssertNotEqual(iface(traffic: a), iface(traffic: b))
    }

    func test_identityStillTheName() {
        XCTAssertEqual(iface(ipv4: ["192.0.2.10"]).id, iface(ipv4: ["192.0.2.11"]).id)
        XCTAssertEqual(iface().id, "en0")
    }

    func test_identicalData_isEqualWithSameHash() {
        XCTAssertEqual(iface(), iface())
        XCTAssertEqual(iface().hashValue, iface().hashValue)
    }
}
