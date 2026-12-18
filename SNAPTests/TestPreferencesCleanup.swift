// TestPreferencesCleanup.swift
// SNAP: Removes the preference files the tests' own UserDefaults suites leave behind
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Tests keep their settings in throwaway suites ("snap.tests.…" and
// similar), never in SNAP's real preferences, and clear them with
// removePersistentDomain(forName:). macOS still leaves an empty .plist for
// each one in ~/Library/Preferences. This is the test bundle's principal
// class (NSPrincipalClass in SNAPTests/Info.plist). When the bundle
// finishes, it deletes the test-suite files; when the next run starts, it
// deletes any empty ones that came back after the last run exited. Only
// files named for test suites are touched, never SNAP's own
// com.sevagbardakjian.snap.plist.

import Foundation
import XCTest

final class TestPreferencesCleanup: NSObject, XCTestObservation {
    /// Only these suites are the tests' own.
    static let prefixes = ["snap.tests.", "com.sevagbardakjian.snap.tests.", "com.bardaklabs.snap.tests."]

    private let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Preferences", isDirectory: true)

    override init() {
        super.init()
        // Empty files a previous run left. A few suites (Settings, Updates,
        // Wake-on-LAN, Status Board, discovery, SNMP, What's New) get an
        // empty file written back as the test process exits, after the
        // cleanup below has run, so the next run removes them.
        for name in testFiles() where isEmptyPlist(name) { remove(name) }
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    static func isTestSuiteFile(_ name: String) -> Bool {
        name.hasSuffix(".plist") && prefixes.contains { name.hasPrefix($0) }
    }

    private func testFiles() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter(Self.isTestSuiteFile)
    }

    /// Every test-suite file now: the tests cleared their own domains in
    /// tearDown, and nothing else uses these names. The domain isn't opened
    /// here, since opening it is what gets an empty file written back.
    func testBundleDidFinish(_ testBundle: Bundle) {
        for name in testFiles() { remove(name) }
    }

    private func isEmptyPlist(_ name: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: folder.appendingPathComponent(name).path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return plist.isEmpty
    }

    private func remove(_ name: String) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
    }
}
