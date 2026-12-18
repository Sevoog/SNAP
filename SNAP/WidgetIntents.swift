// WidgetIntents.swift
// SNAP: the widgets' "Run test" and "Refresh" buttons
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// Compiled into both SNAP and the SNAPWidgets extension, so macOS can run
// an intent in whichever process it picks. In the app, perform() acts
// directly. In the extension (SNAP_WIDGET_EXTENSION), it leaves a request
// in the app group container, posts a Darwin notification for a running
// SNAP, and opens SNAP if it isn't running; SNAP also checks for a
// request when it launches or becomes active. Requests older than a
// minute are ignored, so a speed test only ever starts from a click.

// Widget extension only. If the app also defined these intents, macOS
// resolved a button press to the app ("com.sevagbardakjian.snap") and looked
// the intent up in whichever copy of SNAP it picked for that bundle ID; an
// older copy without the intent made the button fail with "There is no
// metadata for RunSpeedTestIntent". Defined only here, the press runs in this
// extension, which writes a request and opens the SNAP it's inside.
#if SNAP_WIDGET_EXTENSION
import AppIntents
import Foundation
import WidgetKit
#if SNAP_WIDGET_EXTENSION
import AppKit
#endif

struct RunSpeedTestIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Speed Test"
    static let description = IntentDescription("Opens SNAP and runs an internet speed test.")
    // Runs in the widget, which then opens the SNAP it's inside. With
    // openAppWhenRun, macOS looked the action up in whichever copy of SNAP
    // it picked for the bundle ID (an older install, say) and failed with
    // "no metadata" when that copy didn't have it.
    static let openAppWhenRun = false
    static let isDiscoverable = false

    func perform() async throws -> some IntentResult {
        // Show "Starting…" on the widget at once, before SNAP opens
        WidgetSnapshotStore.shared?.writeSpeedTestStatus(
            WidgetSpeedTestStatus(state: .starting, detail: "Starting…", startedAt: Date()))
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetKind.speedTest.rawValue)
        await WidgetIntentHandoff.send(.runSpeedTest)
        return .result()
    }
}

struct RefreshWidgetsIntent: AppIntent {
    static let title: LocalizedStringResource = "Refresh SNAP Widgets"
    static let description = IntentDescription("Asks SNAP to take fresh readings for its widgets.")
    static let isDiscoverable = false

    func perform() async throws -> some IntentResult {
        await WidgetIntentHandoff.send(.refresh)
        return .result()
    }
}

enum WidgetIntentHandoff {
    static func send(_ action: WidgetRequest.Action) async {
        #if SNAP_WIDGET_EXTENSION
        guard let store = WidgetSnapshotStore.shared else { return }
        try? store.writeRequest(WidgetRequest(action: action, requestedAt: Date()))
        if let name = WidgetRequest.notificationName(group: AppGroup.current) {
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 CFNotificationName(name as CFString), nil, nil, true)
        }
        // SNAP runs both quietly. When it isn't running, this opens the SNAP
        // this widget is inside (by path, so it's this copy even when others
        // are installed), in the background. SNAP picks the request up from
        // the notification above or as it starts.
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: AppGroup.appBundleID).isEmpty
        if !running {
            // .../SNAP.app/Contents/PlugIns/SNAPWidgets.appex
            let app = Bundle.main.bundleURL
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.hides = true   // SNAP closes its launch window, then un-hides
            _ = try? await NSWorkspace.shared.openApplication(at: app, configuration: config)
        }
        #endif
    }
}
#endif
