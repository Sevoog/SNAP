// Fixes160X3Tests.swift
// SNAP: Tests for the 1.6.0 Session Report privacy option
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// By default a Session Report leaves out this Mac's name and its public IP
// and says "Not included" in those rows. With the save panel's checkbox
// ticked they're included. The report is rendered from injected values, so
// nothing here reads this Mac's details or touches the network.
// (The Bandwidth Monitor's locked interface picker is covered in
// Fixes160B2Tests.swift, BandwidthInterfaceSwitchTests.)

import XCTest
@testable import SNAP

final class SessionReportPrivacyTests: XCTestCase {
    private let hostName = "test-mac.example.com"
    private let publicIP = "198.51.100.23"

    private func snapshot(publicIP: String?) -> SessionReporter.Snapshot {
        SessionReporter.Snapshot(
            date: Date(timeIntervalSinceReferenceDate: 800_000_000),
            hostName: hostName,
            publicIP: publicIP,
            gateway: "192.0.2.1",
            dns: ["192.0.2.53", "2001:db8::53"],
            osVersion: "Version 99.0 (Build TEST)",
            interfaces: [InterfaceInfo(name: "en0", displayName: "Wi-Fi",
                                       ipv4: ["192.0.2.10"], ipv6: ["2001:db8::10"],
                                       macAddress: "00:00:5e:00:53:01", isUp: true, flags: "UP")],
            alerts: [AlertEvent(date: Date(timeIntervalSinceReferenceDate: 800_000_000),
                                title: "Latency", body: "Latency is high",
                                metric: .latencyMs, value: 250)])
    }

    private func render(include: Bool, publicIP: String? = "198.51.100.23") -> String {
        SessionReporter.render(snapshot(publicIP: publicIP),
                               options: .init(includeIdentity: include))
    }

    private func row(_ label: String, _ value: String) -> String {
        "<tr><th>\(label)</th><td><code>\(value)</code></td></tr>"
    }

    func testOffByDefault() {
        XCTAssertFalse(SessionReporter.Options().includeIdentity)
    }

    func testCheckboxWording() {
        XCTAssertEqual(SessionReporter.includeIdentityTitle,
                       "Include this Mac's name and public IP address")
    }

    func testDefaultReportLeavesOutNameAndPublicIP() {
        let html = render(include: false)
        XCTAssertFalse(html.contains(hostName), "the Mac's name appears nowhere, header line included")
        XCTAssertFalse(html.contains(publicIP))
        XCTAssertTrue(html.contains(row("Hostname", "Not included")))
        XCTAssertTrue(html.contains(row("External IP", "Not included")))
    }

    func testDefaultReportKeepsEverythingElse() {
        let html = render(include: false)
        XCTAssertTrue(html.contains(row("Default Gateway", "192.0.2.1")))
        XCTAssertTrue(html.contains(row("System DNS", "192.0.2.53, 2001:db8::53")))
        XCTAssertTrue(html.contains("Version 99.0 (Build TEST)"))
        XCTAssertTrue(html.contains("<code>192.0.2.10</code>"))
        XCTAssertTrue(html.contains("<code>2001:db8::10</code>"))
        XCTAssertTrue(html.contains("Latency is high"))
        XCTAssertTrue(html.contains("Recent Alerts (1)"))
        XCTAssertTrue(html.contains("<textarea"))
    }

    func testTickedReportIncludesNameAndPublicIP() {
        let html = render(include: true)
        XCTAssertTrue(html.contains(row("Hostname", hostName)))
        XCTAssertTrue(html.contains(row("External IP", publicIP)))
        XCTAssertTrue(html.contains("· \(hostName) ·"), "the header line names the Mac too")
        XCTAssertFalse(html.contains("Not included"))
    }

    func testTickedReportWithoutAnAnswerSaysUnavailable() {
        let html = render(include: true, publicIP: nil)
        XCTAssertTrue(html.contains(row("External IP", "Unavailable")))
    }

    func testOnlyTheTwoRowsDiffer() {
        let without = render(include: false)
            .replacingOccurrences(of: row("Hostname", "Not included"), with: "")
            .replacingOccurrences(of: row("External IP", "Not included"), with: "")
        let with = render(include: true)
            .replacingOccurrences(of: row("Hostname", hostName), with: "")
            .replacingOccurrences(of: row("External IP", publicIP), with: "")
            .replacingOccurrences(of: " · \(hostName)", with: "")
        XCTAssertEqual(without, with)
    }
}
