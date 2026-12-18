// Fixes160L6aTests.swift
// SNAP: Tests for the 1.6 Low fixes to Speed Test, iPerf3, the Wi-Fi
// Analyzer and the Network Change Log
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Addresses are documentation values (192.0.2.x, 198.51.100.x and
// 00:00:5e:00:53:xx). Stores use a test UserDefaults suite, never the real
// preferences. Nothing here touches the network or scans for Wi-Fi.

import XCTest
import CoreWLAN
@testable import SNAP

final class Fixes160L6aSpeedTestTests: XCTestCase {

    private func result(_ down: Double, minutesAgo: Double = 0) -> SpeedResult {
        SpeedResult(date: Date(timeIntervalSince1970: 1_800_000_000 - minutesAgo * 60),
                    download: down, upload: down / 10, ping: 12, jitter: 1,
                    provider: "Cloudflare", testSize: "100 MB")
    }

    // MARK: #98 an iPerf3 run isn't an internet result

    func testDoneWithoutInternetResultOffersNothingToCopy() {
        // An iPerf3 run (or "iperf3 not found") ends in .done with no internet result
        XCTAssertNil(SpeedTestView.finishedInternetResult(phase: .done, lastResult: nil))
    }

    func testFinishedInternetTestIsOffered() {
        let r = result(100)
        XCTAssertEqual(SpeedTestView.finishedInternetResult(phase: .done, lastResult: r), r)
        XCTAssertNil(SpeedTestView.finishedInternetResult(phase: .download, lastResult: r))
        XCTAssertNil(SpeedTestView.finishedInternetResult(phase: .failed, lastResult: r))
    }

    // MARK: #99 toolbar exports one test, history exports all

    func testSingleResultExportsHaveOneRow() throws {
        let r = result(250)
        let csv = SpeedTestHistoryStore.csv(for: [r])
        let lines = csv.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[1].contains("250.00"))

        let json = SpeedTestHistoryStore.json(for: [r])
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual((obj["results"] as? [Any])?.count, 1)
    }

    func testHistoryExportsCoverEverySavedTest() {
        let suite = "snap.tests.L6a.speed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SpeedTestHistoryStore(defaults: defaults, key: "history")
        store.add(result(10, minutesAgo: 20))
        store.add(result(20, minutesAgo: 10))
        store.add(result(30))
        XCTAssertEqual(store.exportCSV().split(separator: "\n").count, 4)
        XCTAssertEqual(store.exportCSV(), SpeedTestHistoryStore.csv(for: store.results))

        let text = InternetSpeedTest.historyText(store.results)
        XCTAssertTrue(text.hasPrefix("SNAP Speed Test History (3 tests)"))
        XCTAssertEqual(text.components(separatedBy: "SNAP Speed Test Result").count - 1, 3)
        XCTAssertEqual(InternetSpeedTest.historyText([]), "No saved speed tests.")
    }

    // MARK: #100 blank port

    @MainActor
    func testBlankPortIsIperfDefault() {
        XCTAssertEqual(IperfServerStore.port(""), "5201")
        XCTAssertEqual(IperfServerStore.port("   "), "5201")
        XCTAssertEqual(IperfServerStore.port(" 5202 "), "5202")
    }

    // MARK: #173 updates queued before Stop

    func testCancellerReportsStop() {
        let c = TransferCanceller()
        XCTAssertFalse(c.isCancelled)
        c.cancel()
        XCTAssertTrue(c.isCancelled)
    }
}

final class Fixes160L6aWiFiTests: XCTestCase {

    private let noLink = WiFiAnalyzerModel.ConnectedLink(ssid: nil, bssid: nil, channel: nil, band: nil)

    private func fields(ssid: String?, bssid: String?, channel: Int?,
                        band: WiFiBand = .fiveGHz) -> WiFiAnalyzerModel.ScanFields {
        WiFiAnalyzerModel.ScanFields(ssid: ssid, bssid: bssid, rssi: -60, noise: -92,
                                     channel: channel, band: band, widthMHz: 80,
                                     security: "WPA3 (SAE)", isEnterprise: false,
                                     generation: "Wi-Fi 6", modeString: "a/n/ac/ax",
                                     countryCode: "US", beacon: 100)
    }

    // MARK: #101 security

    private func label(_ offered: Set<Int>) -> (String, Bool) {
        WiFiAnalyzerModel.securityLabel { offered.contains($0.rawValue) }
    }

    func testStaticWEPIsWEP() {
        XCTAssertEqual(label([CWSecurity.WEP.rawValue]).0, "WEP")
        XCTAssertEqual(label([CWSecurity.dynamicWEP.rawValue]).0, "WEP")
    }

    func testWPAEnterpriseIsEnterprise() {
        let (name, ent) = label([CWSecurity.wpaEnterprise.rawValue])
        XCTAssertEqual(name, "WPA-Ent")
        XCTAssertTrue(ent)
    }

