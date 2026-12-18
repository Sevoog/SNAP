// Fixes1511DiscoveryTests.swift
// SNAP: Tests for the 1.5.11 fixes to MAC vendor lookup, Network Map rescans and UniFi Remember
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Addresses are documentation values (192.0.2.x, 198.51.100.x and
// 00:00:5e:00:53:xx) or obvious fakes. The UniFi tests use an in-memory
// password store and a test UserDefaults suite, never the real Keychain or
// preferences. Nothing here touches the network.

import XCTest
@testable import SNAP

// MARK: - MAC padding and vendor lookup

final class MACPaddingTests: XCTestCase {

    func test_paddedMAC_padsArpsOneDigitBytes() {
        XCTAssertEqual(OUIDatabase.paddedMAC("0:0:5e:0:53:1"), "00:00:5e:00:53:01")
        XCTAssertEqual(OUIDatabase.paddedMAC("0:0:5E:0:53:A"), "00:00:5e:00:53:0a")
        XCTAssertEqual(OUIDatabase.paddedMAC("00:00:5e:00:53:ff"), "00:00:5e:00:53:ff")
        XCTAssertEqual(OUIDatabase.paddedMAC("0-0-5e-0-53-1"), "00:00:5e:00:53:01")
        XCTAssertEqual(OUIDatabase.paddedMAC("0000.5e00.5301"), "00:00:5e:00:53:01")
    }

    func test_paddedMAC_rejectsWhatIsNotAMAC() {
        for s in ["", "(incomplete)", "0:0:5e:0:53", "0:0:5e:0:53:1:2", "0:0:5e:0:53:1zz", "aa:bb"] {
            XCTAssertNil(OUIDatabase.paddedMAC(s), s)
        }
    }

    func test_normalize_padsEachByteBeforeTakingThePrefix() {
        // Before the fix, 0:0:5e:... became "005E05", someone else's prefix.
        XCTAssertEqual(OUIDatabase.normalize("0:0:5e:0:53:1"), "00005E")
        XCTAssertEqual(OUIDatabase.normalize("0:c:29:0:53:2"), "000C29")
        XCTAssertEqual(OUIDatabase.normalize("a:b:c:d:e:f"), "0A0B0C")
        // Forms that already worked still do.
        XCTAssertEqual(OUIDatabase.normalize("00:0C:29:00:53:02"), "000C29")
        XCTAssertEqual(OUIDatabase.normalize("000C.2900.5302"), "000C29")
        XCTAssertEqual(OUIDatabase.normalize("000c29005302"), "000C29")
        XCTAssertNil(OUIDatabase.normalize("aa:bb"))
    }

    func test_lookup_findsVendorForArpStyleMAC() {
        // The bundled registry, through the one-digit form arp prints.
        XCTAssertEqual(OUIDatabase.lookup("0:0:5e:0:53:1"), "ICANN, IANA Department")
        // The curated map too.
        XCTAssertEqual(OUIDatabase.lookup("0:c:29:0:53:2"), "VMware")
        XCTAssertEqual(OUIDatabase.lookup("0:11:32:0:53:3"), "Synology")
    }

    func test_roleHint_findsRoleForArpStyleMAC() {
        let h = OUIDatabase.roleHint("0:11:32:0:53:3")
        XCTAssertEqual(h?.vendor, "Synology")
        XCTAssertEqual(h?.role, .nas)
    }

    @MainActor
    func test_arpTable_showsAndLooksUpThePaddedMAC() {
        let raw = "? (192.0.2.10) at 0:c:29:0:53:2 on en0 ifscope [ethernet]\n"
        let entries = ARPTableView.parseARP(raw, gateway: nil)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.mac, "00:0c:29:00:53:02")
        XCTAssertEqual(entries.first?.vendor, "VMware")
    }
}

// MARK: - Network Map

@MainActor
final class NetworkMapRescanTests: XCTestCase {

