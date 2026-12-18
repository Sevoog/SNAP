// Fixes160D2Tests.swift
// SNAP: Tests for the 1.6 app shell fixes (group D2)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// 1.6 fixes: "What's new" is skipped on a first install, ⌘K palette rows keep
// their IDs, SNAP has one main window, the session report waits for the
// public IP with a time limit, the host name is read without a DNS lookup,
// and a covered tool tab takes no keyboard input. Preferences live in a
// throwaway suite; nothing here touches the network.

import XCTest
import AppKit
import SwiftUI
@testable import SNAP

// MARK: - What's new after the Quick Tour

final class WhatsNewFirstInstallTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "snap.tests.D2.\(type(of: self))"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testFirstInstallSkipsWhatsNewAfterTheTour() {
        let mgr = OnboardingManager(defaults: defaults)
        XCTAssertFalse(mgr.onboardedBeforeLaunch)
        mgr.markSeen()   // the tour closes
        XCTAssertTrue(mgr.hasOnboarded)
        XCTAssertFalse(mgr.onboardedBeforeLaunch, "still a first install for this launch")
        XCTAssertFalse(WhatsNew.shouldShow(lastSeen: nil, hasOnboarded: mgr.onboardedBeforeLaunch,
                                           current: "1.6.0", hasItems: true))
    }

    func testUpdateFromBefore158StillShowsWhatsNew() {
        defaults.set(true, forKey: OnboardingManager.key)
        let mgr = OnboardingManager(defaults: defaults)
        XCTAssertTrue(mgr.onboardedBeforeLaunch)
        XCTAssertTrue(WhatsNew.shouldShow(lastSeen: nil, hasOnboarded: mgr.onboardedBeforeLaunch,
                                          current: "1.6.0", hasItems: true))
    }
}

// MARK: - Command palette IDs

@MainActor
final class PaletteStableIDTests: XCTestCase {
    func testIDsAreTheSameEveryTimeTheListIsBuilt() {
        let a = CommandRegistry.build(selectedTab: .constant(.dashboard), themeMgr: ThemeManager.shared)
        let b = CommandRegistry.build(selectedTab: .constant(.dashboard), themeMgr: ThemeManager.shared)
        XCTAssertFalse(a.isEmpty)
        XCTAssertEqual(a.map(\.id), b.map(\.id))
    }

    func testIDsAreUnique() {
        let ids = CommandRegistry.build(selectedTab: .constant(.dashboard), themeMgr: ThemeManager.shared).map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testInlineRunKeepsItsID() {
        let first = CommandRegistry.inlineRun(for: "ping example.com")
        let second = CommandRegistry.inlineRun(for: "ping example.com")
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.id, second?.id)
        XCTAssertNotEqual(first?.id, CommandRegistry.inlineRun(for: "ping 192.0.2.1")?.id)
    }
}

// MARK: - One main window

@MainActor
final class SingleWindowTests: XCTestCase {
    func testWindowTabsAreOff() {
        // Set at launch, so the tab bar's + can't open a second main window.
        XCTAssertFalse(NSWindow.allowsAutomaticWindowTabbing)
    }
}

// MARK: - Session report public IP wait

final class SessionReportWaitTests: XCTestCase {
    func testReturnsTheAnswerWhenItArrivesInTime() async {
        let ip = await SessionReporter.firstResult(within: 2) {
            try? await Task.sleep(nanoseconds: 50_000_000)
            return "198.51.100.7"
        }
        XCTAssertEqual(ip, "198.51.100.7")
    }

    func testGivesUpAtTheTimeLimit() async {
        let start = Date()
        let ip = await SessionReporter.firstResult(within: 0.2) {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            return "198.51.100.7"
        }
        XCTAssertNil(ip)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3, "the slow lookup is cancelled, not waited for")
    }

    func testFailureIsNil() async {
        let ip = await SessionReporter.firstResult(within: 2) { nil }
        XCTAssertNil(ip)
    }

    func testWaitsLongerThanTheOldFixedPause() {
        XCTAssertGreaterThan(SessionReporter.publicIPTimeout, 0.6)
    }
}

// MARK: - Host name without a DNS lookup

final class LocalHostNameTests: XCTestCase {
    func testKernelNameWins() {
        XCTAssertEqual(LocalHostName.resolve(kernel: "test-mac.example.com", bonjour: "Test-Mac"),
                       "test-mac.example.com")
    }

    func testFallsBackToBonjourName() {
        XCTAssertEqual(LocalHostName.resolve(kernel: "localhost", bonjour: "Test-Mac"), "Test-Mac.local")
        XCTAssertEqual(LocalHostName.resolve(kernel: nil, bonjour: "Test-Mac.local"), "Test-Mac.local")
        XCTAssertEqual(LocalHostName.resolve(kernel: "  ", bonjour: "Test-Mac"), "Test-Mac.local")
    }

    func testNothingKnown() {
        XCTAssertEqual(LocalHostName.resolve(kernel: nil, bonjour: nil), "localhost")
    }

    func testCurrentIsNotEmpty() {
        XCTAssertFalse(LocalHostName.current().isEmpty)
    }
}

// MARK: - Covered tool tab

final class CoveredTabInputTests: XCTestCase {
    func testOnlyTheVisibleUncoveredTabTakesInput() {
        XCTAssertTrue(ContentView.tabTakesInput(active: true, paletteOpen: false, boardOpen: false))
        XCTAssertFalse(ContentView.tabTakesInput(active: true, paletteOpen: true, boardOpen: false))
        XCTAssertFalse(ContentView.tabTakesInput(active: true, paletteOpen: false, boardOpen: true))
        XCTAssertFalse(ContentView.tabTakesInput(active: false, paletteOpen: false, boardOpen: false))
    }
}
