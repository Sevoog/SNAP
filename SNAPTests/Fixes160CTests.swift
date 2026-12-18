// Fixes160CTests.swift
// SNAP: Tests for the 1.6 fixes to Network Map naming and roles, the SNMP
// sysObjectID table, SNMP neighbor hops and discovery concurrency
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Addresses are documentation values (192.0.2.x, 198.51.100.x and
// 00:00:5e:00:53:xx) and names use example.com. The SNMP tests use an
// in-memory secret store and a test UserDefaults suite, never the real
// Keychain or preferences. Nothing here touches the network.

import XCTest
@testable import SNAP

final class Fixes160CIdentityTests: XCTestCase {

    private func identity(_ signals: [IdentitySignal]) -> DeviceIdentity {
        var id = DeviceIdentity()
        for s in signals { id.merge(s) }
        return id
    }

    private func role(forHostname h: String) -> DeviceRole {
        identity([.reverseDNS(hostname: h)]).role
    }

    // MARK: #28 SSDP model

    func test_ssdp_usnIsNotTakenAsTheModel() {
        let rootDevice = "HTTP/1.1 200 OK\r\nSERVER: Linux/5.4 UPnP/1.0 MiniUPnPd/2.2\r\n"
            + "LOCATION: http://192.0.2.1:5000/rootDesc.xml\r\n"
            + "USN: uuid:00000000-0000-0000-0000-000000000001::upnp:rootdevice\r\n\r\n"
        guard case let .ssdp(server, model, location) = SSDPCollector.parseResponse(rootDevice) else {
            return XCTFail("expected an SSDP signal")
        }
        XCTAssertNil(model)
        XCTAssertEqual(server, "Linux/5.4 UPnP/1.0 MiniUPnPd/2.2")
        XCTAssertEqual(location, "http://192.0.2.1:5000/rootDesc.xml")

        let urn = "HTTP/1.1 200 OK\r\nUSN: uuid:00000000-0000-0000-0000-000000000001"
            + "::urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n"
        guard case let .ssdp(_, model2, _) = SSDPCollector.parseResponse(urn) else {
            return XCTFail("expected an SSDP signal")
        }
        XCTAssertNil(model2)
        XCTAssertNil(identity([.ssdp(server: nil, model: model2, location: nil)]).model)
    }

    func test_ssdp_modelNameHeaderStillUsed() {
        let text = "HTTP/1.1 200 OK\r\nX-MODEL-NAME: Example TV 55\r\n"
            + "USN: uuid:1::upnp:rootdevice\r\n\r\n"
        guard case let .ssdp(_, model, _) = SSDPCollector.parseResponse(text) else {
            return XCTFail("expected an SSDP signal")
        }
        XCTAssertEqual(model, "Example TV 55")
    }

    // MARK: #29 NetBIOS file-server name

    func test_netbios_fileServerNameIsNotNAS() {
        let id = identity([.netbios(name: "DESKTOP-1", isServer: true)])
        XCTAssertEqual(id.role, .windowsPC)
        XCTAssertEqual(id.displayName, "DESKTOP-1")
    }

    func test_netbios_isOnlyAWeakHint() {
        // A later signal that names a role replaces NetBIOS's guess.
        let nas = identity([.netbios(name: "STORE", isServer: true),
                            .reverseDNS(hostname: "diskstation.example.com")])
        XCTAssertEqual(nas.role, .nas)
        // And NetBIOS never replaces a role that came first.
        let mac = identity([.mDNS(service: "_companion-link._tcp", model: "MacBookPro18,1",
                                  friendly: nil, hostname: nil),
                            .netbios(name: "OFFICE", isServer: true)])
        XCTAssertEqual(mac.role, .mac)
        let apple = identity([.mDNS(service: "_companion-link._tcp", model: nil,
                                    friendly: nil, hostname: nil),
                              .netbios(name: "OFFICE", isServer: true)])
        XCTAssertEqual(apple.role, .appleDevice)
    }

    // MARK: #30 Page title vs real names

    func test_pageTitleGivesWayToReverseDNS() {
        let id = identity([.httpBanner(server: "lighttpd", title: "Login"),
                           .reverseDNS(hostname: "camera-3.example.com.")])
        XCTAssertEqual(id.displayName, "camera-3.example.com")
    }

    func test_pageTitleGivesWayToNetBIOSAndUBNT() {
        XCTAssertEqual(identity([.httpBanner(server: nil, title: "404 Not Found"),
                                 .netbios(name: "PC-7", isServer: false)]).displayName, "PC-7")
        XCTAssertEqual(identity([.httpBanner(server: nil, title: "Web Configuration"),
                                 .ubnt(model: "UAP-AC-Pro", firmware: nil, hostname: "Lobby-AP")]).displayName,
                       "Lobby-AP")
    }

    func test_pageTitleStillNamesADeviceWithNothingElse() {
        XCTAssertEqual(identity([.httpBanner(server: nil, title: "Example Printer")]).displayName,
                       "Example Printer")
    }

    func test_realNameStillWinsOverALaterTitle() {
        let id = identity([.reverseDNS(hostname: "nvr.example.com"),
                           .httpBanner(server: nil, title: "Login")])
        XCTAssertEqual(id.displayName, "nvr.example.com")
    }

    // MARK: #31 UniFi switches

    func test_ubnt_switchModelsAreSwitches() {
        for model in ["USW-24-PoE", "US-8-60W", "USW-Lite-8-PoE"] {
            let id = identity([.ubnt(model: model, firmware: nil, hostname: nil)])
            XCTAssertEqual(id.role, .networkSwitch, model)
            XCTAssertEqual(id.manufacturer, "Ubiquiti")
        }
        XCTAssertEqual(identity([.ubnt(model: nil, firmware: nil, hostname: "USW-Pro-48")]).role,
                       .networkSwitch)
    }

    func test_unifiSwitchHostnameIsASwitch() {
        XCTAssertEqual(role(forHostname: "USW-Flex-Mini.example.com"), .networkSwitch)
        XCTAssertEqual(role(forHostname: "US-16-150W"), .networkSwitch)
        XCTAssertEqual(role(forHostname: "UAP-AC-Pro"), .accessPoint)
        XCTAssertEqual(role(forHostname: "UDM-Pro"), .router)
        XCTAssertEqual(role(forHostname: "U6-Lite.local"), .accessPoint)
    }

    // MARK: #55 Hostname rules

    func test_hostnameRulesNeedWholeWords() {
        XCTAssertNotEqual(role(forHostname: "core-switch-2.example.com"), .gameConsole)
        XCTAssertEqual(role(forHostname: "core-switch-2.example.com"), .unknown)
        XCTAssertEqual(role(forHostname: "canasta.example.com"), .unknown)
        XCTAssertEqual(role(forHostname: "honest-pc.example.com"), .unknown)
        XCTAssertEqual(role(forHostname: "techo-lab.example.com"), .unknown)
        XCTAssertEqual(role(forHostname: "ups500.example.com"), .unknown)
    }

    func test_hostnameRulesStillMatchRealNames() {
        XCTAssertEqual(role(forHostname: "nas.example.com"), .nas)
        XCTAssertEqual(role(forHostname: "nas01"), .nas)
        XCTAssertEqual(role(forHostname: "backup-nas-2"), .nas)
        XCTAssertEqual(role(forHostname: "DiskStation"), .nas)
        XCTAssertEqual(role(forHostname: "Google-Nest-Mini"), .chromecast)
        XCTAssertEqual(role(forHostname: "echo-dot"), .fireTV)
        XCTAssertEqual(role(forHostname: "PS5-123"), .gameConsole)
        XCTAssertEqual(role(forHostname: "Nintendo-Switch"), .gameConsole)
    }

    func test_unifiPrefixesNeedAModelShape() {
        // Not UniFi gear: only the first letters match.
        XCTAssertEqual(role(forHostname: "us-east-printer.example.com"), .printer)
        XCTAssertEqual(role(forHostname: "usgs-mirror.example.com"), .unknown)
        XCTAssertEqual(role(forHostname: "uapp-server.example.com"), .unknown)
        XCTAssertNil(identity([.reverseDNS(hostname: "uapp-server.example.com")]).manufacturer)
        XCTAssertEqual(identity([.reverseDNS(hostname: "USW-24")]).manufacturer, "Ubiquiti")
    }

    // MARK: #54 Bonjour names

    private func txt(_ pairs: [String: String]) -> [String: Data] {
        pairs.mapValues { Data($0.utf8) }
    }

    func test_bonjour_airPlayUsesTheServiceNameNotTheMAC() {
        let r = MDNSCollector.parseTXT(serviceType: "_airplay._tcp.",
                                       txt: txt(["deviceid": "00:00:5E:00:53:01", "model": "AppleTV14,1"]),
                                       serviceName: "Living Room")
        XCTAssertEqual(r.friendly, "Living Room")
        XCTAssertEqual(r.model, "AppleTV14,1")
    }

    func test_bonjour_raopUsesTheNameAfterTheAt() {
        let r = MDNSCollector.parseTXT(serviceType: "_raop._tcp.",
                                       txt: txt(["cn": "0,1,2,3", "am": "AudioAccessory5,1"]),
                                       serviceName: "00005E005301@Kitchen")
        XCTAssertEqual(r.friendly, "Kitchen")
    }

    func test_bonjour_homeKitCategoryIsNotAName() {
        let r = MDNSCollector.parseTXT(serviceType: "_hap._tcp.",
                                       txt: txt(["ci": "5", "md": "Example Bulb"]),
                                       serviceName: "Porch Light")
        XCTAssertEqual(r.friendly, "Porch Light")
        XCTAssertEqual(r.model, "Example Bulb")
    }

    func test_bonjour_companionLinkIDsAreNotNamesOrModels() {
        let r = MDNSCollector.parseTXT(serviceType: "_companion-link._tcp.",
                                       txt: txt(["rpHN": "a1b2c3d4e5f6", "rpMRtID": "00000000-0000-0000-0000-000000000001"]),
                                       serviceName: "Den")
        XCTAssertEqual(r.friendly, "Den")
        XCTAssertNil(r.model)
    }

    func test_bonjour_googleCastKeepsItsFriendlyName() {
        let r = MDNSCollector.parseTXT(serviceType: "_googlecast._tcp.",
                                       txt: txt(["fn": "Bedroom TV", "md": "Chromecast"]),
                                       serviceName: "Chromecast-0123456789abcdef0123456789abcdef")
        XCTAssertEqual(r.friendly, "Bedroom TV")
        // Without fn, an ID-like service name isn't used.
        let bare = MDNSCollector.parseTXT(serviceType: "_googlecast._tcp.", txt: [:],
                                          serviceName: "Chromecast-0123456789abcdef0123456789abcdef")
        XCTAssertNil(bare.friendly)
    }

    func test_bonjour_idLikeServiceNamesAreDropped() {
        XCTAssertNil(MDNSCollector.friendlyServiceName("00:00:5E:00:53:01"))
        XCTAssertNil(MDNSCollector.friendlyServiceName("12345"))
        XCTAssertNil(MDNSCollector.friendlyServiceName("RINCON_00005E00530101400"))
        XCTAssertNil(MDNSCollector.friendlyServiceName("Sonos-00005E005301"))
        XCTAssertNil(MDNSCollector.friendlyServiceName("  "))
        XCTAssertEqual(MDNSCollector.friendlyServiceName("Office Printer"), "Office Printer")
        XCTAssertEqual(MDNSCollector.friendlyServiceName("Bed"), "Bed")
    }
}

// MARK: - #32 sysObjectID table

final class Fixes160CSysObjectIDTests: XCTestCase {

    func test_hpProCurveTreeIsASwitch() {
        let m = SysObjectIDDatabase.match(OID([1,3,6,1,4,1,11,2,3,7,11,160]))
        XCTAssertEqual(m?.role, .networkSwitch)
        XCTAssertNotEqual(m?.model, "JetDirect")
    }

    func test_hpPrinterTreeIsAPrinter() {
        let m = SysObjectIDDatabase.match(OID([1,3,6,1,4,1,11,2,3,9,1]))
        XCTAssertEqual(m?.role, .printer)
        XCTAssertEqual(m?.model, "JetDirect")
    }

    func test_otherHPStillFallsBackToTheVendor() {
        let m = SysObjectIDDatabase.match(OID([1,3,6,1,4,1,11,5,7]))
        XCTAssertEqual(m?.vendor, "HP / HPE")
    }
}

// MARK: - #56 SNMP neighbor hop

/// Stands in for the Keychain.
private final class HopSecrets: SNMPSecretStore {
    var items: [String: String] = [:]
    func read(account: String) -> SNMPSecretLookup { items[account].map { .found($0) } ?? .missing }
    func write(account: String, secret: String) -> Bool { items[account] = secret; return true }
    func delete(account: String) { items[account] = nil }
}

final class Fixes160CHopTests: XCTestCase {

    private let suiteName = "com.sevagbardakjian.snap.tests.Fixes160CHopTests"

    private func withTestStore(_ body: () throws -> Void) rethrows {
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let live = SNMPCommunityStore.backend
        SNMPCommunityStore.backend = .init(secrets: HopSecrets(), defaults: defaults,
                                           indexKey: "test.snmp.remembered")
        defer {
            SNMPCommunityStore.backend = live
            defaults.removePersistentDomain(forName: suiteName)
        }
        try body()
    }

    @MainActor
    func test_hopKeepsTheRememberedCommunityThatAnswered() {
        withTestStore {
            XCTAssertTrue(SNMPCommunityStore.save(host: "192.0.2.10", port: 161, community: "s3cret"))
            let model = SNMPQueryModel()
            model.community = "public"          // what the user typed
            model.host = "192.0.2.10"
            model.hostChanged()                 // the saved community is filled in
            XCTAssertEqual(model.community, "s3cret")

            model.prepareHop(to: "192.0.2.11", usedCommunity: "s3cret")
            XCTAssertEqual(model.host, "192.0.2.11")
            XCTAssertEqual(model.community, "s3cret")
        }
    }

    @MainActor
    func test_hopUsesTheNeighborsOwnSavedCommunity() {
        withTestStore {
            XCTAssertTrue(SNMPCommunityStore.save(host: "192.0.2.10", port: 161, community: "s3cret"))
            XCTAssertTrue(SNMPCommunityStore.save(host: "192.0.2.11", port: 161, community: "other"))
            let model = SNMPQueryModel()
            model.host = "192.0.2.10"
            model.hostChanged()
            model.prepareHop(to: "192.0.2.11", usedCommunity: "s3cret")
            XCTAssertEqual(model.community, "other")
            XCTAssertTrue(model.rememberCommunity)
        }
    }

    @MainActor
    func test_typingANewHostStillRestoresWhatWasTyped() {
        withTestStore {
            XCTAssertTrue(SNMPCommunityStore.save(host: "192.0.2.10", port: 161, community: "s3cret"))
            let model = SNMPQueryModel()
            model.community = "public"
            model.host = "192.0.2.10"
            model.hostChanged()
            model.host = "198.51.100.5"
            model.hostChanged()
            XCTAssertEqual(model.community, "public")
        }
    }
}

// MARK: - #62, #69 Concurrency limits

final class Fixes160CConcurrencyTests: XCTestCase {

    @MainActor
    func test_bulkAliveSweepStaysUnderTheOpenFileLimit() {
        // 7 connections per host; the old 64 hosts meant 448 at once.
        XCTAssertLessThanOrEqual(BulkDiscoveryModel.aliveHostLimit * 7, BulkDiscoveryModel.aliveSocketBudget)
        XCTAssertLessThan(BulkDiscoveryModel.aliveSocketBudget, 256)
        XCTAssertGreaterThanOrEqual(BulkDiscoveryModel.aliveHostLimit, 1)
    }

    func test_networkMapProbesAreBounded() {
        XCTAssertGreaterThan(NetworkMapModel.perDeviceProbeLimit, 0)
        // A NetBIOS and a UBNT socket plus one HTTP connection per device.
        XCTAssertLessThan(NetworkMapModel.perDeviceProbeLimit * 3, 128)
    }
}
