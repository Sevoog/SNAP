// Fixes160X1Tests.swift
// SNAP: Tests for the 1.6 owner decisions (group X1)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// 1.6 decisions: Network Health treats a blocked port 25 as normal, the
// SSL/TLS grade counts the TLS version, cipher, signature and key size and
// explains each deduction, and MTR can trace the route with UDP or ICMP.
// Nothing here uses the network or SNAP's real preferences.

import XCTest
@testable import SNAP

// MARK: - Network Health: port 25

@MainActor
final class Fixes160X1PortTests: XCTestCase {

    private func check(_ port: UInt16) -> PortBlockingChecks.Check {
        PortBlockingChecks.checks.first { $0.port == port && !$0.udpSTUN }!
    }

    private func category(_ statuses: [HealthStatus]) -> HealthCategory {
        HealthCategory(id: "t", title: "Test", icon: "circle",
                       checks: statuses.enumerated().map { HealthCheck(label: "c\($0.offset)", detail: "", status: $0.element, result: "") })
    }

    func test_port25Blocked_isNeutralInformation() {
        let (status, result) = PortBlockingChecks.outcome(for: check(25), connected: false, ms: 0, resolved: true)
        XCTAssertEqual(status, .info)
        XCTAssertEqual(result, "Blocked (normal for home connections)")
        XCTAssertEqual(status.label, "Blocked")
        XCTAssertEqual(status.severity, 0)
    }

    func test_port25Open_showsNormally() {
        let (status, result) = PortBlockingChecks.outcome(for: check(25), connected: true, ms: 42, resolved: true)
        XCTAssertEqual(status, .ok)
        XCTAssertEqual(result, "open · 42 ms")
    }

    func test_port25LookupFailure_unchanged() {
        let (status, _) = PortBlockingChecks.outcome(for: check(25), connected: false, ms: 0, resolved: false)
        XCTAssertEqual(status, .warning)
    }

    func test_otherPorts_unchanged() {
        XCTAssertEqual(PortBlockingChecks.outcome(for: check(22), connected: false, ms: 0, resolved: true).0, .fail)
        XCTAssertEqual(PortBlockingChecks.outcome(for: check(587), connected: false, ms: 0, resolved: true).0, .fail)
        XCTAssertEqual(PortBlockingChecks.outcome(for: check(443), connected: false, ms: 0, resolved: true).0, .warning)
        XCTAssertEqual(PortBlockingChecks.outcome(for: check(80), connected: false, ms: 0, resolved: true).0, .warning)
        XCTAssertEqual(PortBlockingChecks.outcome(for: check(993), connected: true, ms: 5, resolved: true).0, .ok)
        // Only port 25 is marked as normal to find blocked
        XCTAssertEqual(PortBlockingChecks.checks.filter(\.blockedIsNormal).map(\.port), [25])
    }

    func test_port25AloneNeverMakesTheNetworkRestricted() {
        let ports = category([.ok, .info, .ok, .ok])
        XCTAssertEqual(ports.aggregate, .ok)
        XCTAssertEqual(ports.summaryText, "3 pass · 1 blocked (normal)")
        let v = NetworkHealthModel.verdict(for: [category([.ok, .ok]), ports], offline: false)
        XCTAssertEqual(v?.title, "Clean Network")
    }

    func test_realFailureStillRestrictedAlongsidePort25() {
        let v = NetworkHealthModel.verdict(for: [category([.ok]), category([.info, .fail])], offline: false)
        XCTAssertEqual(v?.title, "Restricted")
        let w = NetworkHealthModel.verdict(for: [category([.warning]), category([.info, .ok])], offline: false)
        XCTAssertEqual(w?.title, "Suspicious")
    }
}

// MARK: - SSL/TLS grade

final class Fixes160X1GradeTests: XCTestCase {

    /// A healthy modern site: TLS 1.3, AES-GCM, SHA-256, RSA 2048, trusted, valid.
    private func healthy() -> CertInfo {
        var c = CertInfo()
        c.daysUntilExpiry = 80
        c.isTrusted = true
        c.trustChecked = true
        c.tlsVersion = "TLS 1.3"
        c.cipherSuite = "TLS_AES_128_GCM_SHA256"
        c.signatureAlgorithm = "SHA-256 with RSA"
        c.publicKeyType = "RSA 2048-bit"
        c.publicKeyIsRSA = true
        c.publicKeyBits = 2048
        return c
    }

