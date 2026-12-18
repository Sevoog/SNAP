// Fixes160L4Tests.swift
// SNAP: Tests for the 1.6 low-priority tool fixes (group L4)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// 1.6 fixes: ARP Table CSV quoting, sweep prefix and the hostname limit
// note; DNS Benchmark ranking and unfinished rows; Multi-Host "Stopped" in
// exports; Wake-on-LAN refusing 0.0.0.0; SSL Checker IP SANs and an
// unfinished trust check; Bonjour types in Info.plist and one failed
// browser in All Services. Nothing here touches the network.

import XCTest
import Network
@testable import SNAP

// MARK: - ARP Table

final class ARPTableL4Tests: XCTestCase {
    func test_csv_quotesVendorNamesWithCommas() {
        let e = ARPEntry(ip: "192.0.2.10", mac: "00:00:5e:00:53:01",
                         vendor: "Example, Inc., Labs Division", hostname: "host.example.com",
                         iface: "en0", isGateway: false)
        let lines = ARPTableView.csv([e]).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "ip,mac,iface,vendor,hostname,is_gateway")
        XCTAssertEqual(lines[1], "192.0.2.10,00:00:5e:00:53:01,en0,\"Example, Inc., Labs Division\",host.example.com,false")
    }

    func test_csv_leavesPlainCellsAndBlanksAlone() {
        let e = ARPEntry(ip: "192.0.2.1", mac: "00:00:5e:00:53:02", vendor: nil, hostname: nil,
                         iface: "en1", isGateway: true)
        XCTAssertEqual(ARPTableView.csv([e]).split(separator: "\n").last.map(String.init),
                       "192.0.2.1,00:00:5e:00:53:02,en1,,,true")
    }

    func test_sweepPrefix_readsTheSlash24() {
        XCTAssertEqual(ARPTableView.sweepPrefix(slash24: "192.0.2.0/24"), "192.0.2")
        XCTAssertEqual(ARPTableView.sweepPrefix(slash24: "198.51.100.0/24"), "198.51.100")
        XCTAssertNil(ARPTableView.sweepPrefix(slash24: "garbage"))
        XCTAssertNil(ARPTableView.sweepPrefix(slash24: "192.0.2/24"))
        XCTAssertNil(ARPTableView.sweepPrefix(slash24: "192.0.300.0/24"))
    }

    func test_hostnameLimitNote_namesTheLimit() {
        XCTAssertEqual(ARPTableView.hostnameLimit, 64)
        XCTAssertTrue(ARPTableView.hostnameLimitNote.contains("64"))
    }

    func test_withheldMessage_saysSweepingWontHelp() {
        XCTAssertTrue(WithheldLists.arpMessage.contains("Sweeping won't change this"))
        XCTAssertTrue(WithheldLists.arpMessage.contains("couldn't read it another way"))
    }
}

// MARK: - DNS Benchmark

final class DNSBenchmarkRankL4Tests: XCTestCase {
    func test_oneLossDoesNotSinkAMuchFasterResolver() {
        // 149 replies at 10 ms and one loss, against 150 lossless replies at 60 ms
        let fast = DNSBenchmarkView.rankScore(samples: Array(repeating: 10, count: 149), failures: 1)
        let slow = DNSBenchmarkView.rankScore(samples: Array(repeating: 60, count: 150), failures: 0)
        XCTAssertLessThan(fast, slow)
    }

    func test_heavyLossStillRanksBelowLossless() {
        // 10% loss adds 200 ms, so a 10 ms resolver falls behind a lossless 60 ms one
        let lossy = DNSBenchmarkView.rankScore(samples: Array(repeating: 10, count: 135), failures: 15)
        let clean = DNSBenchmarkView.rankScore(samples: Array(repeating: 60, count: 150), failures: 0)
        XCTAssertGreaterThan(lossy, clean)
    }

