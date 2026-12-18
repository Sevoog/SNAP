// StatusBoardView.swift
// SNAP — Fullscreen ambient display (#6 from the v1.5.x combo)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// A kiosk-style overlay you can throw on a spare monitor: big bandwidth
// sparkline, current Wi-Fi RSSI, recent-alerts panel, and a live clock.
// Since 1.6.0 there can be several named boards. Left and Right arrows, or
// 1 to 9, switch boards; Space pauses automatic rotation.
//
// Triggered via the Dashboard toolbar's "Status Board" button or the
// `⌘⇧B` shortcut wired in SNAPApp. Esc dismisses.

import SwiftUI
import CoreWLAN

@MainActor
final class StatusBoardManager: ObservableObject {
    static let shared = StatusBoardManager()
    @Published var isPresented = false {
        didSet { updateLiveDataCadence() }
    }
    @Published private(set) var isDetached = false {
        didSet { updateLiveDataCadence() }
    }

    private init() {}

    /// `⌘⇧B` and the toolbar button hit this — flips between hidden and the
    /// in-window overlay. Closes the detached window first if open.
    func toggle() {
        if isDetached {
            StatusBoardWindowController.shared.close()
        }
        isPresented.toggle()
    }

    /// "Detach to window" button. Hides the in-window overlay and spawns a
    /// real NSWindow (placed on the secondary screen if one's connected).
    func detach() {
        isPresented = false
        StatusBoardWindowController.shared.open()
        isDetached = true
    }

    /// The Dashboard button and the palette command. With the board already
    /// in its own window, brings that window forward instead of showing a
    /// second board in this one.
    func show() {
        if isDetached {
            StatusBoardWindowController.shared.open()
        } else {
            isPresented = true
        }
    }

    /// Called by the window controller when its NSWindow closes.
    func detachedWindowDidClose() {
        isDetached = false
    }

    /// Favorites ping every 10 s while the board shows (in a main window
    /// that can be seen, or detached), refreshing as it opens, and go back
    /// to 30 s, or stop when nothing else shows them, once it closes. See
    /// `FavoritesSchedule`. Also runs the board's own monitors (DNS Latency,
    /// System, Top Talkers, Public IP) only while a board is showing.
    private func updateLiveDataCadence() {
        FavoritesManager.shared.setStatusBoard(inWindow: isPresented, detached: isDetached)
        BoardSampler.setBoardVisible(isPresented || isDetached)
    }
}

// MARK: - Board controller

/// One showing board's state: which board it shows, Edit Layout, the
/// focused tile, rotation, the alert takeover, and the board's keys. The
/// in-window board and the detached window each have their own.
@MainActor
final class StatusBoardController: ObservableObject {
    let context: StatusBoardContext
    let layout: StatusBoardLayout

    @Published var editing = false
    @Published private(set) var focusedTile: UUID?
    /// Space pauses rotation; it doesn't change the saved setting.
    @Published private(set) var userPaused = false
    /// Not published: the header clock and the takeover banner keep their
    /// own time, so the board doesn't redraw every second (a redraw closes
    /// the "…" menu's submenus while they're open).
    private(set) var now = Date()
    @Published private(set) var rotation = BoardRotationClock()
    @Published private(set) var takeover: BoardTakeover?
    @Published private(set) var tint: BoardHealthTint = .calm
    /// The takeover Hide was pressed for; a new event shows again.
    @Published private(set) var hiddenTakeover: String?
    /// Which way the last switch went, for the slide.
    @Published private(set) var forward = true

    weak var window: NSWindow?
    private var clock: Timer?
    private var keyMonitor: Any?

    init(context: StatusBoardContext, layout: StatusBoardLayout? = nil) {
        self.context = context
        self.layout = layout ?? .shared
    }

    var boardID: UUID? { layout.doc.boardID(for: context) }
    var board: StatusBoard? { boardID.flatMap { layout.doc.board($0) } }