    func test_healthySite_isA_withNoReasons() {
        XCTAssertEqual(SSLGrader.grade(healthy()), SSLGrader.Grade(letter: "A", reasons: []))
        var c = healthy()
        c.cipherSuite = "TLS_CHACHA20_POLY1305_SHA256"
        c.signatureAlgorithm = "ECDSA with SHA-256"
        c.publicKeyType = "EC 256-bit"; c.publicKeyIsRSA = false; c.publicKeyBits = 256
        XCTAssertEqual(SSLGrader.grade(c).letter, "A")
        c.tlsVersion = "TLS 1.2"
        c.cipherSuite = "TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384"
        XCTAssertEqual(SSLGrader.grade(c), SSLGrader.Grade(letter: "A", reasons: []))
    }

    func test_existingRules_keepTheirGrades() {
        var c = healthy(); c.isExpired = true; c.daysUntilExpiry = 0
        XCTAssertEqual(SSLGrader.grade(c).letter, "F")
        XCTAssertEqual(SSLGrader.grade(c).reasons, ["The certificate has expired."])

        c = healthy(); c.isSelfSigned = true; c.isTrusted = false
        XCTAssertEqual(SSLGrader.grade(c).letter, "C")
        XCTAssertEqual(SSLGrader.grade(c).reasons.count, 1, "self-signed isn't counted twice")

        c = healthy(); c.isTrusted = false
        XCTAssertEqual(SSLGrader.grade(c), SSLGrader.Grade(letter: "C", reasons: ["macOS doesn't trust this certificate."]))

        c = healthy(); c.daysUntilExpiry = 5
        XCTAssertEqual(SSLGrader.grade(c), SSLGrader.Grade(letter: "B", reasons: ["The certificate expires in 5 days."]))
        c.daysUntilExpiry = 1
        XCTAssertEqual(SSLGrader.grade(c).reasons, ["The certificate expires in 1 day."])
    }

    func test_unfinishedTrustCheck_isNotMarkedDown() {
        var c = healthy()
        c.isTrusted = false
        c.trustChecked = false
        XCTAssertEqual(SSLGrader.grade(c), SSLGrader.Grade(letter: "A", reasons: []))
    }

    func test_oldTLSVersions_lowerTheGrade() {
        for v in ["TLS 1.0", "TLS 1.1"] {
            var c = healthy(); c.tlsVersion = v
            c.cipherSuite = "TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"
            let g = SSLGrader.grade(c)
            XCTAssertEqual(g.letter, "C", v)
            XCTAssertEqual(g.reasons, ["The server uses \(v), an outdated version. TLS 1.2 or 1.3 is expected."])
        }
        // An unknown version number costs nothing
        var c = healthy(); c.tlsVersion = "0x7F1C"
        XCTAssertEqual(SSLGrader.grade(c).letter, "A")
    }

    func test_weakCiphers_lowerTheGrade() {
        func grade(_ suite: String) -> SSLGrader.Grade {
            var c = healthy(); c.tlsVersion = "TLS 1.2"; c.cipherSuite = suite
            return SSLGrader.grade(c)
        }
        XCTAssertEqual(grade("TLS_RSA_WITH_NULL_SHA").letter, "F")
        XCTAssertEqual(grade("TLS_RSA_EXPORT_WITH_RC4_40_MD5").letter, "F")
        XCTAssertEqual(grade("TLS_ECDHE_RSA_WITH_RC4_128_SHA").letter, "C")
        XCTAssertEqual(grade("TLS_ECDHE_RSA_WITH_3DES_EDE_CBC_SHA").letter, "C")

        let cbc = grade("TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA")
        XCTAssertEqual(cbc.letter, "B")
        XCTAssertEqual(cbc.reasons, ["The cipher uses CBC mode, which is older and less safe than GCM or ChaCha20."])

        let noFS = grade("TLS_RSA_WITH_AES_128_GCM_SHA256")
        XCTAssertEqual(noFS.letter, "B")
        XCTAssertEqual(noFS.reasons.count, 1)
        XCTAssertTrue(noFS.reasons[0].hasPrefix("The cipher has no forward secrecy"))

        // CBC and no forward secrecy: both explained, worst letter wins
        XCTAssertEqual(grade("TLS_RSA_WITH_AES_256_CBC_SHA").letter, "B")
        XCTAssertEqual(grade("TLS_RSA_WITH_AES_256_CBC_SHA").reasons.count, 2)

        // Forward secrecy from DHE and ECDHE, and every TLS 1.3 suite
        XCTAssertEqual(grade("TLS_DHE_RSA_WITH_AES_128_GCM_SHA256").letter, "A")
        XCTAssertEqual(grade("TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256").letter, "A")
        XCTAssertEqual(grade("TLS_AES_256_GCM_SHA384").letter, "A")
        // A suite SNAP can't name costs nothing
        XCTAssertEqual(grade("0xABCD").letter, "A")
        XCTAssertEqual(grade("").letter, "A")
    }