    func test_scoreIsMedianWithoutLoss() {
        XCTAssertEqual(DNSBenchmarkView.rankScore(samples: [30, 10, 20], failures: 0), 20)
        XCTAssertEqual(DNSBenchmarkView.rankScore(samples: [10, 20, 30, 40], failures: 0), 25)
    }

    func test_allLostRanksAfterAnswered_andNoResultsRanksLast() {
        let allLost = DNSBenchmarkView.rankScore(samples: [], failures: 5)
        let none = DNSBenchmarkView.rankScore(samples: [], failures: 0)
        let slow = DNSBenchmarkView.rankScore(samples: [1999], failures: 4)
        XCTAssertLessThan(slow, allLost)
        XCTAssertLessThan(allLost, none)
    }

    func test_lossPercent_isNilBeforeAnyQuery() {
        XCTAssertNil(DNSBenchmarkView.lossPercent(failures: 0, attempts: 0))
        XCTAssertEqual(DNSBenchmarkView.lossPercent(failures: 0, attempts: 40), 0)
        XCTAssertEqual(DNSBenchmarkView.lossPercent(failures: 10, attempts: 40), 25)
    }
}

// MARK: - Multi-Host

final class MultiHostStoppedL4Tests: XCTestCase {
    func test_problemText_saysStoppedForAStoppedHost() {
        var r = HostCompareResult(host: "example.com")
        r.stopped = true
        XCTAssertEqual(MultiHostCompareView.problemText(r), "Stopped")
    }

    func test_problemText_showsErrorOrNothingOtherwise() {
        var r = HostCompareResult(host: "example.com")
        XCTAssertEqual(MultiHostCompareView.problemText(r), "")
        r.error = "DNS failed"
        XCTAssertEqual(MultiHostCompareView.problemText(r), "DNS failed")
    }
}

// MARK: - Wake-on-LAN

final class WakeOnLANZeroAddressL4Tests: XCTestCase {
    func test_parseBroadcast_refusesThisHostAddresses() {
        XCTAssertNil(WakeOnLANSender.parseBroadcast("0.0.0.0"))
        XCTAssertNil(WakeOnLANSender.parseBroadcast(" 0.0.0.0 "))
        XCTAssertNil(WakeOnLANSender.parseBroadcast("0.1.2.3"))
        XCTAssertNil(WakeOnLANSender.parseBroadcast("nonsense"))
    }

    func test_parseBroadcast_acceptsRealBroadcasts() {
        XCTAssertNotNil(WakeOnLANSender.parseBroadcast("255.255.255.255"))
        XCTAssertNotNil(WakeOnLANSender.parseBroadcast("192.0.2.255"))
    }

    func test_send_toZeroAddressIsInvalid_notSent() {
        XCTAssertEqual(WakeOnLANSender.send(mac: "00:00:5e:00:53:01", broadcastIP: "0.0.0.0"), .invalidAddress)
    }

    func test_addSheet_refusesZeroAddress() {
        XCTAssertNil(WOLInput.device(name: "PC", mac: "00:00:5e:00:53:01", broadcast: "0.0.0.0", port: "9"))
        XCTAssertNotNil(WOLInput.device(name: "PC", mac: "00:00:5e:00:53:01", broadcast: "192.0.2.255", port: "9"))
    }
}

// MARK: - SSL Checker

