// Fixes160L7Tests.swift
// SNAP: Tests for the 1.6 Low fixes (group L7)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// 1.6 fixes: OIDs under arc 2 decode right, Bulk Discovery drops
// "(noSuchObject)" names and shows results as they come in, exports name
// what was scanned or connected, a miss in this Mac's ARP cache doesn't
// start launchd, banner grabs stay on the device, "This Mac" is on the
// default-route interface, Juniper MX routers are named right, and a
// refused UniFi Keychain read isn't retried. Nothing here touches the
// network, the Keychain or real preferences.

import XCTest
@testable import SNAP

// MARK: - #107 OIDs whose first arc is 2

final class OIDFirstArcTests: XCTestCase {
    private func roundTrip(_ oid: OID) throws -> OID? {
        let msg = SNMPMessage(version: .v2c, community: "public",
                              pduTag: ASN1Tag.getResponse.rawValue,
                              requestID: 7, errorStatus: 0, errorIndex: 0,
                              varBinds: [SNMPVarBind(oid: SNMPOID.sysObjectID, value: .oid(oid))])
        let decoded = try SNMPMessage.decode(msg.encode())
        guard case .oid(let o)? = decoded.varBinds.first?.value else { return nil }
        return o
    }

    func test_arc2WithMultiByteFirstValueDecodes() throws {
        // 2.999 combines to 1079, which takes two bytes.
        let oid = OID([2, 999, 3])
        XCTAssertEqual(try roundTrip(oid), oid)
    }

    func test_arc2WithSecondArcFortyOrMore() throws {
        // 2.40 combines to 120: one byte, but past the 0..79 of arcs 0 and 1.
        let oid = OID([2, 40, 1])
        XCTAssertEqual(try roundTrip(oid), oid)
    }

    func test_usualOIDsStillDecode() throws {
        for oid in [OID([1, 3, 6, 1, 2, 1, 1, 2, 0]), OID([0, 39]), OID([1, 0, 8802]), OID([2, 0])] {
            XCTAssertEqual(try roundTrip(oid), oid)
        }
    }
}

// MARK: - #108 sysDescr and sysName in Bulk Discovery

final class BulkSysTextTests: XCTestCase {
    func test_exceptionsAreNotNames() {
        XCTAssertNil(BulkDiscoveryModel.sysText(.noSuchObject))
        XCTAssertNil(BulkDiscoveryModel.sysText(.noSuchInstance))
        XCTAssertNil(BulkDiscoveryModel.sysText(.endOfMibView))
        XCTAssertNil(BulkDiscoveryModel.sysText(.null))
        XCTAssertNil(BulkDiscoveryModel.sysText(nil))
        XCTAssertNil(BulkDiscoveryModel.sysText(.octetString(Data("  ".utf8))))
    }

    func test_textIsKept() {
        XCTAssertEqual(BulkDiscoveryModel.sysText(.octetString(Data("switch-1\r\n".utf8))), "switch-1")
    }
}

// MARK: - #109 Exports name what was scanned or connected

@MainActor
final class ExportHeaderTests: XCTestCase {
    func test_bulkExportBeforeAnyScanUsesTheField() {
        let model = BulkDiscoveryModel()
        model.cidr = "192.0.2.0/24"
        XCTAssertTrue(model.exportText().hasPrefix("Bulk subnet discovery: 192.0.2.0/24\n"))
    }

    func test_uniFiExportBeforeConnectUsesTheField() {
        let suite = "snap.tests.L7.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = UniFiControllerModel(passwords: NoPasswords(), defaults: defaults)
        model.host = "https://192.0.2.1"
        XCTAssertNil(model.connectedController)
        XCTAssertTrue(model.exportText().hasPrefix("UniFi Controller: https://192.0.2.1\n"))
    }
}

private struct NoPasswords: UniFiPasswordStore {
    func save(host: String, username: String, password: String) -> Bool { true }
    func load(host: String, username: String) -> String? { nil }
    func delete(host: String, username: String) {}
}

// MARK: - #142, #151 Results arrive while Bulk Discovery is still going

