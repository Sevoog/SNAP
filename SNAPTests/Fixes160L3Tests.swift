// Fixes160L3Tests.swift
// SNAP: Tests for the 1.6.0 fixes to failed exports, HTTP Probe (body only
// for body methods, palette URLs, body size cap), Whois input, and BGP/ASN
// (one lookup at a time, plain text for unannounced addresses)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
@testable import SNAP

// MARK: - Export

final class ExportWriteTests: XCTestCase {

    func testWriteSucceedsReturnsNil() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SNAPTests-L3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("export.txt")
        XCTAssertNil(ExportButton.write("hello", to: url))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "hello")
    }

    func testFailedWriteIsReported() {
        // A folder that doesn't exist can't be written into
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SNAPTests-missing-\(UUID().uuidString)")
            .appendingPathComponent("export.txt")
        let problem = ExportButton.write("hello", to: url)
        XCTAssertNotNil(problem)
        XCTAssertTrue(problem?.contains("export.txt") ?? false)
    }
}

// MARK: - HTTP Probe

final class HTTPProbeL3Tests: XCTestCase {

    func testOnlyBodyMethodsSendBody() {
        for m in ["POST", "PUT", "PATCH"] { XCTAssertTrue(HTTPProbeView.methodSendsBody(m), m) }
        for m in ["GET", "HEAD", "DELETE", "OPTIONS"] { XCTAssertFalse(HTTPProbeView.methodSendsBody(m), m) }
    }

    func testHandoffAddsSchemeToBareHost() {
        XCTAssertEqual(HTTPProbeView.handoffURL("example.com"), "https://example.com")
        XCTAssertEqual(HTTPProbeView.handoffURL(" example.com/path "), "https://example.com/path")
    }

    func testHandoffKeepsExistingScheme() {
        XCTAssertEqual(HTTPProbeView.handoffURL("http://example.com"), "http://example.com")
        XCTAssertEqual(HTTPProbeView.handoffURL("https://192.0.2.1:8443/"), "https://192.0.2.1:8443/")
        XCTAssertEqual(HTTPProbeView.handoffURL(""), "")
    }

    func testResourceTimeoutCapsWholeRequest() {
        XCTAssertEqual(HTTPProbeView.probeSessionConfiguration().timeoutIntervalForResource, 60)
    }

    func testBodyPreviewDropsCutCharacter() {
        // "é" is two bytes in UTF-8; cut after its first byte
        var data = Data("abc".utf8)
        data.append(0xC3)
        XCTAssertEqual(HTTPProbeView.bodyPreview(data, cutOff: true), "abc")
    }

    func testBodyPreviewLimitsCharacters() {
        let data = Data(String(repeating: "x", count: 20_000).utf8)
        XCTAssertEqual(HTTPProbeView.bodyPreview(data, cutOff: false).count, 10_000)
    }

    func testDelegateStopsAtByteLimit() {
        // Never resumed, so nothing goes on the network
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://example.com")!)

        var got: (Data, Error?, Bool)?
        let delegate = HTTPProbeDelegate(chain: { _ in }, follow: true, byteLimit: 10) { data, _, err, cut in
            got = (data, err, cut)
        }
        delegate.urlSession(session, dataTask: task, didReceive: Data(repeating: 0x61, count: 6))
        delegate.urlSession(session, dataTask: task, didReceive: Data(repeating: 0x62, count: 6))
        delegate.urlSession(session, dataTask: task, didReceive: Data(repeating: 0x63, count: 6))
        delegate.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))

        XCTAssertEqual(got?.0.count, 10)
        XCTAssertEqual(got?.0, Data("aaaaaabbbb".utf8))
        XCTAssertNil(got?.1, "Our own cancel at the limit isn't an error")
        XCTAssertEqual(got?.2, true)
    }

    func testDelegateKeepsShortBodyAndErrors() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://example.com")!)

        var got: (Data, Error?, Bool)?
        let delegate = HTTPProbeDelegate(chain: { _ in }, follow: true, byteLimit: 100) { data, _, err, cut in
            got = (data, err, cut)
        }
        delegate.urlSession(session, dataTask: task, didReceive: Data("ok".utf8))
        delegate.urlSession(session, task: task, didCompleteWithError: URLError(.timedOut))

        XCTAssertEqual(got?.0, Data("ok".utf8))
        XCTAssertNotNil(got?.1)
        XCTAssertEqual(got?.2, false)
    }
}

// MARK: - Whois

final class WhoisInputTests: XCTestCase {

    func testLeadingDashIsRefused() {
        XCTAssertNotNil(WhoisView.queryProblem("-h"))
        XCTAssertNotNil(WhoisView.queryProblem("--version"))
    }

    func testNormalQueriesPass() {
        XCTAssertNil(WhoisView.queryProblem("example.com"))
        XCTAssertNil(WhoisView.queryProblem("192.0.2.1"))
        XCTAssertNil(WhoisView.queryProblem("AS64496"))
    }

    func testStoppedText() {
        XCTAssertEqual(WhoisView.stoppedText("  \n"), "Stopped.")
        XCTAssertEqual(WhoisView.stoppedText("Domain Name: EXAMPLE.COM\n"),
                       "Domain Name: EXAMPLE.COM\n\nStopped before the lookup finished.")
    }
}

// MARK: - BGP/ASN

@MainActor
final class BGPLookupL3Tests: XCTestCase {

    func testNoSecondLookupWhileRunning() {
        let model = BGPLookupModel()
        model.query = "AS64496"
        model.isRunning = true
        XCTAssertFalse(model.lookup())
    }

    func testEmptyQueryStartsNothing() {
        let model = BGPLookupModel()
        model.query = "   "
        XCTAssertFalse(model.lookup())
        XCTAssertFalse(model.isRunning)
    }

    func testNXDomainCountsAsNoRecord() {
        XCTAssertTrue(BGPLookupModel.isNoRecord(DNSWireError.rcode(3)))
        XCTAssertTrue(BGPLookupModel.isNoRecord(NSError(domain: "BGPLookup", code: 3)))
        XCTAssertFalse(BGPLookupModel.isNoRecord(DNSWireError.timeout))
        XCTAssertFalse(BGPLookupModel.isNoRecord(DNSWireError.rcode(2)))
    }

    func testNotAnnouncedMessageIsPlain() {
        let text = BGPLookupModel.notAnnouncedError("192.0.2.1").localizedDescription
        XCTAssertTrue(text.hasPrefix("192.0.2.1 isn't announced on the internet"))
        XCTAssertFalse(text.contains("NXDOMAIN"))
    }
}