    var takeoverShowing: Bool {
        guard let takeover else { return false }
        return takeover.key != hiddenTakeover
    }

    var rotationOn: Bool { layout.doc.rotation.enabled && layout.boards.count > 1 }

    var rotationRunning: Bool {
        BoardRotationClock.isRunning(settings: layout.doc.rotation, boardCount: layout.boards.count,
                                     userPaused: userPaused, editing: editing,
                                     focused: focusedTile != nil, takeover: takeoverShowing)
    }

    var rotationProgress: Double { rotation.progress(interval: layout.doc.rotation.interval.seconds) }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    // MARK: Lifecycle

    func start() {
        guard clock == nil else { return }
        tick()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        clock = t
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.consumesKey(event) ?? false }
            return consumed ? nil : event
        }
    }

    func stop() {
        clock?.invalidate(); clock = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    // MARK: Switching

    /// Shows a board, sliding the way its position says.
    func show(_ id: UUID) {
        guard let cur = boardID, id != cur,
              let from = layout.doc.index(of: cur), let to = layout.doc.index(of: id) else {
            layout.update { $0.select(id, for: context) }
            return
        }
        show(id, forward: to > from)
    }

    private func show(_ id: UUID, forward: Bool) {
        focusedTile = nil
        rotation.restart()
        self.forward = forward
        let animation: Animation = reduceMotion ? .easeInOut(duration: 0.25) : .smooth(duration: 0.45)
        // Next turn, so the board leaving the screen slides the new way too.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            withAnimation(animation) { self.layout.update { $0.select(id, for: self.context) } }
        }
    }

    func step(_ offset: Int) {
        guard let cur = boardID, let next = layout.doc.boardID(from: cur, offset: offset), next != cur else { return }
        show(next, forward: offset > 0)
    }

    /// Handles one of the board's keys. False when it doesn't apply now.
    @discardableResult
    func perform(_ command: BoardKeyCommand) -> Bool {
        let boards = layout.boards
        switch command {
        case .previous, .next:
            guard boards.count > 1 else { return false }
            step(command == .next ? 1 : -1)
        case .jump(let n):
            guard n <= boards.count else { return false }
            show(boards[n - 1].id)
        case .toggleRotation:
            guard rotationOn else { return false }
            userPaused.toggle()
        }
        return true
    }

    /// Only keys typed in this board's own window, with no sheet open and
    /// no text field being edited.
    private func consumesKey(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.attachedSheet == nil,
              !(window.firstResponder is NSText),
              let command = BoardKeyCommand.command(keyCode: event.keyCode,
                                                    characters: event.charactersIgnoringModifiers,
                                                    modifiers: event.modifierFlags)
        else { return false }
        return perform(command)
    }

    // MARK: Focus and takeover

    func focus(_ tileID: UUID) {
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.35)) { focusedTile = tileID }
    }

    /// Esc: closes a focused tile first. False when there was none.
    @discardableResult
    func unfocus() -> Bool {
        guard focusedTile != nil else { return false }
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.3)) { focusedTile = nil }
        return true
    }

    func hideTakeover() {
        withAnimation(.easeInOut(duration: 0.25)) { hiddenTakeover = takeover?.key }
    }

    // MARK: Every second

    private func tick() {
        let t = Date()
        now = t
        let mon = MenuBarMonitor.shared
        let next = BoardTakeoverRules.decide(online: mon.isOnline, gatewayState: mon.gatewayState,
                                             latestMs: mon.gatewayLatencyMs, previous: takeover, now: t)
        if next != takeover {
            withAnimation(reduceMotion ? .easeInOut(duration: 0.25) : .spring(duration: 0.45)) { takeover = next }
            if next == nil { hiddenTakeover = nil }
        }
        let nextTint = BoardHealthTint.choose(online: mon.isOnline, gatewayState: mon.gatewayState, takeover: next)
        if nextTint != tint {
            withAnimation(.easeInOut(duration: 1.2)) { tint = nextTint }
        }
        // Only while running, so a paused board doesn't redraw for nothing.
        if rotationRunning,
           rotation.tick(1, interval: layout.doc.rotation.interval.seconds, running: true) {
            step(1)
        }
    }
}