@MainActor
final class BoundedForEachTests: XCTestCase {
    private actor Log {
        var started: [Int] = []
        var running = 0
        var peak = 0
        func start(_ i: Int) { started.append(i); running += 1; peak = max(peak, running) }
        func finish() { running -= 1 }
    }

    func test_resultsArriveBeforeTheLastItemStarts() async {
        let log = Log()
        var startedWhenFirstResultArrived: Int?
        var handled = 0
        await BulkDiscoveryModel.boundedForEach(Array(0..<20), limit: 3, work: { i in
            await log.start(i)
            try? await Task.sleep(nanoseconds: 2_000_000)
            await log.finish()
            return i
        }, handle: { _ in
            if startedWhenFirstResultArrived == nil {
                startedWhenFirstResultArrived = await log.started.count
            }
            handled += 1
            return true
        })
        XCTAssertEqual(handled, 20)
        let started = await log.started.count
        let peak = await log.peak
        XCTAssertEqual(started, 20)
        XCTAssertLessThanOrEqual(peak, 3)
        XCTAssertLessThan(startedWhenFirstResultArrived ?? 20, 20)
    }

    func test_stopStartsNothingMore() async {
        let log = Log()
        var handled = 0
        await BulkDiscoveryModel.boundedForEach(Array(0..<50), limit: 2, work: { i in
            await log.start(i)
            await log.finish()
            return i
        }, handle: { _ in
            handled += 1
            return handled < 3
        })
        XCTAssertEqual(handled, 3)
        let started = await log.started.count
        XCTAssertLessThanOrEqual(started, 4)
    }

    func test_emptyList() async {
        var handled = 0
        await BulkDiscoveryModel.boundedForEach([Int](), limit: 4, work: { $0 }, handle: { _ in
            handled += 1
            return true
        })
        XCTAssertEqual(handled, 0)
    }
}

// MARK: - #110 A miss in this Mac's ARP cache isn't a withheld table

final class ARPMissTests: XCTestCase {
    private let noEntry = "? (192.0.2.50) -- no entry\n"
    private let table = "? (192.0.2.1) at 0:0:5e:0:53:1 on en0 ifscope [ethernet]\n"

    private func lookup(_ args: [String], direct: String, table: String) async -> (String, Bool) {
        var askedLaunchd = false
        let out = await WithheldLists.arp(args, timeout: 5, onNetwork: { true },
                                          run: { a, _ in a == ["-an"] ? table : direct },
                                          viaLaunchd: { _ in askedLaunchd = true; return "launchd" })
        return (out, askedLaunchd)
    }

    func test_missWithTableSharedSkipsLaunchd() async {
        let (out, asked) = await lookup(["-n", "192.0.2.50"], direct: noEntry, table: table)
        XCTAssertEqual(out, noEntry)
        XCTAssertFalse(asked)
    }

    func test_missWithTableWithheldAsksLaunchd() async {
        let (out, asked) = await lookup(["-n", "192.0.2.50"], direct: noEntry, table: "")
        XCTAssertEqual(out, "launchd")
        XCTAssertTrue(asked)
    }

    func test_emptyWholeTableStillAsksLaunchd() async {
        let (out, asked) = await lookup(["-an"], direct: "", table: "")
        XCTAssertEqual(out, "launchd")
        XCTAssertTrue(asked)
    }

    func test_hitNeverAsksLaunchd() async {
        let (out, asked) = await lookup(["-n", "192.0.2.1"], direct: table, table: "")
        XCTAssertEqual(out, table)
        XCTAssertFalse(asked)
    }
}

// MARK: - #161 Banner grabs stay on the device

final class BannerRedirectTests: XCTestCase {
    func test_sameDeviceRedirectIsFollowed() {
        XCTAssertTrue(PermissiveTLS.allowsRedirect(from: URL(string: "http://192.0.2.10:80/"),
                                                   to: URL(string: "https://192.0.2.10/login")))
    }

