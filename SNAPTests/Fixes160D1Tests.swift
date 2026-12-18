// Fixes160D1Tests.swift
// SNAP: Tests for the 1.6.0 menu bar, Status Board Wi-Fi and contrast fixes
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// 1.6.0 fixes: the Status Board's Wi-Fi channel width and band, the menu
// bar's Quick Ping loss and quick DNS lookup, the popover refreshing each
// time it opens, and faint text drawn in the hairline color. Ping output
// and addresses are made up here with documentation addresses. Nothing
// touches the network, preferences or the Keychain.

import XCTest
import SwiftUI
import CoreWLAN
@testable import SNAP

// MARK: - Status Board and menu bar Wi-Fi labels

final class StatusBoardWiFiBandTextTests: XCTestCase {

    /// CWChannelWidth's raw values start at unknown = 0, so indexing a
    /// 20/40/80/160 list by raw value showed one step too wide.
    func test_bandText_widthMatchesCoreWLAN() {
        XCTAssertEqual(StatusBoardWiFi.bandText(band: .band2GHz, channel: 6, width: .width20MHz),
                       "2.4 GHz · ch 6 · 20 MHz")
        XCTAssertEqual(StatusBoardWiFi.bandText(band: .band5GHz, channel: 36, width: .width80MHz),
                       "5 GHz · ch 36 · 80 MHz")
        XCTAssertEqual(StatusBoardWiFi.bandText(band: .band6GHz, channel: 37, width: .width160MHz),
                       "6 GHz · ch 37 · 160 MHz")
        XCTAssertEqual(StatusBoardWiFi.bandText(band: .band5GHz, channel: 44, width: .width40MHz),
                       "5 GHz · ch 44 · 40 MHz")
    }

    func test_bandText_unknownBandAndWidth_areLeftOut() {
        XCTAssertEqual(StatusBoardWiFi.bandText(band: .bandUnknown, channel: 11, width: .widthUnknown),
                       "Wi-Fi · ch 11")
        XCTAssertEqual(StatusBoardWiFi.bandText(band: .bandUnknown, channel: 0, width: .widthUnknown),
                       "Wi-Fi")
        XCTAssertFalse(StatusBoardWiFi.bandText(band: .bandUnknown, channel: 1, width: .width20MHz)
                        .contains("6 GHz"))
    }

    func test_menuBarHeader_leavesOutUnknownBand() {
        XCTAssertEqual(WiFiInfo.headerText(channel: 36, band: "5 GHz"), "ch 36 · 5 GHz")
        XCTAssertEqual(WiFiInfo.headerText(channel: 11, band: ""), "ch 11")
        XCTAssertNil(WiFiInfo.headerText(channel: 0, band: ""))
        XCTAssertEqual(WiFiDashText.bandName(.bandUnknown) ?? "", "")
    }
}

// MARK: - Menu bar Quick Ping

final class MenuBarQuickPingTests: XCTestCase {

    private func output(received: Int, loss: String, stats: Bool) -> String {
        var s = """
        PING 192.0.2.10 (192.0.2.10): 56 data bytes
        64 bytes from 192.0.2.10: icmp_seq=0 ttl=64 time=4.120 ms

        --- 192.0.2.10 ping statistics ---
        3 packets transmitted, \(received) packets received, \(loss)% packet loss
        """
        if stats { s += "\nround-trip min/avg/max/stddev = 3.900/4.120/4.400/0.200 ms\n" }
        return s
    }

    func test_partialLoss_isReported() {
        let s = MenuBarQuick.pingSummary(output(received: 1, loss: "66.7", stats: true))
        XCTAssertEqual(s.text, "avg 4.120 ms · 66.7% loss")
        XCTAssertEqual(s.lossPct ?? -1, 66.7, accuracy: 0.001)
    }

    func test_noLoss() {
        let s = MenuBarQuick.pingSummary(output(received: 3, loss: "0.0", stats: true))
        XCTAssertEqual(s.text, "avg 4.120 ms · 0% loss")
        XCTAssertEqual(s.lossPct, 0)
    }

    func test_noReplies() {
        let s = MenuBarQuick.pingSummary(output(received: 0, loss: "100.0", stats: false))
        XCTAssertEqual(s.text, "No response (100% loss)")
        XCTAssertEqual(s.lossPct, 100)
    }

    func test_errorOutput_fails() {
        let s = MenuBarQuick.pingSummary("ping: cannot resolve host.example.com: Unknown host\n")
        XCTAssertEqual(s.text, "Failed")
        XCTAssertNil(s.lossPct)
    }

    func test_duplicates_lineStillParses() {
        let out = """
        3 packets transmitted, 3 packets received, +1 duplicates, 0.0% packet loss
        round-trip min/avg/max/stddev = 1.000/2.000/3.000/0.500 ms
        """
        XCTAssertEqual(MenuBarQuick.pingSummary(out).text, "avg 2.000 ms · 0% loss")
    }

    func test_percentText() {
        XCTAssertEqual(MenuBarQuick.percentText(0), "0%")
        XCTAssertEqual(MenuBarQuick.percentText(33.3), "33.3%")
        XCTAssertEqual(MenuBarQuick.percentText(100), "100%")
    }
}

// MARK: - Menu bar quick DNS

final class MenuBarQuickDNSTests: XCTestCase {

