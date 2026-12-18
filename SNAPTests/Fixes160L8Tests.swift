// Fixes160L8Tests.swift
// SNAP: Tests for the 1.6 Low fixes (group L8)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// 1.6 Low fixes: only a real IP address counts as the public IP, the
// Traceroute card keeps output read at exit, a Port Scan port is answered
// once, Favorites says why an add is refused, ⌘K waits for the Status Board
// to close, the System Health timeline shows only real alerts, the Whois
// card's text, and the HTTP card doesn't follow redirects. Nothing here
// touches the network or real preferences.

import XCTest
@testable import SNAP

// MARK: - Public IP reply

final class PublicIPReplyTests: XCTestCase {
    private let url = URL(string: "https://api.ipify.org")!

    private func response(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    func testIPv4AndIPv6RepliesAreAccepted() {
        XCTAssertEqual(PublicIPReply.address(from: Data("192.0.2.10\n".utf8), response: response(200)),
                       "192.0.2.10")
        XCTAssertEqual(PublicIPReply.address(from: Data("2001:db8::1".utf8), response: response(200)),
                       "2001:db8::1")
    }

    func testACaptivePortalPageIsNotAnIP() {
        let page = Data("<html><body>Sign in to the network</body></html>".utf8)
        XCTAssertNil(PublicIPReply.address(from: page, response: response(200)))
        XCTAssertNil(PublicIPReply.address(from: Data("Unavailable".utf8), response: response(200)))
    }

    func testAnErrorStatusIsRejectedEvenWithAnAddress() {
        XCTAssertNil(PublicIPReply.address(from: Data("192.0.2.10".utf8), response: response(503)))
        XCTAssertNil(PublicIPReply.address(from: Data("192.0.2.10".utf8), response: response(302)))
        XCTAssertNil(PublicIPReply.address(from: Data("192.0.2.10".utf8), response: nil))
    }

    func testEmptyOrOversizedReplyIsRejected() {
        XCTAssertNil(PublicIPReply.address(from: Data(), response: response(200)))
        let long = Data(("192.0.2.10" + String(repeating: " ", count: 100)).utf8)
        XCTAssertNil(PublicIPReply.address(from: long, response: response(200)))
    }
}

// MARK: - Traceroute card

final class TracerouteDashHopLinesTests: XCTestCase {
    func testHeaderBlankAndErrorLinesAreDropped() {
        let lines = ["traceroute to example.com (192.0.2.1), 12 hops max, 52 byte packets",
                     " 1  198.51.100.1  1.234 ms",
                     "",
                     "traceroute: unknown host example.invalid",
                     " 2  192.0.2.1  9.876 ms"]
        XCTAssertEqual(TracerouteDashText.hopLines(lines),
                       ["1  198.51.100.1  1.234 ms", "2  192.0.2.1  9.876 ms"])
    }

    func testAPartialLastLineReadAtExitIsAHop() {
        // What's left in the buffer plus what's read at exit, with no
        // trailing newline: the destination hop.
        let tail = " 3  192.0.2.1  12.5 ms".components(separatedBy: "\n")
        XCTAssertEqual(TracerouteDashText.hopLines(tail), ["3  192.0.2.1  12.5 ms"])
    }
}

// MARK: - Port Scan card

final class DashOnceTests: XCTestCase {
    func testOnlyTheFirstClaimWins() {
        let once = DashOnce()
        XCTAssertTrue(once.claim())
        XCTAssertFalse(once.claim())
        XCTAssertFalse(once.claim())
    }

    func testRacingClaimsHaveExactlyOneWinner() {
        for _ in 0..<200 {
            let once = DashOnce()
            let lock = NSLock()
            var wins = 0
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                if once.claim() { lock.lock(); wins += 1; lock.unlock() }
            }
            XCTAssertEqual(wins, 1)
        }
    }
}

// MARK: - Favorites

final class FavoritesRefusalTests: XCTestCase {
    func testRoomForANewHost() {
        let items = [Favorite(label: "Router", host: "192.0.2.1")]
        XCTAssertNil(FavoritesManager.refusal(adding: "192.0.2.2", to: items))
    }

    func testADuplicateSaysSo() {
        let items = [Favorite(label: "Site", host: "example.com")]
        let reason = FavoritesManager.refusal(adding: " EXAMPLE.com ", to: items)
        XCTAssertEqual(reason, "EXAMPLE.com is already a favorite.")
    }

    func testAFullListSaysSo() {
        let items = (1...FavoritesManager.maxFavorites).map {
            Favorite(label: "Host \($0)", host: "192.0.2.\($0)")
        }
        let reason = FavoritesManager.refusal(adding: "198.51.100.1", to: items)
        XCTAssertEqual(reason, "You can have up to 10 favorites. Remove one to add another.")
    }
}

