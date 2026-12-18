// Fixes160B1Tests.swift
// SNAP: Tests for the 1.6.0 fixes to HTTP Probe's cache and cookies, the
// Whois Summary's repeated fields, Bonjour pausing with its tab, and
// Multi-Host's host list
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
@testable import SNAP

// MARK: - HTTP Probe

final class HTTPProbeSessionTests: XCTestCase {

    func testProbeSessionNeverCaches() {
        let config = HTTPProbeView.probeSessionConfiguration()
        XCTAssertNil(config.urlCache)
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testProbeSessionKeepsNoCookies() {
        let config = HTTPProbeView.probeSessionConfiguration()
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.httpCookieAcceptPolicy, .never)
    }

    func testProbeSessionKeepsTimeout() {
        XCTAssertEqual(HTTPProbeView.probeSessionConfiguration().timeoutIntervalForRequest, 30)
    }
}

// MARK: - Whois

final class WhoisSummaryRowTests: XCTestCase {

    private let sample = """
    Domain Name: EXAMPLE.COM
    Registry Domain ID: 0000000_DOMAIN_COM-VRSN
    Registrar: Example Registrar, Inc.
    Domain Status: clientDeleteProhibited https://icann.org/epp#clientDeleteProhibited
    Domain Status: clientTransferProhibited https://icann.org/epp#clientTransferProhibited
    Domain Status: clientUpdateProhibited https://icann.org/epp#clientUpdateProhibited
    Name Server: A.IANA-SERVERS.NET
    Name Server: B.IANA-SERVERS.NET
    Name Server: A.IANA-SERVERS.NET
    DNSSEC: signedDelegation
    % comment: ignored
    """

    func testRepeatedFieldsGetDistinctIDs() {
        let rows = WhoisView.parseWhois(sample)
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "every Summary row needs its own id")
    }

    func testRepeatedFieldsAllKeptInOrder() {
        let rows = WhoisView.parseWhois(sample)
        let servers = rows.filter { $0.key == "Name Server" }.map(\.value)
        // The exact repeat is dropped; the two different servers stay
        XCTAssertEqual(servers, ["A.IANA-SERVERS.NET", "B.IANA-SERVERS.NET"])
        let statuses = rows.filter { $0.key == "Domain Status" }.map(\.value)
        XCTAssertEqual(statuses.count, 3)
        XCTAssertTrue(statuses[1].hasPrefix("clientTransferProhibited"))
        XCTAssertEqual(rows.first?.key, "Domain Name")
        XCTAssertEqual(rows.last?.key, "DNSSEC")
    }

    func testValuesKeepColons() {
        let rows = WhoisView.parseWhois(sample)
        XCTAssertTrue(rows.contains { $0.value.contains("https://icann.org") })
    }
}

// MARK: - Bonjour

final class BonjourPauseTests: XCTestCase {

    func testPauseOnIdleBrowserDoesNothing() {
        let model = BonjourBrowser()
        model.pause()
        XCTAssertFalse(model.isPaused)
        model.resume()
        XCTAssertFalse(model.isSearching, "resume must not start browsing that was never running")
        XCTAssertNil(model.selectedDef)
    }

    func testResumeWithoutPauseDoesNothing() {
        let model = BonjourBrowser()
        model.selectedDef = model.serviceDefs[0]
        model.resume()
        XCTAssertFalse(model.isSearching)
    }

    func testStopClearsPause() {
        let model = BonjourBrowser()
        model.stop()
        XCTAssertFalse(model.isPaused)
    }

    func testServicesNotSeenAgainAreRemoved() {
        let a = BonjourService(name: "Printer A", type: "_ipp._tcp", domain: "local.")
        let b = BonjourService(name: "Printer B", type: "_ipp._tcp", domain: "local.")
        let c = BonjourService(name: "Printer A", type: "_http._tcp", domain: "local.")
        let gone: Set<String> = [BonjourBrowser.serviceKey(name: "Printer A", type: "_ipp._tcp")]
        let kept = BonjourBrowser.removing(gone, from: [a, b, c])
        // Same name with a different type is a different service
        XCTAssertEqual(kept.map(\.id), [b.id, c.id])
    }
}

// MARK: - Multi-Host

final class MultiHostListTests: XCTestCase {

    private func list() -> [MultiHostEntry] {
        ["192.0.2.1", "198.51.100.2", "example.com"].map { MultiHostEntry(text: $0) }
    }

    func testRemovingByIDRemovesThatRow() {
        var hosts = list()
        let middle = hosts[1].id
        MultiHostCompareView.removeHost(middle, from: &hosts)
        XCTAssertEqual(hosts.map(\.text), ["192.0.2.1", "example.com"])
    }

    func testLateEditToDeletedLastRowIsIgnored() {
        var hosts = list()
        let last = hosts[2].id
        MultiHostCompareView.removeHost(last, from: &hosts)
        // A focused text field commits its text after its row is gone
        MultiHostCompareView.setHost("example.net", for: last, in: &hosts)
        XCTAssertEqual(hosts.map(\.text), ["192.0.2.1", "198.51.100.2"])
    }

    func testLateEditToDeletedRowDoesNotChangeTheNextRow() {
        var hosts = list()
        let first = hosts[0].id
        MultiHostCompareView.removeHost(first, from: &hosts)
        MultiHostCompareView.setHost("192.0.2.99", for: first, in: &hosts)
        XCTAssertEqual(hosts.map(\.text), ["198.51.100.2", "example.com"])
    }

    func testEditChangesOnlyItsRow() {
        var hosts = list()
        MultiHostCompareView.setHost("example.org", for: hosts[1].id, in: &hosts)
        XCTAssertEqual(hosts.map(\.text), ["192.0.2.1", "example.org", "example.com"])
    }
}