    func testEnhancedOpenIsNotOpen() {
        XCTAssertEqual(label([CWSecurity.OWE.rawValue]).0, "Enhanced Open")
        XCTAssertEqual(label([CWSecurity.oweTransition.rawValue]).0, "Enhanced Open")
        XCTAssertEqual(label([]).0, "Open")
        XCTAssertEqual(label([CWSecurity.wpa2Personal.rawValue, CWSecurity.wpa3Personal.rawValue]).0, "WPA3 (SAE)")
    }

    // MARK: #137 hidden networks keep their channel

    func testHiddenNetworkKeepsChannelAndBand() throws {
        let n = try XCTUnwrap(WiFiAnalyzerModel.network(
            from: fields(ssid: nil, bssid: "00:00:5e:00:53:01", channel: 36), link: noLink))
        XCTAssertEqual(n.ssid, "(hidden)")
        XCTAssertEqual(n.channel, 36)
        XCTAssertEqual(n.band, .fiveGHz)
        XCTAssertEqual(n.widthMHz, 80)
        XCTAssertEqual(n.security, "WPA3 (SAE)")
        XCTAssertFalse(n.isConnected)
    }

    func testHiddenNetworkMatchedByBSSIDIsConnected() throws {
        let link = WiFiAnalyzerModel.ConnectedLink(ssid: nil, bssid: "00:00:5e:00:53:01", channel: 36, band: .fiveGHz)
        let n = try XCTUnwrap(WiFiAnalyzerModel.network(
            from: fields(ssid: nil, bssid: "00:00:5E:00:53:01", channel: 36), link: link))
        XCTAssertTrue(n.isConnected)
    }

    func testNetworkWithoutChannelOrBSSID() throws {
        XCTAssertNil(WiFiAnalyzerModel.network(from: fields(ssid: nil, bssid: nil, channel: 36), link: noLink))
        let n = try XCTUnwrap(WiFiAnalyzerModel.network(
            from: fields(ssid: nil, bssid: "00:00:5e:00:53:02", channel: nil), link: noLink))
        XCTAssertEqual(n.channel, 0)
        XCTAssertEqual(n.band, .unknown)
    }

    // MARK: #138 history forgets access points not seen lately

    func testHistoryKeepsOnlyTheLastScans() {
        var history: [String: [WiFiAnalyzerModel.RSSISample]] = [:]
        var times: [Date] = []
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        WiFiAnalyzerModel.record(["a": -50, "b": -70], at: t0, history: &history, scanTimes: &times, cap: 3)
        for i in 1...3 {
            WiFiAnalyzerModel.record(["a": -51], at: t0.addingTimeInterval(Double(i) * 5),
                                     history: &history, scanTimes: &times, cap: 3)
        }
        XCTAssertEqual(times.count, 3)
        XCTAssertNil(history["b"], "an access point not seen in the last 3 scans is dropped")
        XCTAssertEqual(history["a"]?.count, 3)
        XCTAssertEqual(history["a"]?.first?.time, t0.addingTimeInterval(5))
    }

    // MARK: #139 chart by time

    func testChartPlotsByTime() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(100)
        XCTAssertEqual(WiFiSignalView.xFraction(start, start: start, end: end), 0)
        XCTAssertEqual(WiFiSignalView.xFraction(start.addingTimeInterval(75), start: start, end: end), 0.75)
        XCTAssertEqual(WiFiSignalView.xFraction(end, start: start, end: end), 1)
        XCTAssertEqual(WiFiSignalView.xFraction(end, start: end, end: end), 1)
        XCTAssertEqual(WiFiSignalView.ageLabel(45), "45 s ago")
        XCTAssertEqual(WiFiSignalView.ageLabel(300), "5 min ago")
    }

    // MARK: #158 no overlapping scans

    @MainActor
    func testScanWhileScanningDoesNothing() {
        let model = WiFiAnalyzerModel()
        model.isScanning = true
        model.error = "earlier"
        model.scan()   // returns before touching CoreWLAN
        XCTAssertEqual(model.error, "earlier")
        XCTAssertTrue(model.isScanning)
    }
}

final class Fixes160L6aChangeLogTests: XCTestCase {

    // MARK: #105 VPN address change

    func testVPNAddressChangeIsAChange() {
        var old = NetworkSnapshot(interface: "en0", address: "192.0.2.20", router: "192.0.2.1")
        old.vpns = ["utun4": "198.51.100.5"]
        var new = old
        new.vpns = ["utun4": "198.51.100.9"]
        let changes = NetworkChange.changes(from: old, to: new)
        XCTAssertEqual(changes.map(\.0), [.vpnAddress])
        XCTAssertEqual(changes.first?.1, "utun4, 198.51.100.9 (was 198.51.100.5)")
        XCTAssertEqual(NetworkChange.Kind.vpnAddress.title, "VPN address")
        XCTAssertFalse(NetworkChange.Kind.vpnAddress.isWarning)
    }

    func testNewVPNIsStillVPNUp() {
        let old = NetworkSnapshot(interface: "en0", address: "192.0.2.20", router: "192.0.2.1")
        var new = old
        new.vpns = ["utun4": "198.51.100.5"]
        XCTAssertEqual(NetworkChange.changes(from: old, to: new).map(\.0), [.vpnUp])
    }
}