// MARK: - ⌘K and the Status Board

final class PaletteShortcutTests: XCTestCase {
    func testCommandKWaitsForTheInWindowBoard() {
        XCTAssertTrue(ContentView.paletteShortcutWorks(boardOpen: false))
        XCTAssertFalse(ContentView.paletteShortcutWorks(boardOpen: true))
    }
}

// MARK: - System Health timeline

final class HealthTimelineTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testNoAlertsMeansAFlatQuietStrip() {
        let buckets = HealthTimeline.buckets(events: [], count: 48, hours: 4, now: now)
        XCTAssertEqual(buckets.count, 48)
        XCTAssertTrue(buckets.allSatisfy { $0.0 == 3 && $0.1 == 0 })
    }

    func testAnAlertRaisesOnlyItsOwnBucket() {
        let warn = AlertEvent(date: now.addingTimeInterval(-60), title: "Latency", body: "",
                              metric: .latencyMs, value: 120)
        let severe = AlertEvent(date: now.addingTimeInterval(-3 * 3600), title: "Loss", body: "",
                                metric: .packetLoss, value: 20)
        let old = AlertEvent(date: now.addingTimeInterval(-5 * 3600), title: "Old", body: "",
                             metric: .latencyMs, value: 500)
        let buckets = HealthTimeline.buckets(events: [warn, severe, old], count: 48, hours: 4, now: now)
        XCTAssertEqual(buckets[47].0, 14)
        XCTAssertEqual(buckets[47].1, 1)
        XCTAssertEqual(buckets[11].0, 24)
        XCTAssertEqual(buckets[11].1, 2)
        let raised = buckets.enumerated().filter { $0.element.1 > 0 }.map(\.offset)
        XCTAssertEqual(raised, [11, 47])
        XCTAssertEqual(Set(buckets.enumerated().filter { $0.element.1 == 0 }.map(\.element.0)), [3])
    }
}

// MARK: - Whois card

final class WhoisDashTextTests: XCTestCase {
    func testRegistrarFieldsArePicked() {
        let output = """
        Domain Name: EXAMPLE.COM
           Registrar: Example Registrar, Inc.
           Creation Date: 1995-08-14T04:00:00Z
           Name Server: A.IANA-SERVERS.NET
        >>> Last update of whois database <<<
        """
        XCTAssertEqual(WhoisDashText.lines(output),
                       ["Registrar: Example Registrar, Inc.",
                        "Creation Date: 1995-08-14T04:00:00Z",
                        "Name Server: A.IANA-SERVERS.NET"])
    }

    func testNoOutputSaysTheServerDidNotAnswer() {
        XCTAssertEqual(WhoisDashText.lines(" \n"),
                       ["No answer from the whois server. Try again later."])
    }

    func testOutputWithoutRegistrarFields() {
        XCTAssertEqual(WhoisDashText.lines("No match for \"EXAMPLE.INVALID\"."),
                       ["No registrar details found. Open the Whois tab for the full reply."])
    }

    func testTheLookupHasATimeLimit() {
        XCTAssertGreaterThan(WhoisDashText.timeout, 0)
        XCTAssertLessThanOrEqual(WhoisDashText.timeout, 30)
    }
}

// MARK: - HTTP card

final class HTTPDashProbeTests: XCTestCase {
    func testARedirectIsNotFollowed() {
        let url = URL(string: "https://example.com/old")!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)   // never resumed
        let redirect = HTTPURLResponse(url: url, statusCode: 301, httpVersion: "HTTP/1.1",
                                       headerFields: ["Location": "https://example.com/new"])!
        let probe = HTTPDashProbe { _, _, _, _ in }
        var followed: URLRequest? = URLRequest(url: url)
        probe.urlSession(session, task: task, willPerformHTTPRedirection: redirect,
                         newRequest: URLRequest(url: URL(string: "https://example.com/new")!)) {
            followed = $0
        }
        XCTAssertNil(followed)
    }

    func testTheBodyIsCountedAndTheStatusKept() {
        let url = URL(string: "https://example.com/")!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)   // never resumed
        var status = 0
        var count = -1
        let probe = HTTPDashProbe { response, bytes, _, _ in
            status = response?.statusCode ?? 0
            count = bytes
        }
        let reply = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil)!
        probe.urlSession(session, dataTask: task, didReceive: reply) { _ in }
        probe.urlSession(session, dataTask: task, didReceive: Data(count: 1200))
        probe.urlSession(session, dataTask: task, didReceive: Data(count: 34))
        probe.urlSession(session, task: task, didCompleteWithError: nil)
        XCTAssertEqual(status, 302)
        XCTAssertEqual(count, 1234)
    }
}