// MARK: - Board view

struct StatusBoardView: View {
    @ObservedObject private var mgr = StatusBoardManager.shared
    private var themeMgr = ThemeManager.shared
    @ObservedObject private var layout = StatusBoardLayout.shared
    @ObservedObject var bwMonitor: BandwidthDashMonitor
    @StateObject private var controller: StatusBoardController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showAddSheet = false
    @State private var showBoardsSheet = false
    @State private var draggingTile: UUID? = nil

    private static let spacing: CGFloat = 20

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "h:mm:ss"; return f
    }()
    private static let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .full; return f
    }()

    /// `context` says which saved board to show: the main window's, or the
    /// detached window's.
    init(bwMonitor: BandwidthDashMonitor, context: StatusBoardContext = .inWindow) {
        _bwMonitor = ObservedObject(wrappedValue: bwMonitor)
        _controller = StateObject(wrappedValue: StatusBoardController(context: context))
    }

    var body: some View {
        ZStack {
            NS.bg0.ignoresSafeArea()
            tintColor.opacity(controller.tint.opacity)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                header
                rotationLine
                    .padding(.top, 14)
                    .padding(.bottom, 18)
                boardArea
            }
            .padding(38)

            if let t = controller.takeover, t.isOutage, controller.takeoverShowing {
                ZStack {
                    NS.bg0.opacity(0.72).ignoresSafeArea()
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        BoardTakeoverBanner(takeover: t, now: ctx.date) { controller.hideTakeover() }
                    }
                    .padding(60)
                }
                .transition(.opacity)
                .zIndex(5)
            }

            exitButtons
                .zIndex(6)
        }
        .environment(\.statusBoardEditing, controller.editing)
        .sheet(isPresented: $showAddSheet) {
            if let id = controller.boardID {
                AddStatusTileSheet(layout: layout, boardID: id)
            }
        }
        .sheet(isPresented: $showBoardsSheet) {
            ManageBoardsSheet(layout: layout, currentID: controller.boardID) { controller.show($0) }
        }
        .onAppear {
            controller.start()
            bwMonitor.start()
        }
        .onDisappear { controller.stop() }
        .background(BoardWindowReader { controller.window = $0 })
        .background(
            Button("") {
                if !controller.unfocus() { dismissBoard() }
            }
            .keyboardShortcut(.escape, modifiers: [])
            .opacity(0)
        )
    }

    /// Exits whichever Status Board mode is currently active. The in-window
    /// overlay just flips `isPresented`; the detached window has to close its
    /// NSWindow (the manager's `isDetached` flag clears via the window
    /// delegate's willClose callback).
    private func dismissBoard() {
        if mgr.isDetached {
            StatusBoardWindowController.shared.close()
        }
        mgr.isPresented = false
    }

    private var tintColor: Color {
        switch controller.tint {
        case .calm:     return .clear
        case .degraded: return NS.amber
        case .outage:   return NS.red
        }
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 16) {
            // Real app icon (matches OnboardingView's Welcome slide).
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 44, height: 44)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 9).fill(NS.amber).frame(width: 36, height: 36)
                    Image(systemName: "scope")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(NS.onAmber)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 14) {
                    Text(verbatim: controller.board?.name ?? "Status Board")
                        .font(.system(size: 26, weight: .bold))
                        .lineLimit(1)
                        .id(controller.board?.id)
                        .transition(.opacity)
                    pageDots
                }
                HStack(spacing: 8) {
                    TimelineView(.everyMinute) { ctx in
                        Text(verbatim: Self.dateFmt.string(from: ctx.date))
                            .font(.system(size: 12)).foregroundStyle(NS.text3)
                    }
                    PublicIPChip()
                    if controller.rotationOn && controller.userPaused {
                        Text("Rotation paused. Press Space to resume.")
                            .font(.system(size: 11))
                            .foregroundStyle(NS.text3)
                    }
                }
            }
            Spacer()
            editControls
            VStack(alignment: .trailing, spacing: 0) {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(verbatim: Self.timeFmt.string(from: ctx.date))
                        .font(.system(size: 36, weight: .heavy, design: .monospaced))
                        .foregroundStyle(NS.amber)
                }
                Text(verbatim: "v\(AppInfo.version)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(NS.text3)
            }
        }
    }

    /// One dot per board; the current one is a wider bar, so it reads in
    /// the e-ink themes too. Click a dot to show that board.
    @ViewBuilder private var pageDots: some View {
        let boards = layout.boards
        if boards.count > 1 {
            HStack(spacing: 4) {
                ForEach(Array(boards.enumerated()), id: \.element.id) { i, b in
                    let current = b.id == controller.boardID
                    Button { controller.show(b.id) } label: {
                        Capsule()
                            .fill(current ? NS.amber : NS.text4)
                            .frame(width: current ? 20 : 8, height: 8)
                            .padding(4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(i < 9 ? "\(b.name) (press \(i + 1))" : b.name)
                    .accessibilityLabel(b.name)
                    .accessibilityAddTraits(current ? .isSelected : [])
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: controller.boardID)
        }
    }

    @ViewBuilder private var editControls: some View {
        Toggle(isOn: $controller.editing) {
            Label(controller.editing ? "Done" : "Edit Layout",
                  systemImage: controller.editing ? "checkmark" : "pencil")
                .font(.system(size: 11))
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .tint(NS.amber)

        BoardMoreMenu(onAddTile: { showAddSheet = true },
                      onNewBoard: { addBoard($0) },
                      onBoards: { showBoardsSheet = true })
            .equatable()
    }

    private func addBoard(_ template: StatusBoardTemplate) {
        var newID: UUID?
        layout.update { newID = $0.addBoard(template, after: controller.boardID) }
        if let newID { controller.show(newID) }
    }

    /// A slim line that fills toward the next board while rotation runs.
    /// The space stays reserved, so turning rotation on doesn't move tiles.
    private var rotationLine: some View {
        let progress = controller.rotationProgress
        return GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(NS.border)
                Capsule()
                    .fill(controller.rotationRunning ? NS.amber.opacity(0.85) : NS.text4)
                    .frame(width: g.size.width * progress)
                    .animation(progress > 0 ? .linear(duration: 1) : nil, value: progress)
            }
        }
        .frame(height: 2)
        .opacity(controller.rotationOn ? 1 : 0)
        .accessibilityHidden(true)
    }

    // MARK: board area

    private var boardTransition: AnyTransition {
        if reduceMotion { return .opacity }
        let forward = controller.forward
        return .asymmetric(insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                           removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity))
    }

    private var boardArea: some View {
        ZStack(alignment: .top) {
            if let board = controller.board {
                Group {
                    if board.tiles.isEmpty {
                        emptyState
                    } else {
                        grid(board)
                    }
                }
                .id(board.id)
                .transition(boardTransition)
            }

            if let t = controller.takeover, !t.isOutage, controller.takeoverShowing {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    BoardTakeoverBanner(takeover: t, now: ctx.date) { controller.hideTakeover() }
                }
                    .frame(maxWidth: 820)
                    .padding(.top, 8)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    .zIndex(3)
            }

            if let id = controller.focusedTile, let board = controller.board,
               let tile = board.tiles.first(where: { $0.id == id }) {
                focusOverlay(tile)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
                    .zIndex(4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private func grid(_ board: StatusBoard) -> some View {
        GeometryReader { geo in
            let columns = StatusBoardPacking.columns(forWidth: geo.size.width)
            let rows = StatusBoardPacking.rowCount(StatusBoardPacking.pack(board.tiles.map(\.size), columns: columns))
            let rowHeight = StatusBoardPacking.rowHeight(available: geo.size.height, rows: rows,
                                                         spacing: Self.spacing)
            ScrollView(.vertical) {
                StatusBoardGridLayout(columns: columns, rowHeight: rowHeight, spacing: Self.spacing) {
                    ForEach(board.tiles) { tile in
                        tileCell(tile, board: board)
                            .statusTileSpan(tile.size)
                    }
                }
            }
            .scrollIndicators(.automatic)
        }
    }

    private func title(_ tile: StatusBoardTile) -> String? {
        tile.kind == .bigNumber ? (tile.metric ?? .download).title : nil
    }

    private func tileCell(_ tile: StatusBoardTile, board: StatusBoard) -> some View {
        let editing = controller.editing
        return StatusTileChrome(kind: tile.kind, editing: editing,
                                onRemove: {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        layout.update { $0.removeTile(tile.id, from: board.id) }
                                    }
                                },
                                title: title(tile),
                                size: tile.size,
                                onCycleSize: {
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                        layout.update { $0.cycleSize(tile.id, in: board.id) }
                                    }
                                }) {
            StatusTileBody(tile: tile, bwMonitor: bwMonitor) { metric in
                layout.update { $0.setMetric(metric, for: tile.id, in: board.id) }
            }
        }
        .environment(\.statusTileSize, tile.size)
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture {
            if !controller.editing { controller.focus(tile.id) }
        }
        .accessibilityAction(named: "Enlarge") { controller.focus(tile.id) }
        .opacity(draggingTile == tile.id ? 0.4 : 1.0)
        .tileDraggableWhenEditing(editing, tileID: tile.id, boardID: board.id,
                                  layout: layout, draggingTile: $draggingTile)
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    /// The clicked tile, filling the board area, with a close button.
    private func focusOverlay(_ tile: StatusBoardTile) -> some View {
        ZStack(alignment: .topTrailing) {
            NS.bg0
            StatusTileChrome(kind: tile.kind, editing: false, onRemove: {}, title: title(tile)) {
                StatusTileBody(tile: tile, bwMonitor: bwMonitor)
            }
            .environment(\.statusTileSize, .large)
            .environment(\.statusBoardEditing, false)
            Button { controller.unfocus() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(NS.text2)
            }
            .buttonStyle(.plain)
            .padding(14)
            .help("Close (Esc)")
            .accessibilityLabel("Close")
        }
    }

    // MARK: exit buttons

    /// Exit hint pinned bottom-right. In the in-window overlay we also
    /// surface a "Detach to window" action; the detached window doesn't
    /// show that button (closing the window dismisses).
    private var exitButtons: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                if mgr.isPresented {
                    Button {
                        mgr.detach()
                    } label: {
                        Label("Detach to window", systemImage: "macwindow.on.rectangle")
                            .font(.system(size: 11))
                            .padding(.horizontal, 11).padding(.vertical, 6)
                            .background(NS.bg2)
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(NS.border))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .foregroundStyle(NS.text2)
                    }
                    .buttonStyle(.plain)
                    .help("Open the Status Board in a separate window (jumps to a second monitor if one's connected)")
                }
                Button {
                    dismissBoard()
                } label: {
                    Label("Exit Status Board · Esc", systemImage: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 11))
                        .padding(.horizontal, 11).padding(.vertical, 6)
                        .background(NS.bg2)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(NS.border))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(NS.text2)
                }
                .buttonStyle(.plain)
            }
            .padding(16)
        }
    }

    // MARK: empty state

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "square.dashed")
                .font(.system(size: 50))
                .foregroundStyle(NS.text4)
            Text("No tiles on this board")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(NS.text2)
            Text("Add tiles to choose what this board shows.")
                .font(.system(size: 12))
                .foregroundStyle(NS.text3)
            Button("Add Tile") { showAddSheet = true }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .tint(NS.amber)
                .padding(.top, 6)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - WiFi snapshot helper (kept light — no listener / no live updates)