    func test_cipherNamesTheGraderReliesOn() {
        XCTAssertEqual(TLSProbe.cipherSuiteName(0x000A), "TLS_RSA_WITH_3DES_EDE_CBC_SHA")
        XCTAssertEqual(TLSProbe.cipherSuiteName(0x0005), "TLS_RSA_WITH_RC4_128_SHA")
        XCTAssertEqual(TLSProbe.cipherSuiteName(0x0002), "TLS_RSA_WITH_NULL_SHA")
        XCTAssertEqual(TLSProbe.cipherSuiteName(0x009E), "TLS_DHE_RSA_WITH_AES_128_GCM_SHA256")
    }

    func test_weakSignatures_lowerTheGrade() {
        var c = healthy(); c.signatureAlgorithm = "SHA-1 with RSA"
        XCTAssertEqual(SSLGrader.grade(c), SSLGrader.Grade(letter: "C", reasons: ["The certificate is signed with SHA-1, which is no longer safe."]))
        c.signatureAlgorithm = "ECDSA with SHA-1"
        XCTAssertEqual(SSLGrader.grade(c).letter, "C")
        c.signatureAlgorithm = "MD5 with RSA"
        XCTAssertEqual(SSLGrader.grade(c), SSLGrader.Grade(letter: "F", reasons: ["The certificate is signed with MD5, which is broken and easy to forge."]))
        XCTAssertEqual(CertParser.signatureAlgorithmName(oid: "1.2.840.113549.1.1.2"), "MD2 with RSA")
        c.signatureAlgorithm = "MD2 with RSA"
        XCTAssertEqual(SSLGrader.grade(c).letter, "F")
        for good in ["SHA-384 with RSA", "SHA-512 with RSA", "ECDSA with SHA-384", "Ed25519", "RSA-PSS"] {
            c.signatureAlgorithm = good
            XCTAssertEqual(SSLGrader.grade(c).letter, "A", good)
        }
    }

    func test_smallRSAKeys_lowerTheGrade() {
        var c = healthy(); c.publicKeyBits = 1024
        XCTAssertEqual(SSLGrader.grade(c), SSLGrader.Grade(letter: "C", reasons: ["The RSA key is only 1024 bits. 2048 bits or more is expected."]))
        c.publicKeyBits = 4096
        XCTAssertEqual(SSLGrader.grade(c).letter, "A")
        // EC keys are much shorter for the same strength
        c.publicKeyIsRSA = false; c.publicKeyBits = 256
        XCTAssertEqual(SSLGrader.grade(c).letter, "A")
    }

    func test_reasons_worstFirst_andWorstLetterWins() {
        var c = healthy()
        c.daysUntilExpiry = 3                       // B
        c.tlsVersion = "TLS 1.0"                    // C
        c.cipherSuite = "TLS_RSA_WITH_NULL_SHA"     // F, plus B for no forward secrecy
        let g = SSLGrader.grade(c)
        XCTAssertEqual(g.letter, "F")
        XCTAssertEqual(g.reasons.count, 4)
        XCTAssertEqual(g.reasons.first, "The connection isn't encrypted (the cipher is NULL).")
        XCTAssertEqual(g.reasons[1], "The server uses TLS 1.0, an outdated version. TLS 1.2 or 1.3 is expected.")
        XCTAssertEqual(g.reasons[2], "The certificate expires in 3 days.")
    }

