// Fixes160L1Tests.swift
// SNAP: tests for the 1.6 Low fixes in the DNS tools (DNSWire, DNS Lookup,
// DNS Propagation). No network: replies are crafted bytes.
// Created by Sevag Bardakjian
// Copyright © 2025 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import XCTest
@testable import SNAP

final class Fixes160L1Tests: XCTestCase {

    // MARK: Crafted replies

    /// example.com, type A, class IN
    private let question: [UInt8] = [7] + Array("example".utf8) + [3] + Array("com".utf8) + [0, 0x00, 0x01, 0x00, 0x01]

    private func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }

    /// A record owned by the question name (pointer to offset 12), TTL 60.
    private func rr(_ type: Int, _ rdata: [UInt8]) -> [UInt8] {
        [0xC0, 0x0C] + be16(type) + [0x00, 0x01, 0, 0, 0, 60] + be16(rdata.count) + rdata
    }

    private func reply(txID: Int = 0x4242, _ records: [[UInt8]]) -> Data {
        Data(be16(txID) + [0x81, 0x80] + be16(1) + be16(records.count) + be16(0) + be16(0)
             + question + records.flatMap { $0 })
    }

    private func str(_ s: String) -> [UInt8] { [UInt8(s.utf8.count)] + Array(s.utf8) }

    private func values(_ records: [[UInt8]]) throws -> [String] {
        try DNSWire.parse(reply(records), expectingTxID: 0x4242).answers.map(\.value)
    }

    // MARK: #76 IPv6 answers are compressed

    func test_76_aaaaAnswer_isZeroCompressed() throws {
        let addr: [UInt8] = [0x20, 0x01, 0x0d, 0xb8] + Array(repeating: 0, count: 11) + [0x01]
        let parsed = try DNSWire.parse(reply([rr(28, addr)]), expectingTxID: 0x4242)
        XCTAssertEqual(parsed.answers.first?.type, "AAAA")
        XCTAssertEqual(parsed.answers.first?.value, "2001:db8::1")
    }

    // MARK: #80 ANY queries and HINFO

    func test_80_anyNotAnsweredText_saysSoPlainly() {
        XCTAssertTrue(DoH.noANYText.contains("doesn't answer ANY queries"), DoH.noANYText)
        XCTAssertFalse(DoH.noANYText.contains("status"))
    }

    func test_80_hinfo_hasItsNameAndQuotedStrings() throws {
        // What RFC 8482 servers send back for ANY
        let parsed = try DNSWire.parse(reply([rr(13, str("RFC8482") + [0])]), expectingTxID: 0x4242)
        XCTAssertEqual(parsed.answers.first?.type, "HINFO")
        XCTAssertEqual(parsed.answers.first?.value, "\"RFC8482\" \"\"")
        XCTAssertEqual(DNSRecordText.typeName(13), "HINFO")
    }

    // MARK: #81 IPv6 resolver

    func test_81_ipv6Resolver_saysIPv6IsNotSupported() {
        XCTAssertThrowsError(try DNSWire.query(server: "2001:db8::53", name: "example.com", type: .a, timeout: 0.1)) { error in
            guard case .ipv6ServerUnsupported? = error as? DNSWireError else { return XCTFail("\(error)") }
            let text = (error as? LocalizedError)?.errorDescription ?? ""
            XCTAssertTrue(text.contains("IPv6"), text)
            XCTAssertFalse(text.contains("Send failed"))
        }
    }

    // MARK: #83 CSV quoting

    func test_83_csvRow_quotesCellsWithCommasAndQuotes() {
        let row = DNSPropagationView.csvRow(["192.0.2.53", "Example", "Anycast", "12", "ok",
                                             "\"v=spf1 a, mx\" \"-all\"|10 mail.example.com."])
        XCTAssertEqual(row, "192.0.2.53,Example,Anycast,12,ok,\"\"\"v=spf1 a, mx\"\" \"\"-all\"\"|10 mail.example.com.\"")
    }

    func test_83_csvRow_leavesPlainCellsAlone() {
        XCTAssertEqual(DNSPropagationView.csvRow(["198.51.100.1", "Example", "Europe", "", "Timed out", ""]),
                       "198.51.100.1,Example,Europe,,Timed out,")
    }

    // MARK: #131 IDNA / Punycode

    /// RFC 3492 section 7.1 sample strings (A) to (S).
    private let rfc3492Samples: [(String, [UInt32], String)] = [
        ("A", [0x0644, 0x064A, 0x0647, 0x0645, 0x0627, 0x0628, 0x062A, 0x0643, 0x0644, 0x0645, 0x0648, 0x0634, 0x0639, 0x0631, 0x0628, 0x064A, 0x061F], "egbpdaj6bu4bxfgehfvwxn"),
        ("B", [0x4ED6, 0x4EEC, 0x4E3A, 0x4EC0, 0x4E48, 0x4E0D, 0x8BF4, 0x4E2D, 0x6587], "ihqwcrb4cv8a8dqg056pqjye"),
        ("C", [0x4ED6, 0x5011, 0x7232, 0x4EC0, 0x9EBD, 0x4E0D, 0x8AAA, 0x4E2D, 0x6587], "ihqwctvzc91f659drss3x8bo0yb"),
        ("D", [0x0050, 0x0072, 0x006F, 0x010D, 0x0070, 0x0072, 0x006F, 0x0073, 0x0074, 0x011B, 0x006E, 0x0065, 0x006D, 0x006C, 0x0075, 0x0076, 0x00ED, 0x010D, 0x0065, 0x0073, 0x006B, 0x0079], "Proprostnemluvesky-uyb24dma41a"),
        ("E", [0x05DC, 0x05DE, 0x05D4, 0x05D4, 0x05DD, 0x05E4, 0x05E9, 0x05D5, 0x05D8, 0x05DC, 0x05D0, 0x05DE, 0x05D3, 0x05D1, 0x05E8, 0x05D9, 0x05DD, 0x05E2, 0x05D1, 0x05E8, 0x05D9, 0x05EA], "4dbcagdahymbxekheh6e0a7fei0b"),
        ("F", [0x092F, 0x0939, 0x0932, 0x094B, 0x0917, 0x0939, 0x093F, 0x0928, 0x094D, 0x0926, 0x0940, 0x0915, 0x094D, 0x092F, 0x094B, 0x0902, 0x0928, 0x0939, 0x0940, 0x0902, 0x092C, 0x094B, 0x0932, 0x0938, 0x0915, 0x0924, 0x0947, 0x0939, 0x0948, 0x0902], "i1baa7eci9glrd9b2ae1bj0hfcgg6iyaf8o0a1dig0cd"),
        ("G", [0x306A, 0x305C, 0x307F, 0x3093, 0x306A, 0x65E5, 0x672C, 0x8A9E, 0x3092, 0x8A71, 0x3057, 0x3066, 0x304F, 0x308C, 0x306A, 0x3044, 0x306E, 0x304B], "n8jok5ay5dzabd5bym9f0cm5685rrjetr6pdxa"),
        ("H", [0xC138, 0xACC4, 0xC758, 0xBAA8, 0xB4E0, 0xC0AC, 0xB78C, 0xB4E4, 0xC774, 0xD55C, 0xAD6D, 0xC5B4, 0xB97C, 0xC774, 0xD574, 0xD55C, 0xB2E4, 0xBA74, 0xC5BC, 0xB9C8, 0xB098, 0xC88B, 0xC744, 0xAE4C], "989aomsvi5e83db1d2a355cv1e0vak1dwrv93d5xbh15a0dt30a5jpsd879ccm6fea98c"),
        ("I", [0x043F, 0x043E, 0x0447, 0x0435, 0x043C, 0x0443, 0x0436, 0x0435, 0x043E, 0x043D, 0x0438, 0x043D, 0x0435, 0x0433, 0x043E, 0x0432, 0x043E, 0x0440, 0x044F, 0x0442, 0x043F, 0x043E, 0x0440, 0x0443, 0x0441, 0x0441, 0x043A, 0x0438], "b1abfaaepdrnnbgefbaDotcwatmq2g4l"),
        ("J", [0x0050, 0x006F, 0x0072, 0x0071, 0x0075, 0x00E9, 0x006E, 0x006F, 0x0070, 0x0075, 0x0065, 0x0064, 0x0065, 0x006E, 0x0073, 0x0069, 0x006D, 0x0070, 0x006C, 0x0065, 0x006D, 0x0065, 0x006E, 0x0074, 0x0065, 0x0068, 0x0061, 0x0062, 0x006C, 0x0061, 0x0072, 0x0065, 0x006E, 0x0045, 0x0073, 0x0070, 0x0061, 0x00F1, 0x006F, 0x006C], "PorqunopuedensimplementehablarenEspaol-fmd56a"),
        ("K", [0x0054, 0x1EA1, 0x0069, 0x0073, 0x0061, 0x006F, 0x0068, 0x1ECD, 0x006B, 0x0068, 0x00F4, 0x006E, 0x0067, 0x0074, 0x0068, 0x1EC3, 0x0063, 0x0068, 0x1EC9, 0x006E, 0x00F3, 0x0069, 0x0074, 0x0069, 0x1EBF, 0x006E, 0x0067, 0x0056, 0x0069, 0x1EC7, 0x0074], "TisaohkhngthchnitingVit-kjcr8268qyxafd2f1b9g"),
        ("L", [0x0033, 0x5E74, 0x0042, 0x7D44, 0x91D1, 0x516B, 0x5148, 0x751F], "3B-ww4c5e180e575a65lsy2b"),
        ("M", [0x5B89, 0x5BA4, 0x5948, 0x7F8E, 0x6075, 0x002D, 0x0077, 0x0069, 0x0074, 0x0068, 0x002D, 0x0053, 0x0055, 0x0050, 0x0045, 0x0052, 0x002D, 0x004D, 0x004F, 0x004E, 0x004B, 0x0045, 0x0059, 0x0053], "-with-SUPER-MONKEYS-pc58ag80a8qai00g7n9n"),
        ("N", [0x0048, 0x0065, 0x006C, 0x006C, 0x006F, 0x002D, 0x0041, 0x006E, 0x006F, 0x0074, 0x0068, 0x0065, 0x0072, 0x002D, 0x0057, 0x0061, 0x0079, 0x002D, 0x305D, 0x308C, 0x305E, 0x308C, 0x306E, 0x5834, 0x6240], "Hello-Another-Way--fc4qua05auwb3674vfr0b"),
        ("O", [0x3072, 0x3068, 0x3064, 0x5C4B, 0x6839, 0x306E, 0x4E0B, 0x0032], "2-u9tlzr9756bt3uc0v"),
        ("P", [0x004D, 0x0061, 0x006A, 0x0069, 0x3067, 0x004B, 0x006F, 0x0069, 0x3059, 0x308B, 0x0035, 0x79D2, 0x524D], "MajiKoi5-783gue6qz075azm5e"),
        ("Q", [0x30D1, 0x30D5, 0x30A3, 0x30FC, 0x0064, 0x0065, 0x30EB, 0x30F3, 0x30D0], "de-jg4avhby1noc0d"),
        ("R", [0x305D, 0x306E, 0x30B9, 0x30D4, 0x30FC, 0x30C9, 0x3067], "d9juau41awczczp"),
        ("S", [0x002D, 0x003E, 0x0020, 0x0024, 0x0031, 0x002E, 0x0030, 0x0030, 0x0020, 0x003C, 0x002D], "-> $1.00 <--"),
    ]

    func test_131_punycode_matchesEveryRFC3492Sample() {
        for (label, scalars, expected) in rfc3492Samples {
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars.compactMap(Unicode.Scalar.init))
            let encoded = Punycode.encode(String(view))
            if label == "I" {
                // The RFC's "D" comes from its optional mixed-case annotation,
                // which SNAP doesn't use
                XCTAssertEqual(encoded?.lowercased(), expected.lowercased(), "sample \(label)")
            } else {
                XCTAssertEqual(encoded, expected, "sample \(label)")
            }
        }
    }

    func test_131_idna_convertsOnlyNonASCIILabels() {
        XCTAssertEqual(IDNA.toASCII("bücher.de"), "xn--bcher-kva.de")
        XCTAssertEqual(IDNA.toASCII("BÜCHER.de"), "xn--bcher-kva.de", "lowercased first")
        XCTAssertEqual(IDNA.toASCII("www.münchen.example"), "www.xn--mnchen-3ya.example")
        XCTAssertEqual(IDNA.toASCII("bu\u{0308}cher.de"), "xn--bcher-kva.de", "decomposed form is normalized")
        XCTAssertEqual(IDNA.toASCII("bücher\u{3002}de"), "xn--bcher-kva.de", "ideographic full stop separates labels")
        XCTAssertEqual(IDNA.toASCII("Example.COM"), "Example.COM", "ASCII names are left as typed")
        XCTAssertEqual(IDNA.toASCII("example.com."), "example.com.")
    }

    func test_131_queriesCarryTheXNForm() throws {
        let expected: [UInt8] = [13] + Array("xn--bcher-kva".utf8) + [2] + Array("de".utf8) + [0]
        let q = [UInt8](try DNSWire.buildQuery(txID: 1, name: "bücher.de", type: .a, edns: false))
        XCTAssertEqual(Array(q[12..<(12 + expected.count)]), expected)
        let doh = try XCTUnwrap(DoH.wireQuery(name: "bücher.de", type: 1))
        XCTAssertEqual(Array([UInt8](doh)[12..<(12 + expected.count)]), expected)
    }

    // MARK: #152 one shared record renderer

    func test_152_dnsWireUsesTheLookupRenderer() throws {
        let records: [[UInt8]] = [
            rr(16, str("v=spf1 a") + str("-all")),
            rr(16, str("a\"b,c")),
            rr(5, [3] + Array("www".utf8) + [0xC0, 0x0C]),
            rr(15, be16(10) + [4] + Array("mail".utf8) + [0xC0, 0x0C]),
            rr(33, be16(10) + be16(5) + be16(443) + [3] + Array("sip".utf8) + [0xC0, 0x0C]),
            rr(257, [0, 5] + Array("issue".utf8) + Array("ca.example".utf8)),
            rr(65280, [0xDE, 0xAD]),
        ]
        let wire = try values(records)
        XCTAssertEqual(wire, [
            "\"v=spf1 a\" \"-all\"",
            "\"a\\\"b,c\"",
            "www.example.com.",
            "10 mail.example.com.",
            "10 5 443 sip.example.com.",
            "0 issue \"ca.example\"",
            "\\# 2 dead",
        ])
        let types = try DNSWire.parse(reply(records), expectingTxID: 0x4242).answers.map(\.type)
        XCTAssertEqual(types, ["TXT", "TXT", "CNAME", "MX", "SRV", "CAA", "TYPE65280"])

        // DNS Lookup's DoH reader gives the same text for the same reply
        let json = try XCTUnwrap(DoH.parseWire(reply(records)))
        XCTAssertEqual(DoH.answerRows(json).map(\.data), wire)
    }

    func test_152_soaRendersInFull() throws {
        let soa: [UInt8] = [3] + Array("ns1".utf8) + [0xC0, 0x0C] + [4] + Array("host".utf8) + [0xC0, 0x0C]
            + [0, 0, 0, 1] + [0, 0, 0x0E, 0x10] + [0, 0, 0x02, 0x58] + [0, 0x09, 0x3A, 0x80] + [0, 0, 0x01, 0x2C]
        XCTAssertEqual(try values([rr(6, soa)]),
                       ["ns1.example.com. host.example.com. 1 3600 600 604800 300"])
    }

    func test_152_dnsWireStillRejectsMalformedAndKeepsTruncation() {
        // Record data runs past the end of the message
        var bad = [UInt8](reply([rr(1, [192, 0, 2, 1])]))
        bad.removeLast(2)
        XCTAssertThrowsError(try DNSWire.parse(Data(bad), expectingTxID: 0x4242))
        // Pointer loop in the question name
        let loop = Data(be16(0x4242) + [0x81, 0x80] + be16(1) + be16(0) + be16(0) + be16(0) + [0xC0, 0x0C, 0, 1, 0, 1])
        XCTAssertThrowsError(try DNSWire.parse(loop, expectingTxID: 0x4242))
        // Wrong transaction ID
        XCTAssertThrowsError(try DNSWire.parse(reply([]), expectingTxID: 0x0001))
        // TC bit still short-circuits the answer section
        var tc = [UInt8](reply([rr(1, [192, 0, 2, 1])]))
        tc[2] = 0x83
        XCTAssertEqual(try DNSWire.parse(Data(tc), expectingTxID: 0x4242).truncated, true)
    }

    // MARK: Propagation consensus with the new record text

    func test_consensus_groupsQuotedTXTAndTrailingDotNamesRegardlessOfOrder() throws {
        let one = try values([rr(16, str("v=spf1 -all")), rr(16, str("site-verification=abc"))])
        let two = try values([rr(16, str("site-verification=abc")), rr(16, str("v=spf1 -all"))])
        let three = try values([rr(16, str("v=spf1 ~all"))])
        let answers: [PropagationAnswer] = [.records(one), .records(two), .records(three)]
        let g = PropagationConsensus.groups(Array(answers.indices)) { answers[$0] }
        XCTAssertEqual(g.count, 2)
        XCTAssertEqual(g.first?.rows, [0, 1])
        XCTAssertEqual(g.first?.answer, .records(["\"site-verification=abc\"", "\"v=spf1 -all\""]))
    }
}