enum StatusBoardWiFi {
    struct Info {
        let ssid: String; let rssi: Int; let band: String
        /// BSD name (e.g. "en0") — lets the health score tell whether Wi-Fi
        /// is actually carrying the default route.
        let iface: String?
        // Live link details for the tile's detail grid; nil when CoreWLAN
        // doesn't report them (e.g. not associated). These replace values
        // that were hard-coded from the v1.5.2 mockup.
        let noise: Int?
        let txRateMbps: Double?
        let security: String?
        /// Open or WEP — effectively unencrypted.
        let securityInsecure: Bool
        let standard: String?

        /// Signal-to-noise ratio in dB, when both readings exist.
        var snr: Int? {
            guard rssi != 0, let n = noise else { return nil }
            return rssi - n
        }
    }
    static func read() -> Info? {
        guard let i = CWWiFiClient.shared().interface() else { return nil }
        let s = i.ssid() ?? "Hidden"
        let r = i.rssiValue()
        let band: String = {
            guard let c = i.wlanChannel() else { return "Wi-Fi" }
            return bandText(band: c.channelBand, channel: c.channelNumber, width: c.channelWidth)
        }()
        let associated = r != 0
        let noise = i.noiseMeasurement()
        let tx = i.transmitRate()
        let sec = i.security()
        return Info(ssid: s, rssi: r, band: band, iface: i.interfaceName,
                    noise: associated && noise != 0 ? noise : nil,
                    txRateMbps: associated && tx > 0 ? tx : nil,
                    security: associated ? sec.snapLabel : nil,
                    securityInsecure: associated && [.none, .WEP, .dynamicWEP].contains(sec),
                    standard: associated
                        ? standard(i.activePHYMode(), sixGHz: i.wlanChannel()?.channelBand == .band6GHz)
                        : nil)
    }