    func test_parser_readsKeyKind() throws {
        // A self-signed EC test certificate for example.com (see Fixes160L4Tests)
        let b64 = "MIICSDCCAe+gAwIBAgIJAOajMx8PlBG3MAoGCCqGSM49BAMCMBYxFDASBgNVBAMMC2V4YW1wbGUuY29tMB4XDTI2MTEyNjAwNTA1OVoXDTI2MTIyNjAwNTA1OVowFjEUMBIGA1UEAwwLZXhhbXBsZS5jb20wggFLMIIBAwYHKoZIzj0CATCB9wIBATAsBgcqhkjOPQEBAiEA/////wAAAAEAAAAAAAAAAAAAAAD///////////////8wWwQg/////wAAAAEAAAAAAAAAAAAAAAD///////////////wEIFrGNdiqOpPns+u9VXaYhrxlHQawzFOw9jvOPD4n0mBLAxUAxJ02CIbnBJNqZnjhE50mt4GffpAEQQRrF9Hy4SxCR/i85uVjpEDydwN9gS3rM6D0oTlF2JjClk/jQuL+Gn+bjufrSnwPnhYrzjNXazFezsu2QGg3v1H1AiEA/////wAAAAD//////////7zm+q2nF56E87nKwvxjJVECAQEDQgAEezLMDJgbUUshtPf765G7eeQC+5gm5dP2zeRrCS7OCrx6PTdrcnW+5AhTVXHNovRFH2z0Zko0N848ecGLz3Wue6MyMDAwLgYDVR0RBCcwJYILZXhhbXBsZS5jb22HBMAAAgqHECABDbgAAAAAAAAAAAAAAAEwCgYIKoZIzj0EAwIDRwAwRAIgRkWJUSnl4rPt8Qcckjbr116nH5h/HzK3zes682e7gvACIGcza7LKf7FbNjSWtDz1ZuvNuL37SVMK/CAMtU5sFohL"
        let der = try XCTUnwrap(Data(base64Encoded: b64))
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        let ci = CertParser.parse(cert)
        XCTAssertFalse(ci.publicKeyIsRSA)
        // An EC key is never graded on RSA key size, whatever its bit count
        XCTAssertEqual(SSLGrader.grade(ci).reasons.filter { $0.contains("RSA key") }, [])
    }
}

// MARK: - MTR route discovery

@MainActor
final class Fixes160X1MTRTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "snap.tests.X1.MTR.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func test_udpArguments_unchanged() {
        XCTAssertEqual(MTRModel.tracerouteArguments(target: "example.com", maxHops: 25, method: .udp),
                       ["-n", "-q", "1", "-m", "25", "-w", "2", "example.com"])
    }

    func test_icmpArguments_addDashI() {
        XCTAssertEqual(MTRModel.tracerouteArguments(target: "192.0.2.1", maxHops: 30, method: .icmp),
                       ["-I", "-n", "-q", "1", "-m", "30", "-w", "2", "192.0.2.1"])
    }

    func test_setting_defaultsToUDP_andIsRemembered() {
        XCTAssertEqual(MTRTraceMethod.defaultsKey, "com.sevagbardakjian.snap.mtr.traceMethod")
        let first = MTRModel(defaults: defaults)
        XCTAssertEqual(first.traceMethod, .udp)
        XCTAssertNil(defaults.string(forKey: MTRTraceMethod.defaultsKey))

        first.traceMethod = .icmp
        XCTAssertEqual(defaults.string(forKey: MTRTraceMethod.defaultsKey), "icmp")
        XCTAssertEqual(MTRModel(defaults: defaults).traceMethod, .icmp)

        first.traceMethod = .udp
        XCTAssertEqual(MTRModel(defaults: defaults).traceMethod, .udp)
    }

    func test_setting_unknownValueFallsBackToUDP() {
        defaults.set("tcp", forKey: MTRTraceMethod.defaultsKey)
        XCTAssertEqual(MTRTraceMethod.load(from: defaults), .udp)
    }

    func test_labelsAndHelp() {
        XCTAssertEqual(MTRTraceMethod.allCases.map(\.label), ["UDP", "ICMP"])
        XCTAssertEqual(MTRTraceMethod.help, "ICMP finds the route to hosts that ignore UDP traceroute probes.")
    }

    func test_icmpTraceThatReachesTheTarget_isLeftAlone() {
        let out = """
        traceroute to example.com (198.51.100.7), 25 hops max, 72 byte packets
         1  192.0.2.1  1.0 ms
         2  *
         3  198.51.100.7  9.8 ms
        """
        let path = MTRModel.withDestination(MTRModel.parseTraceroute(out), destination: MTRModel.parseDestination(out))
        XCTAssertEqual(path, ["192.0.2.1", "*", "198.51.100.7"])
    }
}
