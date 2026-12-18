// Fixes160X2Tests.swift
// SNAP: Tests for the 1.6 background activity decisions (group X2)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// The sidebar's online check and the connection summary pause while the
// main window can't be seen. Idle in the menu bar, only the router ping for
// the status dot runs; favorites are pinged while the main window, the menu
// bar popover (which doesn't show favorites), or a Status Board shows. Pure decisions only: nothing here
// touches the network, windows, or real preferences.

import XCTest
@testable import SNAP

// MARK: - Main window visibility

final class MainWindowVisibilityTests: XCTestCase {
    private func visible(open: Bool = true, mini: Bool = false,
                         hidden: Bool = false, onScreen: Bool = true) -> Bool {
        BackgroundActivity.mainWindowVisible(isOpen: open, isMiniaturized: mini,
                                             appHidden: hidden, occlusionVisible: onScreen)
    }

    func testOpenOnScreenWindowIsVisible() {
        XCTAssertTrue(visible())
    }

    func testClosedWindowIsNotVisible() {
        XCTAssertFalse(visible(open: false))
    }

    func testMinimizedWindowIsNotVisible() {
        XCTAssertFalse(visible(mini: true))
    }

    func testHiddenAppIsNotVisible() {
        XCTAssertFalse(visible(hidden: true))
    }

    func testFullyCoveredWindowIsNotVisible() {
        XCTAssertFalse(visible(onScreen: false))
    }
}

// MARK: - Window checks

final class WindowCheckScheduleTests: XCTestCase {
    func testSidebarCheckRunsOnlyWhileWindowVisible() {
        XCTAssertTrue(BackgroundActivity.windowCheckRuns(windowVisible: true))
        XCTAssertFalse(BackgroundActivity.windowCheckRuns(windowVisible: false))
    }

    func testSummaryNeedsVisibleWindowAndSelectedTab() {
        XCTAssertTrue(BackgroundActivity.windowCheckRuns(windowVisible: true, tabActive: true))
        XCTAssertFalse(BackgroundActivity.windowCheckRuns(windowVisible: true, tabActive: false))
        XCTAssertFalse(BackgroundActivity.windowCheckRuns(windowVisible: false, tabActive: true))
        XCTAssertFalse(BackgroundActivity.windowCheckRuns(windowVisible: false, tabActive: false))
    }
}

// MARK: - Favorites

final class FavoritesScheduleTests: XCTestCase {
    private func w(window: Bool = false, popover: Bool = false,
                   inWindowBoard: Bool = false, detached: Bool = false) -> FavoritesWatchers {
        FavoritesWatchers(mainWindow: window, popover: popover,
                          inWindowBoard: inWindowBoard, detachedBoard: detached)
    }

    func testIdleInMenuBarDoesNotPing() {
        XCTAssertFalse(FavoritesSchedule.pings(w()))
    }

    func testVisibleWindowPingsEvery30Seconds() {
        XCTAssertTrue(FavoritesSchedule.pings(w(window: true)))
        XCTAssertEqual(FavoritesSchedule.interval(w(window: true)), 30)
    }

    func testPopoverAloneDoesNotPing() {
        // The popover doesn't show favorites, so opening it pings nothing
        XCTAssertFalse(FavoritesSchedule.pings(w(popover: true)))
    }

    func testDetachedBoardPingsEvery10Seconds() {
        XCTAssertTrue(FavoritesSchedule.pings(w(detached: true)))
        XCTAssertEqual(FavoritesSchedule.interval(w(detached: true)), 10)
    }

    func testInWindowBoardPingsEvery10SecondsWhileWindowVisible() {
        let shown = w(window: true, inWindowBoard: true)
        XCTAssertTrue(FavoritesSchedule.pings(shown))
        XCTAssertEqual(FavoritesSchedule.interval(shown), 10)
    }

    func testInWindowBoardInHiddenWindowDoesNotPing() {
        let hidden = w(inWindowBoard: true)
        XCTAssertFalse(FavoritesSchedule.boardShowing(hidden))
        XCTAssertFalse(FavoritesSchedule.pings(hidden))
    }

    func testOpeningPopoverDoesNotRefresh() {
        XCTAssertFalse(FavoritesSchedule.refreshNow(from: w(), to: w(popover: true)))
        XCTAssertFalse(FavoritesSchedule.refreshNow(from: w(window: true), to: w(window: true, popover: true)))
    }

    func testOpeningBoardRefreshesRightAway() {
        XCTAssertTrue(FavoritesSchedule.refreshNow(from: w(), to: w(detached: true)))
        XCTAssertTrue(FavoritesSchedule.refreshNow(from: w(window: true),
                                                   to: w(window: true, inWindowBoard: true)))
    }

    func testWindowReturningRefreshesRightAway() {
        XCTAssertTrue(FavoritesSchedule.refreshNow(from: w(), to: w(window: true)))
    }

    func testClosingThingsDoesNotRefresh() {
        XCTAssertFalse(FavoritesSchedule.refreshNow(from: w(window: true, popover: true), to: w(window: true)))
        XCTAssertFalse(FavoritesSchedule.refreshNow(from: w(window: true, detached: true), to: w(window: true)))
        XCTAssertFalse(FavoritesSchedule.refreshNow(from: w(popover: true), to: w()))
    }

    func testWindowReturningWhilePopoverOpenRefreshes() {
        XCTAssertTrue(FavoritesSchedule.refreshNow(from: w(popover: true), to: w(window: true, popover: true)))
    }

    func testWindowHiddenWithPopoverOpenStopsPinging() {
        XCTAssertFalse(FavoritesSchedule.refreshNow(from: w(window: true, popover: true), to: w(popover: true)))
        XCTAssertFalse(FavoritesSchedule.pings(w(popover: true)))
    }
}