    /// "5 GHz · ch 36 · 80 MHz", with the Dashboard card's band and width
    /// names. Whatever CoreWLAN doesn't know is left out. (The width was read
    /// by raw value, one step too wide, and an unknown band showed as 6 GHz.)
    static func bandText(band: CWChannelBand, channel: Int, width: CWChannelWidth) -> String {
        var parts = [WiFiDashText.bandName(band) ?? "Wi-Fi"]
        if channel > 0 { parts.append("ch \(channel)") }
        if let w = WiFiDashText.widthLabel(width) { parts.append(w) }
        return parts.joined(separator: " · ")
    }

    /// Marketing name for the active PHY mode; 802.11ax on 6 GHz is Wi-Fi 6E.
    static func standard(_ mode: CWPHYMode, sixGHz: Bool) -> String? {
        switch mode {
        case .mode11ax: return sixGHz ? "Wi-Fi 6E" : "Wi-Fi 6"
        case .mode11ac: return "Wi-Fi 5"
        case .mode11n:  return "Wi-Fi 4"
        case .mode11a:  return "802.11a"
        case .mode11g:  return "802.11g"
        case .mode11b:  return "802.11b"
        case .modeNone: return nil
        default:
            // 802.11be (raw 7) by value, so this builds on SDKs that predate
            // its Swift name.
            return mode.rawValue == 7 ? "Wi-Fi 7" : nil
        }
    }
}