    private let arp = """
    ? (192.0.2.1) at 0:0:5e:0:53:1 on en0 ifscope [ethernet]
    ? (192.0.2.20) at 0:c:29:0:53:2 on en0 ifscope [ethernet]
    ? (192.0.2.30) at (incomplete) on en0 ifscope [ethernet]
    ? (192.0.2.255) at ff:ff:ff:ff:ff:ff on en0 ifscope [ethernet]
    ? (224.0.0.251) at 1:0:5e:0:0:fb on en0 ifscope permanent [ethernet]
    ? (198.51.100.7) at 0:0:5e:0:53:7 on en1 ifscope [ethernet]
    ? (169.254.1.1) at 0:0:5e:0:53:8 on en0 [ethernet]
    """

    private func targets(_ range: String) -> Set<String> {
        guard case .success(let r) = ScanRange.parse(range, maxHosts: 65_536) else {
            XCTFail("bad range \(range)")
            return []
        }
        return Set(r.addresses())
    }

    func test_arpEntries_keepOnlyTheScannedRange() {
        let found = NetworkMapModel.arpEntries(arp, inScan: targets("192.0.2.0/24"))
        XCTAssertEqual(found.map(\.ip), ["192.0.2.1", "192.0.2.20"])
        XCTAssertEqual(found.map(\.mac), ["00:00:5e:00:53:01", "00:0c:29:00:53:02"])
    }

    func test_arpEntries_skipBroadcastAndMulticastEvenWhenInRange() {
        // A last-octet range includes .255, and a typed range can include
        // multicast addresses. Neither is a device.
        let wide = targets("192.0.2.1-255").union(["224.0.0.251"])
        let ips = NetworkMapModel.arpEntries(arp, inScan: wide).map(\.ip)
        XCTAssertFalse(ips.contains("192.0.2.255"))
        XCTAssertFalse(ips.contains("224.0.0.251"))
        XCTAssertEqual(ips, ["192.0.2.1", "192.0.2.20"])
    }

    func test_arpEntries_otherRangeListsNothingFromThisLAN() {
        let ips = NetworkMapModel.arpEntries(arp, inScan: targets("198.51.100.0/24")).map(\.ip)
        XCTAssertEqual(ips, ["198.51.100.7"])
    }

    func test_startFresh_dropsTheLastScansDevicesAndTags() {
        let model = NetworkMapModel()
        var old = NetworkDevice(id: "192.0.2.5", ip: "192.0.2.5")
        old.status = .alive
        old.identity.merge(.gatewayDetected)
        model.devices = [old]
        model.gatewayIP = "192.0.2.5"
        model.selfIP = "192.0.2.6"

        model.startFresh(targets: ["192.0.2.1", "192.0.2.2"])

        XCTAssertTrue(model.devices.isEmpty)
        XCTAssertNil(model.gatewayIP)
        XCTAssertNil(model.selfIP)
    }

    func test_rescan_doesNotStackSignalsOrKeepOldNames() {
        let model = NetworkMapModel()
        let ip = "192.0.2.40"
        let first = DeviceIdentifierResult(perIP: [ip: [.gatewayDetected]], gatewayIP: nil, selfIP: nil)

        model.startFresh(targets: [ip])
        model.applyLANSweep(first)
        let afterOne = model.devices.first { $0.ip == ip }?.identity.signals.count

        model.startFresh(targets: [ip])
        model.applyLANSweep(first)
        let afterTwo = model.devices.first { $0.ip == ip }?.identity.signals.count

        XCTAssertEqual(afterOne, 1)
        XCTAssertEqual(afterTwo, 1)
        XCTAssertEqual(model.devices.count, 1)
    }

    func test_lanSweep_dropsAnswersFromOutsideTheRange() {
        let model = NetworkMapModel()
        model.startFresh(targets: ["192.0.2.40"])
        model.applyLANSweep(DeviceIdentifierResult(
            perIP: ["192.0.2.40": [.selfDetected], "198.51.100.9": [.selfDetected]],
            gatewayIP: nil, selfIP: nil))
        XCTAssertEqual(model.devices.map(\.ip), ["192.0.2.40"])
    }
}