    /// Only addresses from the system resolver; IPv4 first, duplicates once.
    func test_addresses_ipv4First_deduplicated() {
        let text = MenuBarQuick.dnsText(host: "example.com",
                                        addresses: ["2001:db8::1", "192.0.2.1", "192.0.2.1"],
                                        failure: nil)
        XCTAssertEqual(text, "192.0.2.1\n2001:db8::1")
    }

    func test_manyAddresses_fitThreeLines() {
        let addrs = ["192.0.2.1", "192.0.2.2", "192.0.2.3", "192.0.2.4", "2001:db8::5"]
        let text = MenuBarQuick.dnsText(host: "example.com", addresses: addrs, failure: nil)
        XCTAssertEqual(text, "192.0.2.1\n192.0.2.2\nand 3 more")
        XCTAssertEqual(text.components(separatedBy: "\n").count, 3)
    }

    func test_failures_sayWhatHappened() {
        XCTAssertEqual(MenuBarQuick.dnsText(host: "nope.example", addresses: [], failure: .notFound),
                       "Couldn't find nope.example. Check the spelling.")
        XCTAssertEqual(MenuBarQuick.dnsText(host: "example.com", addresses: [], failure: .offline),
                       "Couldn't look up example.com. Check that this Mac is online, then try again.")
    }

    /// The lookup no longer goes to Cloudflare's DNS-over-HTTPS endpoint.
    func test_menuBarSource_noLongerUsesDoH() throws {
        let src = try String(contentsOf: Self.sourceDir.appendingPathComponent("MenuBarView.swift"), encoding: .utf8)
        XCTAssertFalse(src.contains("dns-query"))
        XCTAssertFalse(src.contains("application/dns-json"))
    }

    static var sourceDir: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("SNAP")
    }
}

// MARK: - Popover refresh on each opening

final class MenuBarRefreshOnShowTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

    func test_firstOpening_refreshes() {
        XCTAssertTrue(MenuBarQuick.shouldRefreshOnShow(lastRefresh: nil, now: t0, isRefreshing: false))
    }

    /// onAppear and the window becoming key arrive together on the first
    /// opening; only one refresh runs.
    func test_sameOpening_refreshesOnce() {
        XCTAssertFalse(MenuBarQuick.shouldRefreshOnShow(lastRefresh: t0, now: t0.addingTimeInterval(0.3),
                                                        isRefreshing: false))
    }

    func test_laterOpening_refreshesAgain() {
        XCTAssertTrue(MenuBarQuick.shouldRefreshOnShow(lastRefresh: t0, now: t0.addingTimeInterval(30),
                                                       isRefreshing: false))
    }

    func test_whileRefreshing_waits() {
        XCTAssertFalse(MenuBarQuick.shouldRefreshOnShow(lastRefresh: t0, now: t0.addingTimeInterval(30),
                                                        isRefreshing: true))
    }
}

// MARK: - Faint text contrast

final class FaintTextContrastTests: XCTestCase {

    /// The hairline color (text4) measured 1.3 to 2.4:1, too faint for text.
    /// The text moved off it ("Search tools…", "No samples yet.", "Enter a
    /// URL.", "Refreshed …", counts, peaks) now uses text3, which reaches
    /// 4.5:1 on every surface in every theme.
    func test_movedText_readableOnEverySurface() {
        for t in Theme.all {
            for bg in [t.bg0, t.bg1, t.bg2, t.bg3] {
                XCTAssertLessThan(ThemeContrast.ratio(t.text4, on: bg), 4.5, "\(t.id) text4 is a hairline color")
                XCTAssertGreaterThanOrEqual(ThemeContrast.ratio(t.text3, on: bg), 4.5, "\(t.id) text3")
            }
        }
    }

    /// Dashboard "Open ›" links and error notes (amber and red on a card),
    /// and the selected sidebar label (amber on its 10% amber highlight).
    func test_accentText_readableInEveryTheme() {
        for t in Theme.all {
            for c in [t.amber, t.red] {
                let r = ThemeContrast.readable(c, on: t.bg2, toward: t.text1)
                XCTAssertGreaterThanOrEqual(ThemeContrast.ratio(r, on: t.bg2), 4.5, "\(t.id)")
            }
            let selected = ThemeContrast.flatten(t.amber.opacity(0.10), over: t.bg2)
            let label = ThemeContrast.readable(t.amber, on: selected, toward: t.text1)
            XCTAssertGreaterThanOrEqual(ThemeContrast.ratio(label, on: selected), 4.5, "\(t.id) sidebar")
        }
        // The ones that fell short before.
        XCTAssertLessThan(ThemeContrast.ratio(Theme.daylight.amber, on: Theme.daylight.bg2), 4.5)
    }

    /// No Text in the app is colored with the hairline token any more.
    func test_noTextUsesHairlineColor() throws {
        let dir = MenuBarQuickDNSTests.sourceDir
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".swift") }
        XCTAssertFalse(files.isEmpty)
        var offenders: [String] = []
        for f in files {
            let lines = try String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8)
                .components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.contains("Text(") {
                var chunk = [line]
                var j = i + 1
                while j < lines.count, lines[j].trimmingCharacters(in: .whitespaces).hasPrefix(".") {
                    chunk.append(lines[j]); j += 1
                }
                if chunk.contains(where: { $0.contains("foregroundStyle") && $0.contains("NS.text4") }) {
                    offenders.append("\(f):\(i + 1)")
                }
            }
        }
        XCTAssertEqual(offenders, [])
    }
}