extension CWSecurity {
    /// Display name shared by the Dashboard hero card and the Status Board
    /// Wi-Fi tile, so the two always agree.
    var snapLabel: String {
        switch self {
        case .none:               return "Open"
        case .WEP:                return "WEP"
        case .wpaPersonal:        return "WPA"
        case .wpaPersonalMixed:   return "WPA/WPA2"
        case .wpa2Personal:       return "WPA2"
        case .personal:           return "Personal"
        case .dynamicWEP:         return "Dynamic WEP"
        case .wpaEnterprise:      return "WPA Enterprise"
        case .wpaEnterpriseMixed: return "WPA/WPA2 Enterprise"
        case .wpa2Enterprise:     return "WPA2 Enterprise"
        case .enterprise:         return "Enterprise"
        case .wpa3Personal:       return "WPA3"
        case .wpa3Enterprise:     return "WPA3 Enterprise"
        case .wpa3Transition:     return "WPA2/WPA3"
        default:
            // OWE (14) and OWE Transition (15) by value, so this builds on
            // SDKs that predate their Swift names.
            switch rawValue {
            case 14: return "OWE"
            case 15: return "OWE Transition"
            default: return "Unknown"
            }
        }
    }
}

// MARK: - Public IP chip (header)

/// Minimized Public IP indicator — used to be its own tile in the v1.5.2
/// design brainstorm; per feedback, moved to the header sub-line where it
/// stays visible always without eating a tile slot.
struct PublicIPChip: View {
    @ObservedObject private var pub = PublicIPMonitor.shared
    private var themeMgr = ThemeManager.shared