    func test_redirectOffTheDeviceIsNotFollowed() {
        XCTAssertFalse(PermissiveTLS.allowsRedirect(from: URL(string: "http://192.0.2.10/"),
                                                    to: URL(string: "https://example.com/portal")))
        XCTAssertFalse(PermissiveTLS.allowsRedirect(from: URL(string: "http://192.0.2.10/"),
                                                    to: URL(string: "http://198.51.100.7/")))
        XCTAssertFalse(PermissiveTLS.allowsRedirect(from: nil, to: URL(string: "http://192.0.2.10/")))
    }
}

// MARK: - #162 "This Mac" on the default-route interface

final class ThisMacInterfaceTests: XCTestCase {
    private let addrs: [(name: String, ip: String)] = [("en0", "192.0.2.20"), ("en7", "198.51.100.20")]

    func test_defaultRouteInterfaceWins() {
        XCTAssertEqual(DeviceIdentifier.pickPrimary(addrs, defaultInterface: "en7"), "198.51.100.20")
    }

    func test_firstWhenNoDefaultRoute() {
        XCTAssertEqual(DeviceIdentifier.pickPrimary(addrs, defaultInterface: nil), "192.0.2.20")
        XCTAssertEqual(DeviceIdentifier.pickPrimary(addrs, defaultInterface: "utun3"), "192.0.2.20")
        XCTAssertNil(DeviceIdentifier.pickPrimary([], defaultInterface: "en0"))
    }
}

// MARK: - #176 Juniper MX routers

final class JuniperProductTests: XCTestCase {
    func test_mx240AndMX80AreRouters() {
        let mx240 = SysObjectIDDatabase.match(OID([1, 3, 6, 1, 4, 1, 2636, 1, 1, 1, 2, 29]))
        XCTAssertEqual(mx240?.role, .router)
        XCTAssertEqual(mx240?.model, "MX240")
        let mx80 = SysObjectIDDatabase.match(OID([1, 3, 6, 1, 4, 1, 2636, 1, 1, 1, 2, 57]))
        XCTAssertEqual(mx80?.role, .router)
        XCTAssertEqual(mx80?.model, "MX80")
    }
}

// MARK: - #143 UniFi logout

final class UniFiLogoutTests: XCTestCase {
    func test_logoutPaths() {
        XCTAssertEqual(UniFiClient.logoutPath(.modern), "/api/auth/logout")
        XCTAssertEqual(UniFiClient.logoutPath(.legacy), "/api/logout")
    }
}

// MARK: - #177 A refused UniFi Keychain read isn't retried

final class UniFiRefusedReadTests: XCTestCase {
    private let key = "https://192.0.2.1|test-user"

    func test_refusedReadIsRememberedUntilCleared() {
        let refusals = UniFiRefusedReads()
        var reads = 0
        let refuse: (String, String) -> SNMPSecretLookup = { _, _ in reads += 1; return .failed }
        XCTAssertNil(UniFiKeychain.load(key: key, refusals: refusals, read: refuse, migrate: { _ in }))
        XCTAssertNil(UniFiKeychain.load(key: key, refusals: refusals, read: refuse, migrate: { _ in }))
        XCTAssertEqual(reads, 1)
        refusals.clear(key)
        let found = UniFiKeychain.load(key: key, refusals: refusals,
                                       read: { _, _ in .found("not-a-real-password") }, migrate: { _ in })
        XCTAssertEqual(found, "not-a-real-password")
    }

    func test_missingCurrentFallsBackToLegacyAndMigrates() {
        let refusals = UniFiRefusedReads()
        var migrated: String?
        let out = UniFiKeychain.load(key: key, refusals: refusals, read: { service, _ in
            service == UniFiKeychain.legacyService ? .found("not-a-real-password") : .missing
        }, migrate: { migrated = $0 })
        XCTAssertEqual(out, "not-a-real-password")
        XCTAssertEqual(migrated, "not-a-real-password")
        XCTAssertFalse(refusals.contains(key))
    }

    func test_nothingSavedIsNotARefusal() {
        let refusals = UniFiRefusedReads()
        XCTAssertNil(UniFiKeychain.load(key: key, refusals: refusals, read: { _, _ in .missing }, migrate: { _ in }))
        XCTAssertFalse(refusals.contains(key))
    }
}