final class SSLCheckerL4Tests: XCTestCase {
    /// Self-signed EC certificate for example.com with SANs DNS:example.com,
    /// IP:192.0.2.10 and IP:2001:db8::1 (made with openssl for this test).
    private static let certBase64 = "MIICSDCCAe+gAwIBAgIJAOajMx8PlBG3MAoGCCqGSM49BAMCMBYxFDASBgNVBAMMC2V4YW1wbGUuY29tMB4XDTI2MTEyNjAwNTA1OVoXDTI2MTIyNjAwNTA1OVowFjEUMBIGA1UEAwwLZXhhbXBsZS5jb20wggFLMIIBAwYHKoZIzj0CATCB9wIBATAsBgcqhkjOPQEBAiEA/////wAAAAEAAAAAAAAAAAAAAAD///////////////8wWwQg/////wAAAAEAAAAAAAAAAAAAAAD///////////////wEIFrGNdiqOpPns+u9VXaYhrxlHQawzFOw9jvOPD4n0mBLAxUAxJ02CIbnBJNqZnjhE50mt4GffpAEQQRrF9Hy4SxCR/i85uVjpEDydwN9gS3rM6D0oTlF2JjClk/jQuL+Gn+bjufrSnwPnhYrzjNXazFezsu2QGg3v1H1AiEA/////wAAAAD//////////7zm+q2nF56E87nKwvxjJVECAQEDQgAEezLMDJgbUUshtPf765G7eeQC+5gm5dP2zeRrCS7OCrx6PTdrcnW+5AhTVXHNovRFH2z0Zko0N848ecGLz3Wue6MyMDAwLgYDVR0RBCcwJYILZXhhbXBsZS5jb22HBMAAAgqHECABDbgAAAAAAAAAAAAAAAEwCgYIKoZIzj0EAwIDRwAwRAIgRkWJUSnl4rPt8Qcckjbr116nH5h/HzK3zes682e7gvACIGcza7LKf7FbNjSWtDz1ZuvNuL37SVMK/CAMtU5sFohL"

    func test_parse_keepsIPAddressSANs() throws {
        let der = try XCTUnwrap(Data(base64Encoded: Self.certBase64))
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        let ci = CertParser.parse(cert)
        XCTAssertEqual(ci.dnsNames, ["example.com"])
        XCTAssertEqual(ci.ipAddresses, ["192.0.2.10", "2001:db8::1"])
    }

    func test_trustText_unfinishedCheckIsNotUntrusted() {
        var c = CertInfo()
        c.isTrusted = false
        c.trustChecked = false
        XCTAssertEqual(SSLCheckerView.trustText(c, plain: false), SSLCheckerView.trustNotCheckedText)
        XCTAssertEqual(SSLCheckerView.trustText(c, plain: true), SSLCheckerView.trustNotCheckedText)
        XCTAssertTrue(SSLCheckerView.trustNotCheckedText.hasPrefix("Not checked"))
    }

    func test_trustText_checkedResults() {
        var c = CertInfo()
        c.isTrusted = true
        XCTAssertEqual(SSLCheckerView.trustText(c, plain: true), "yes")
        c.isTrusted = false
        c.trustProblem = "expired"
        XCTAssertEqual(SSLCheckerView.trustText(c, plain: true), "no (expired)")
        XCTAssertTrue(SSLCheckerView.trustText(c, plain: false).hasPrefix("No"))
    }

    func test_probeResult_startsUnchecked() {
        XCTAssertFalse(TLSProbe.Result().trustChecked)
    }
}

// MARK: - Bonjour

final class BonjourL4Tests: XCTestCase {
    func test_infoPlist_listsEveryBrowsedServiceType() throws {
        let listed = try XCTUnwrap(Bundle(for: BonjourBrowser.self)
            .object(forInfoDictionaryKey: "NSBonjourServices") as? [String])
        let browsed = BonjourBrowser().serviceDefs.map(\.mdnsType)
        XCTAssertEqual(browsed.count, 20)
        XCTAssertEqual(Set(browsed).subtracting(listed), [])
    }

    func test_oneFailedBrowserDoesNotEndAllServices() {
        XCTAssertFalse(BonjourBrowser.searchEnded(policyDenied: false, failed: 1, total: 20))
        XCTAssertFalse(BonjourBrowser.searchEnded(policyDenied: false, failed: 19, total: 20))
        XCTAssertTrue(BonjourBrowser.searchEnded(policyDenied: false, failed: 20, total: 20))
    }

    func test_singleTypeFailureOrDenialEndsTheSearch() {
        XCTAssertTrue(BonjourBrowser.searchEnded(policyDenied: false, failed: 1, total: 1))
        XCTAssertTrue(BonjourBrowser.searchEnded(policyDenied: true, failed: 0, total: 20))
    }
}