    var body: some View {
        // One container, so switching between the two states below doesn't
        // count as the chip leaving the screen.
        ZStack { content }
            .onAppear { pub.sampler.viewAppeared() }
            .onDisappear { pub.sampler.viewDisappeared() }
    }

    @ViewBuilder
    private var content: some View {
        if let ip = pub.ip {
            HStack(spacing: 6) {
                if let flag = pub.flagEmoji, !flag.isEmpty {
                    Text(flag).font(.system(size: 13))
                }
                Text(verbatim: ip)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(NS.text2)
                if let asn = pub.asn {
                    Text(verbatim: "· \(asn)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(NS.text3)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(NS.bg2)
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(NS.border))
            .clipShape(Capsule())
            .help(pub.isp.map { "Public IP · \($0)" } ?? "Public IP")
            .hostMenu(ip)
        } else {
            HStack(spacing: 6) {
                Image(systemName: "globe")
                    .font(.system(size: 10))
                    .foregroundStyle(NS.text3)
                Text("Public IP…")
                    .font(.system(size: 10))
                    .foregroundStyle(NS.text3)
            }
            .padding(.horizontal, 8).padding(.vertical, 2)
        }
    }
}

/// The board header's "…" menu. Its own view, equal to every other copy, so
/// redrawing the board (rotation progress, tiles) never rebuilds the menu
/// while it's open, which would close the New Board and Theme submenus.
/// Rotation settings come from the layout it watches itself.
private struct BoardMoreMenu: View, Equatable {
    @ObservedObject private var layout = StatusBoardLayout.shared
    let onAddTile: () -> Void
    let onNewBoard: (StatusBoardTemplate) -> Void
    let onBoards: () -> Void

    static func == (a: Self, b: Self) -> Bool { true }

    var body: some View {
        Menu {
            Button("Add Tile…") { onAddTile() }
            Divider()
            Menu("New Board") {
                ForEach(StatusBoardTemplate.allCases) { t in
                    Button(t.name) { onNewBoard(t) }
                }
            }
            Button("Boards…") { onBoards() }
            Divider()
            Toggle("Rotate Boards Automatically", isOn: Binding(
                get: { layout.doc.rotation.enabled },
                set: { on in layout.update { $0.rotation.enabled = on } }))
            Picker("Rotate Every", selection: Binding(
                get: { layout.doc.rotation.interval },
                set: { v in layout.update { $0.rotation.interval = v } })) {
                ForEach(BoardRotationInterval.allCases) { Text($0.label).tag($0) }
            }
            Divider()
            Menu("Theme") { ThemeMenuItems() }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .bold))
                .frame(width: 28, height: 20)
                .background(NS.bg2)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(NS.border))
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More: add tiles, boards, rotation, and theme")
    }
}