// MARK: - UniFi Remember

/// Stands in for the Keychain.
private final class MemoryPasswords: UniFiPasswordStore {
    var items: [String: String] = [:]
    var deletes: [String] = []

    func save(host: String, username: String, password: String) -> Bool {
        items["\(host)|\(username)"] = password
        return true
    }
    func load(host: String, username: String) -> String? {
        items["\(host)|\(username)"]
    }
    func delete(host: String, username: String) {
        deletes.append("\(host)|\(username)")
        items["\(host)|\(username)"] = nil
    }
}

@MainActor
final class UniFiRememberTests: XCTestCase {

    private let suiteName = "com.sevagbardakjian.snap.tests.Fixes1511DiscoveryTests"
    private let host = "https://192.0.2.1"
    private let key = "https://192.0.2.1|admin"

    private func withTestStore(_ body: (MemoryPasswords, UserDefaults) throws -> Void) rethrows {
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try body(MemoryPasswords(), defaults)
    }

    /// A model as it opens after a connect with Remember on.
    private func remembered(_ store: MemoryPasswords, _ defaults: UserDefaults) -> UniFiControllerModel {
        defaults.set(host, forKey: UniFiSettings.hostKey)
        defaults.set("admin", forKey: UniFiSettings.userKey)
        defaults.set(true, forKey: UniFiSettings.rememberKey)
        store.items[key] = "not-a-real-password"
        return UniFiControllerModel(passwords: store, defaults: defaults)
    }

    func test_rememberedPasswordFillsIn() {
        withTestStore { store, defaults in
            let model = remembered(store, defaults)
            XCTAssertTrue(model.rememberCredentials)
            XCTAssertEqual(model.password, "not-a-real-password")
        }
    }

    func test_untickingRememberDeletesTheSavedPassword() {
        withTestStore { store, defaults in
            let model = remembered(store, defaults)
            model.userSetRemember(false)
            XCTAssertFalse(model.rememberCredentials)
            XCTAssertNil(store.items[key])
            XCTAssertFalse(defaults.bool(forKey: UniFiSettings.rememberKey))
            // A new window doesn't fill it in again.
            XCTAssertEqual(UniFiControllerModel(passwords: store, defaults: defaults).password, "")
        }
    }

    func test_untickingAfterEditingTheFieldsStillDeletesTheSavedOne() {
        withTestStore { store, defaults in
            let model = remembered(store, defaults)
            model.username = "someone-else"
            model.userSetRemember(false)
            XCTAssertNil(store.items[key])
        }
    }

    func test_tickingRememberSavesNothingUntilConnect() {
        withTestStore { store, defaults in
            let model = UniFiControllerModel(passwords: store, defaults: defaults)
            model.password = "not-a-real-password"
            model.userSetRemember(true)
            XCTAssertTrue(model.rememberCredentials)
            XCTAssertTrue(store.items.isEmpty)
            XCTAssertTrue(store.deletes.isEmpty)
        }
    }

    func test_disconnectWithRememberOnKeepsThePassword() {
        withTestStore { store, defaults in
            let model = remembered(store, defaults)
            model.disconnect()
            XCTAssertEqual(store.items[key], "not-a-real-password")
            XCTAssertTrue(store.deletes.isEmpty)
        }
    }

    func test_disconnectWithRememberOffDeletesThePassword() {
        withTestStore { store, defaults in
            // A password left over from an earlier session, Remember now off.
            defaults.set(host, forKey: UniFiSettings.hostKey)
            defaults.set("admin", forKey: UniFiSettings.userKey)
            store.items[key] = "not-a-real-password"
            let model = UniFiControllerModel(passwords: store, defaults: defaults)
            XCTAssertFalse(model.rememberCredentials)
            model.disconnect()
            XCTAssertNil(store.items[key])
        }
    }
}
